import AppKit
import ApplicationServices
import Foundation

// Driven by update-local-test.sh. Operate exclusively on the child PID and
// its AX tree. Never synthesize system-wide keyboard or pointer events.
private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
    return value
}

private func find(_ element: AXUIElement, _ key: String, depth: Int = 0) -> AXUIElement? {
    if attribute(element, kAXIdentifierAttribute) as? String == key { return element }
    if key == "update.check", attribute(element, kAXRoleAttribute) as? String == kAXMenuItemRole,
       attribute(element, kAXTitleAttribute) as? String == "检查更新…" { return element }
    guard depth < 36 else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let match = find(child, key, depth: depth + 1) { return match }
    }
    return nil
}

private func strings(_ element: AXUIElement, depth: Int = 0) -> [String] {
    guard depth < 24 else { return [] }
    let text = [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute].compactMap {
        attribute(element, $0) as? String
    }
    return text + (attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap {
        strings($0, depth: depth + 1)
    }
}

private func run() throws {
    let args = CommandLine.arguments
    guard args.count == 10 else { throw Failure("缺少测试启动参数") }
    let home = URL(fileURLWithPath: args[1], isDirectory: true).resolvingSymlinksInPath()
    let manager = FileManager.default
    for kind: FileManager.SearchPathDirectory in [.applicationSupportDirectory, .cachesDirectory] {
        guard let directory = manager.urls(for: kind, in: .userDomainMask).first,
              directory.resolvingSymlinksInPath().path.hasPrefix(home.path + "/home/") else {
            throw Failure("系统未采用隔离家目录")
        }
    }
    let domain = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
    guard let value = domain["UpdateFeedURL"] as? String, value == args[5],
          let url = URL(string: value), url.scheme == "http", url.host == "127.0.0.1", url.port != nil else {
        throw Failure("参数域未指向本地清单")
    }
    guard AXIsProcessTrusted() else { throw Failure("当前进程没有辅助功能权限，未启动应用") }
    if args[3] == "preflight" {
        print("隔离路径和本地参数域已确认，外观参数 \(args[9])")
        return
    }
    guard let pid = pid_t(args[3]), pid > 1 else { throw Failure("无效测试进程") }
    let root = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(root, 1)
    func panel() -> AXUIElement? {
        (attribute(root, kAXWindowsAttribute) as? [AXUIElement])?.first {
            attribute($0, kAXTitleAttribute) as? String == "软件更新"
        }
    }
    func control(_ id: String) -> AXUIElement? {
        if id == "update.check", let menu = attribute(root, kAXMenuBarAttribute) {
            return find(menu as! AXUIElement, id)
        }
        if let panel = panel(), let match = find(panel, id) { return match }
        return find(root, id)
    }
    func wait(_ description: String, timeout: Double = 12, _ test: () -> Bool) throws {
        let stop = ContinuousClock.now + .seconds(timeout)
        repeat {
            guard kill(pid, 0) == 0 else { throw Failure("应用意外退出") }
            if test() {
                print("通过：\(description)")
                return
            }
            Thread.sleep(forTimeInterval: 0.08)
        } while ContinuousClock.now < stop
        throw Failure("等待\(description)超时，更新窗口：\(panel().map { strings($0) } ?? [])")
    }
    func press(_ button: AXUIElement?, _ id: String) throws {
        guard let button, attribute(button, kAXEnabledAttribute) as? Bool != false else {
            throw Failure("缺少或停用了控件 \(id)")
        }
        let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
        guard result == .success || result == .cannotComplete else { throw Failure("点击 \(id) 失败：\(result)") }
    }
    func tap(_ id: String) throws { try press(control("update." + id), id) }
    func mode(_ value: String) throws {
        try value.write(to: home.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
    }
    func events() -> [String] {
        let log = try? String(contentsOf: home.appendingPathComponent("events"), encoding: .utf8)
        return log?.components(separatedBy: .newlines).filter { !$0.isEmpty } ?? []
    }
    func expectSignatureError(timeout: Double = 14) throws {
        try wait("实际公钥拒绝本地无效签名，未进入安装", timeout: timeout) {
            guard let panel = panel(), find(panel, "update.retry") != nil else { return false }
            return strings(panel).contains { $0.contains("签名") && $0.contains("拒绝安装") }
                && find(panel, "update.restartNow") == nil
        }
    }
    try wait("独立本地测试实例启动") {
        NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == args[2]
    }
    try wait("自动检查展示版本与更新说明", timeout: 18) {
        guard let panel = panel(), find(panel, "update.start") != nil else { return false }
        let values = strings(panel)
        return values.contains { $0.contains("99.1.0") } && values.contains { $0.contains("仅限回环测试") }
    }
    try tap("skip")
    try wait("跳过后无窗口和横幅") { panel() == nil && control("update.view") == nil }
    try tap("check")
    try wait("菜单手动重查已跳过版本") {
        control("update.start") != nil && events() == Array(repeating: "offer /update.json full", count: 2)
    }
    try tap("later")
    try wait("稍后进入横幅") { panel() == nil && control("update.view") != nil }
    try tap("view")
    try wait("从横幅重开") { control("update.start") != nil }
    try mode("slow")
    try tap("start")
    try wait("显示下载速度与剩余时间") {
        guard let speed = control("update.speed") else { return false }
        let summary = strings(speed).joined()
        return summary.contains("MB/s") && summary.contains("预计还需")
    }
    if let speed = control("update.speed") { print("实际读数：\(strings(speed))") }
    guard let window = panel(), let close = attribute(window, kAXCloseButtonAttribute) else {
        throw Failure("更新窗口没有标题栏关闭按钮")
    }
    let bytes = control("update.bytes").map { strings($0) }
    guard bytes?.isEmpty == false else { throw Failure("未显示下载字节数") }
    try press((close as! AXUIElement), "关闭更新窗口")
    try wait("标题栏关闭仅转入后台") { panel() == nil && control("update.viewProgress") != nil }
    try tap("viewProgress")
    try wait("重开仍在同一次传输，进度继续增加") {
        guard let current = control("update.bytes") else { return false }
        return strings(current) != bytes && events().filter { $0.contains("fixture.zip") }.count == 1
    }
    try tap("background")
    try wait("后台下载按钮保留横幅") { panel() == nil && control("update.viewProgress") != nil }
    try tap("viewProgress")
    try wait("从进度横幅再次打开") { control("update.cancel") != nil }
    try wait("停流后撤销陈旧读数") {
        guard let speed = control("update.speed") else { return false }
        return strings(speed).joined().contains("正在估算")
    }
    try wait("恢复接收后重新计速") {
        guard let speed = control("update.speed") else { return false }
        return strings(speed).joined().contains("MB/s")
    }
    try tap("cancel")
    try wait("取消后可重新查看版本") { panel() == nil && control("update.view") != nil }
    try tap("view")
    try wait("重新下载入口") { control("update.start") != nil }
    try mode("cancel-retry")
    try tap("start")
    try wait("断网后显示自动重试倒计时") { control("update.retryStatus") != nil }
    try tap("cancel")
    try wait("取消倒计时也可重开") { panel() == nil && control("update.view") != nil }
    try tap("view")
    try wait("第二次取消后重新下载入口") { control("update.start") != nil }
    try mode("lost")
    try tap("start")
    try wait("重新下载再次遭遇真实断流") { control("update.retryStatus") != nil }
    try expectSignatureError()
    guard events().filter({ $0.hasPrefix("lost ") }) == ["lost /fixture.zip full", "lost /fixture.zip bytes=1048576-"],
          events().filter({ $0.hasPrefix("cancel-retry ") }).count == 1 else {
        throw Failure("断点续传偏移错误或已取消的尝试仍在重试")
    }
    try mode("no-range")
    try tap("retry")
    try wait("无续传条件的断流") { control("update.retryStatus") != nil }
    try expectSignatureError()
    guard events().filter({ $0.hasPrefix("no-range ") }) == Array(repeating: "no-range /fixture.zip full", count: 2) else {
        throw Failure("没有续传条件时未完整重下")
    }
    try mode("ignored")
    try tap("retry")
    try wait("服务器忽略续传请求前的断流") { control("update.retryStatus") != nil }
    try expectSignatureError()
    guard events().filter({ $0.hasPrefix("ignored ") }) == ["ignored /fixture.zip full", "ignored /fixture.zip bytes=1048576-"] else {
        throw Failure("服务器忽略 Range 时没有正确接收全量响应")
    }
    try mode("reject")
    try tap("retry")
    try wait("请求已失效区间前的断流") { control("update.retryStatus") != nil }
    try expectSignatureError(timeout: 32)
    guard events().filter({ $0.hasPrefix("reject ") }) == [
        "reject /fixture.zip full", "reject /fixture.zip bytes=1048576-", "reject /fixture.zip full"
    ] else { throw Failure("416 后没有正确回退全量请求") }
    try mode("missing")
    try tap("retry")
    try wait("404 响应被拒绝") {
        guard let panel = panel() else { return false }
        return strings(panel).contains { $0.contains("无效响应") } && find(panel, "update.retry") != nil
    }
    try tap("close")
    try wait("关闭错误窗口后不遗留下载或重启横幅") { panel() == nil && control("update.banner") == nil }
    guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == args[2],
          app.terminate() else { throw Failure("无法退出隔离测试应用") }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("本地更新验收失败：\(error)\n".utf8))
    exit(1)
}
