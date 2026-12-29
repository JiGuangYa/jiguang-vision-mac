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
          let url = URL(string: value), url.scheme == "http", url.host == "127.0.0.1",
          let port = url.port, (1...65535).contains(port), url.pathComponents.count == 3,
          url.pathComponents[1].count == 32, url.pathComponents[1].allSatisfy(\.isHexDigit),
          url.lastPathComponent == "update.json" else {
        throw Failure("参数域未指向本地清单")
    }
    guard AXIsProcessTrusted() else { throw Failure("当前进程没有辅助功能权限，未启动应用") }
    if args[3] == "preflight" {
        print("隔离路径和本地参数域已确认，127.0.0.1:\(port)，外观参数 \(args[9])")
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
    func focusTestApp() throws {
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == args[2] else {
            throw Failure("无法确认测试应用身份")
        }
        _ = app.activate(options: [])
        _ = AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        try wait("测试应用前台可接收快捷键") {
            attribute(root, kAXFrontmostAttribute) as? Bool == true
        }
    }
    func shortcut(_ key: CGKeyCode, flags: CGEventFlags = []) throws {
        guard let window = panel() else { throw Failure("快捷键缺少测试更新窗口") }
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        try wait("更新面板持有键盘焦点", timeout: 3) {
            guard let focused = attribute(root, kAXFocusedWindowAttribute) else { return false }
            return CFEqual(window, focused)
        }
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == args[2],
              let focused = attribute(root, kAXFocusedWindowAttribute),
              CFEqual(window, focused),
              let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else {
            throw Failure("无法将快捷键限定在测试更新窗口")
        }
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.035)
        up.postToPid(pid)
    }
    func mode(_ value: String) throws {
        try value.write(to: home.appendingPathComponent("mode"), atomically: true, encoding: .utf8)
    }
    func events() -> [String] {
        let log = try? String(contentsOf: home.appendingPathComponent("events"), encoding: .utf8)
        return log?.components(separatedBy: .newlines).filter { !$0.isEmpty } ?? []
    }
    func retry(_ scenario: String, checking: Bool) throws {
        try mode(scenario)
        try tap("retry")
        let request = scenario + (checking ? " /update.json full" : " /fixture.zip full")
        try wait("确认新请求已开始 \(scenario)", timeout: 7) {
            guard let panel = panel(), events().last == request, find(panel, "update.retry") == nil else { return false }
            return find(panel, checking ? "update.close" : "update.cancel") != nil
        }
        try Data().write(to: home.appendingPathComponent("started-" + scenario))
    }
    func expectSignatureError(timeout: Double = 14) throws {
        try wait("实际公钥拒绝本地无效签名，未进入安装", timeout: timeout) {
            guard let panel = panel(), find(panel, "update.retry") != nil else { return false }
            return strings(panel).contains { $0.contains("签名") && $0.contains("拒绝安装") }
                && find(panel, "update.restartNow") == nil
        }
    }
    func expectSpeed(_ name: String, scenario: String, offset: Int, timeout: Double = 12) throws {
        let size = Int64(4 * 1024 * 1024).formatted(.byteCount(style: .file).locale(Locale(identifier: "zh_CN")))
        try wait("\(name) 重新取样，字节、速度与剩余时间有效", timeout: timeout) {
            guard let panel = panel(), let speed = find(panel, "update.speed"), let bytes = find(panel, "update.bytes"),
                  let reading = strings(speed).first(where: { $0.contains("MB/s") && $0.contains("预计还需") }),
                  let rate = reading.split(separator: " ").first.flatMap({ Double($0) }),
                  let eta = reading.split(separator: " ").dropLast().last.flatMap({ Int($0) }),
                  let percentage = strings(panel).compactMap({ $0.hasSuffix("%") ? Int($0.dropLast()) : nil }).first,
                  let counts = strings(bytes).first(where: { $0.hasSuffix(" / " + size) }) else { return false }
            // 64 KiB every 100 ms. Counting the 1 MiB offset as fresh
            // data would inflate the first 0.5 second sample by ~2 MB/s.
            let expected = (4.194304 * Double(100 - percentage) / 100 / rate).rounded(.up)
            guard rate > 0, rate < 1.5, abs(Double(eta) - expected) <= 1,
                  (offset == 0 ? 1...19 : 26...44).contains(percentage) else { return false }
            print("\(name) 实际读数：\(counts)，\(percentage)%，\(reading)")
            return true
        }
        try Data().write(to: home.appendingPathComponent("observed-" + scenario))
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
    try mode("late")
    try tap("check")
    try wait("手动检查在途") { events().last == "late /update.json full" && control("update.close") != nil }
    try tap("check")
    try tap("close")
    try wait("关闭检查仅撤销本轮请求") { panel() == nil && events().filter { $0.hasPrefix("late ") }.count == 1 }
    try mode("malformed")
    try tap("check")
    try wait("新检查拒绝损坏的清单") {
        guard let panel = panel(), find(panel, "update.retry") != nil else { return false }
        return strings(panel).contains { $0.contains("无法读取更新信息") }
    }
    Thread.sleep(forTimeInterval: 2.1)
    guard control("update.retry") != nil && control("update.start") == nil else {
        throw Failure("关闭后的迟到清单覆盖了新请求")
    }
    for scenario in ["unsafe-archive", "oversized"] {
        try retry(scenario, checking: true)
        try wait("检查重试拒绝 \(scenario)") {
            guard let panel = panel(), events().last == scenario + " /update.json full",
                  find(panel, "update.retry") != nil, find(panel, "update.start") == nil else { return false }
            return strings(panel).contains { $0.contains("无效响应") }
        }
    }
    try tap("close")
    try wait("关闭清单错误窗口") { panel() == nil && control("update.banner") == nil }
    try mode("offer")
    try tap("check")
    try wait("菜单手动重查已跳过版本") {
        control("update.start") != nil && events() == ["offer", "late", "malformed", "unsafe-archive", "oversized", "offer"]
            .map { $0 + " /update.json full" }
    }
    try tap("later")
    try wait("稍后进入横幅") { panel() == nil && control("update.view") != nil }
    try tap("dismiss")
    try wait("隐藏横幅") { control("update.banner") == nil }
    let before = events()
    try tap("check")
    try wait("手动重开已隐藏的更新且不重复请求") { control("update.start") != nil && events() == before }
    try tap("later")
    try wait("再次稍后恢复横幅") { panel() == nil && control("update.view") != nil }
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
    try expectSpeed("206", scenario: "lost", offset: 1)
    try expectSignatureError()
    guard events().filter({ $0.hasPrefix("lost ") }) == ["lost /fixture.zip full", "lost /fixture.zip bytes=1048576-"],
          events().filter({ $0.hasPrefix("cancel-retry ") }).count == 1 else {
        throw Failure("断点续传偏移错误或已取消的尝试仍在重试")
    }
    try mode("no-range")
    try tap("retry")
    try wait("无续传条件的断流") { control("update.retryStatus") != nil }
    try expectSpeed("无断点重下", scenario: "no-range", offset: 0)
    try expectSignatureError()
    guard events().filter({ $0.hasPrefix("no-range ") }) == Array(repeating: "no-range /fixture.zip full", count: 2) else {
        throw Failure("没有续传条件时未完整重下")
    }
    try mode("ignored")
    try tap("retry")
    try wait("服务器忽略续传请求前的断流") { control("update.retryStatus") != nil }
    try expectSpeed("忽略区间的 200", scenario: "ignored", offset: 0)
    try expectSignatureError()
    guard events().filter({ $0.hasPrefix("ignored ") }) == ["ignored /fixture.zip full", "ignored /fixture.zip bytes=1048576-"] else {
        throw Failure("服务器忽略 Range 时没有正确接收全量响应")
    }
    try mode("reject")
    try tap("retry")
    try wait("请求已失效区间前的断流") { control("update.retryStatus") != nil }
    try wait("416 后进入第三次重试并撤下旧速率") {
        guard let retry = control("update.retryStatus") else { return false }
        return strings(retry).joined().contains("3/4") && control("update.speed") == nil
    }
    try expectSpeed("416 后重下", scenario: "reject", offset: 0, timeout: 22)
    try expectSignatureError(timeout: 32)
    guard events().filter({ $0.hasPrefix("reject ") }) == [
        "reject /fixture.zip full", "reject /fixture.zip bytes=1048576-", "reject /fixture.zip full"
    ] else { throw Failure("416 后没有正确回退全量请求") }
    for scenario in ["short", "unsolicited", "overflow", "missing"] {
        try retry(scenario, checking: false)
        try wait("拒绝异常响应 \(scenario)，未进入安装") {
            guard let panel = panel(), find(panel, "update.retry") != nil,
                  find(panel, "update.restartNow") == nil, events().last == scenario + " /fixture.zip full" else { return false }
            return strings(panel).contains { $0.contains(scenario == "short" ? "已损坏" : "无效响应") }
        }
    }
    try tap("close")
    try wait("关闭错误窗口后不遗留下载或重启横幅") { panel() == nil && control("update.banner") == nil }
    // Opening a panel while the app is inactive intentionally only orders it
    // front. Simulate a user returning to this app before testing its keys.
    try focusTestApp()
    try mode("keyboard")
    try tap("check")
    try wait("故障后手动重新打开") { control("update.start") != nil }
    try tap("start")
    try wait("键盘验收下载已进入在途状态") {
        events().last == "keyboard /fixture.zip full" && control("update.cancel") != nil
    }
    try shortcut(13, flags: .maskCommand)
    try wait("⌘W 关闭仅转入后台") { panel() == nil && control("update.viewProgress") != nil }
    try tap("viewProgress")
    try wait("⌘W 后重开仍只有一次下载") {
        control("update.cancel") != nil && events().filter { $0 == "keyboard /fixture.zip full" }.count == 1
    }
    try Data().write(to: home.appendingPathComponent("keyboard-drop"))
    try wait("键盘验收断流倒计时") { control("update.retryStatus") != nil }
    try shortcut(53)
    try wait("Escape 取消倒计时也可重开") { panel() == nil && control("update.view") != nil }
    guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == args[2],
          app.terminate() else { throw Failure("无法退出隔离测试应用") }
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data("本地更新验收失败：\(error)\n".utf8))
    exit(1)
}
