import AppKit
import ApplicationServices
import CryptoKit
import Darwin
import Foundation

// Use only a disposable application with JGV_UI_SMOKE_TEST_ROOT isolation.
// APP ROOT MODEL_ZIP quit|cancel|keyboard|complete|failure-retry [light|dark] [760|1180]
enum Failure: Error { case check(String) }
final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var value: NSRunningApplication?
    private var done = false
    func complete(_ application: NSRunningApplication?) {
        lock.lock(); defer { lock.unlock() }
        value = application; done = true
    }
    var snapshot: (NSRunningApplication?, Bool) {
        lock.lock(); defer { lock.unlock() }
        return (value, done)
    }
}
func spin(_ seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
}
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value
}
func find(_ element: AXUIElement, matching: (AXUIElement) -> Bool, depth: Int = 0) -> AXUIElement? {
    if matching(element) { return element }
    guard depth < 40 else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let match = find(child, matching: matching, depth: depth + 1) { return match }
    }
    return nil
}
func wait(_ message: String, timeout: Double = 15, until check: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !check() && Date() < deadline { spin(0.025) }
    guard check() else { throw Failure.check(message) }
    print("Verified \(message)")
}
func processes() throws -> [(pid: Int32, parent: Int32, command: String)] {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/bin/ps")
    process.arguments = ["-axo", "pid=,ppid=,command="]
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap {
        let parts = $0.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard parts.count == 3, let pid = Int32(parts[0]), let parent = Int32(parts[1]) else { return nil }
        return (pid, parent, String(parts[2]))
    }
}
func isAlive(_ pid: Int32) -> Bool { Darwin.kill(pid, 0) == 0 || errno != ESRCH }

func run() throws {
    let args = CommandLine.arguments
    guard args.count >= 5, ["quit", "cancel", "keyboard", "complete", "failure-retry"].contains(args[4]) else {
        throw Failure.check("Usage: APP ROOT MODEL_ZIP quit|cancel|keyboard|complete|failure-retry [light|dark] [760|1180]")
    }
    guard AXIsProcessTrusted() else { throw Failure.check("Accessibility permission required") }
    let manager = FileManager.default, appURL = URL(fileURLWithPath: args[1])
    let root = URL(fileURLWithPath: args[2], isDirectory: true)
    let source = URL(fileURLWithPath: args[3]).standardizedFileURL, scenario = args[4]
    guard !manager.fileExists(atPath: root.path), manager.fileExists(atPath: source.path) else {
        throw Failure.check("Require a fresh ROOT and existing model ZIP")
    }
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    let destination = root.appendingPathComponent("Library/Application Support/JiGuang Vision Mac/models/vosr-coreml")
    let configuration = NSWorkspace.OpenConfiguration(), launch = LaunchState()
    configuration.createsNewApplicationInstance = true
    configuration.environment = ["JGV_UI_SMOKE_TEST_ROOT": root.path,
                                 "JGV_UI_TEST_APPEARANCE": args.count > 5 ? args[5] : "light"]
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { application, _ in launch.complete(application) }
    try wait("isolated application launched") { launch.snapshot.1 }
    guard let app = launch.snapshot.0 else { throw Failure.check("Cannot launch") }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    var ownedChild: (pid: Int32, command: String, directory: URL)?
    func identified(_ id: String) -> AXUIElement? { find(ax) { attribute($0, kAXIdentifierAttribute) as? String == id } }
    func titled(_ title: String) -> AXUIElement? {
        find(ax) { element in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { attribute(element, $0) as? String == title } }
    }
    func press(_ element: AXUIElement?) throws {
        guard let element, AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { throw Failure.check("Missing actionable control") }
    }
    func sendKey(_ key: CGKeyCode, flags: CGEventFlags = [], nativePanel: Bool = false) {
        if nativePanel { app.activate(options: []); spin(0.1) }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = flags
            if nativePanel, NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                // Native open panels are hosted by a separate AppKit service.
                // Direct PID keyboard events do not reach that service.
                event?.post(tap: .cghidEventTap)
            } else { event?.postToPid(app.processIdentifier) }
        }
    }
    func capture(_ name: String) {
        spin(0.3)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        guard let window = windows.first(where: {
            guard ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  let bounds = $0[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return (bounds["Width"] ?? 0) > 100 && (bounds["Height"] ?? 0) > 100
        }), let number = window[kCGWindowNumber as String] as? UInt32 else { return }
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(number), root.appendingPathComponent(name + ".png").path]
        try? process.run(); process.waitUntilExit()
    }
    defer {
        // Never signal an unrelated process, even when a failed test's PID was reused.
        if let child = ownedChild,
           (try? processes().contains { $0.pid == child.pid && $0.command == child.command }) == true {
            _ = Darwin.kill(child.pid, SIGKILL)
            spin(0.3)
        }
        if isAlive(app.processIdentifier) { capture("failure-or-final"); app.forceTerminate(); spin(0.5) }
        if let child = ownedChild, !isAlive(child.pid), !isAlive(app.processIdentifier) {
            try? manager.removeItem(at: child.directory)
        }
    }
    app.activate(options: [])
    try wait("main window") { identified("toolbar.inspector") != nil }
    if let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first {
        let width = args.count > 6 ? Double(args[6])! : 1180
        var size = CGSize(width: width, height: width < 1000 ? 620 : 820)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        spin(0.3)
    }
    func menuItem(_ title: String) -> AXUIElement? {
        find(ax) { attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole && attribute($0, kAXTitleAttribute) as? String == title }
    }
    func beginInstall(_ archive: URL) throws {
        // Choose the ZIP through the same native open panel as a user, from
        // the File menu. The wide inspector has a button with the same title,
        // but its modal panel blocks the Accessibility press until it closes.
        if menuItem("安装 VOSR 模型包…") == nil { try press(titled("文件") ?? titled("File")); spin(0.2) }
        try press(menuItem("安装 VOSR 模型包…"))
        try wait("native model chooser") { titled("校验并安装") != nil }
        sendKey(5, flags: [.maskCommand, .maskShift], nativePanel: true); spin(0.4)
        guard let focused = attribute(ax, kAXFocusedUIElementAttribute) else { throw Failure.check("Missing Go to Folder field") }
        let field = focused as! AXUIElement
        guard AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, archive.path as CFString) == .success else {
            throw Failure.check("Cannot enter exact model ZIP path")
        }
        spin(0.3); sendKey(36, nativePanel: true); spin(0.6)
        try press(titled("校验并安装"))
    }
    if scenario == "failure-retry" {
        let invalid = root.appendingPathComponent("Damaged model package.zip")
        try Data("Invalid ZIP regression fixture".utf8).write(to: invalid)
        try beginInstall(invalid)
        try wait("damaged model package reports an error") { titled("好") != nil }
        try wait("archive error is concise and actionable") {
            find(ax) { element in
                guard let text = attribute(element, kAXValueAttribute) as? String else { return false }
                return text.contains("无法读取或解压模型 ZIP") && text.contains("重新下载")
                    && !text.contains("/usr/bin/unzip") && text.count < 200
            } != nil
        }
        capture("invalid-package")
        try press(titled("好"))
        try wait("failed installation releases its gate") { identified("modelInstall.cancelAction") == nil }
        guard !manager.fileExists(atPath: destination.path) else { throw Failure.check("Invalid source modified the installed model") }
    }
    try beginInstall(source)
    if scenario == "complete" || scenario == "failure-retry" {
        try wait("model installation completed", timeout: 90) {
            guard let alert = titled("好") else { return false }
            return attribute(alert, kAXEnabledAttribute) as? Bool == true && manager.fileExists(atPath: destination.appendingPathComponent("VOSRSD2Encoder.mlmodelc").path)
        }
        capture("completed")
        try press(titled("好"))
        let manifestURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/VOSR-COREML-MANIFEST.json")
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as! [String: Any]
        let artifacts = manifest["artifacts"] as! [[String: Any]]
        for artifact in artifacts {
            let relative = artifact["path"] as! String
            let file = destination.appendingPathComponent(relative)
            guard (try file.resourceValues(forKeys: [.fileSizeKey])).fileSize == (artifact["bytes"] as? Int) else {
                throw Failure.check("Installed file size differs from source-controlled manifest: \(relative)")
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let data = try handle.read(upToCount: 4 * 1024 * 1024), !data.isEmpty { hasher.update(data: data) }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == artifact["sha256"] as? String else { throw Failure.check("Installed checksum differs: \(relative)") }
        }
        print("Verified all \(artifacts.count) installed model sizes and SHA-256 hashes")
        app.terminate()
        try wait("completed installation permits normal quit") { !isAlive(app.processIdentifier) }
        print("Model install lifecycle passed: \(scenario); isolated models at \(destination.path)")
        return
    }
    try wait("test-owned real extraction child") {
        guard let child = try? processes().first(where: {
            $0.parent == app.processIdentifier && $0.command.hasPrefix("/usr/bin/ditto -x -k ") && $0.command.contains(source.path)
        }), let path = child.command.split(separator: " ").last,
              String(path).contains("/jgv-vosr-install-") else { return false }
        let directory = URL(fileURLWithPath: String(path), isDirectory: true)
        guard directory.lastPathComponent.hasPrefix("jgv-vosr-install-") else { return false }
        guard Darwin.kill(child.pid, SIGSTOP) == 0 else { return false }
        ownedChild = (child.pid, child.command, directory)
        return true
    }
    guard let child = ownedChild,
          manager.fileExists(atPath: destination.deletingLastPathComponent().appendingPathComponent(".jgv-vosr-install.lock").path) else {
        throw Failure.check("Installer destination was not isolated")
    }
    try Data(child.directory.path.utf8).write(to: root.appendingPathComponent("owned-install-directory.txt"))
    try Data(String(child.pid).utf8).write(to: root.appendingPathComponent("owned-install-child.pid"))
    capture("installing")
    if scenario == "quit" {
        app.terminate()
        try wait("installation quit confirmation") { !isAlive(app.processIdentifier) || titled("安全停止并退出") != nil }
        guard isAlive(app.processIdentifier) else {
            print("Defect reproduced: app exited; child alive = \(isAlive(child.pid)); extraction directory exists = \(manager.fileExists(atPath: child.directory.path))")
            throw Failure.check("Quit did not wait for model installation")
        }
        capture("quit-confirmation")
        try press(titled("继续安装"))
        spin(0.2)
        guard isAlive(app.processIdentifier), isAlive(child.pid) else { throw Failure.check("Declining quit interrupted installation") }
        app.terminate()
        try wait("second installation quit confirmation") { titled("安全停止并退出") != nil }
        try press(titled("安全停止并退出"))
        try wait("application exits after installation cleanup", timeout: 12) { !isAlive(app.processIdentifier) }
    } else {
        try wait("persistent model-install progress and cancel action") {
            identified("modelInstall.actionProgress") != nil && identified("modelInstall.cancelAction") != nil
        }
        if scenario == "keyboard" { sendKey(47, flags: .maskCommand) }
        else { try press(identified("modelInstall.cancelAction")) }
        try wait("cancel action disables during safe shutdown") {
            guard let button = identified("modelInstall.cancelAction") else { return true }
            return attribute(button, kAXEnabledAttribute) as? Bool == false
        }
        try wait("cancelled installer releases its UI gate") { identified("modelInstall.cancelAction") == nil }
        guard isAlive(app.processIdentifier) else { throw Failure.check("Cancel must not exit the app") }
        try wait("cancelled status is retained without stale progress") {
            guard let result = identified("modelInstall.result") else { return false }
            return attribute(result, kAXValueAttribute) as? String == "模型安装已取消"
        }
        capture("cancelled")
        app.terminate()
        try wait("cancelled installation permits normal quit") { !isAlive(app.processIdentifier) }
    }
    guard !isAlive(child.pid), !manager.fileExists(atPath: child.directory.path) else { throw Failure.check("Installation child or extraction directory survived cleanup") }
    guard !manager.fileExists(atPath: destination.path) else { throw Failure.check("Cancelled preparation must not commit a model") }
    print("Model install lifecycle passed: \(scenario); exact extraction process exited, temporary directory removed, destination unchanged")
}
setbuf(stdout, nil)
do { try run() }
catch { fputs("Model install lifecycle failed: \(error)\n", stderr); exit(1) }
