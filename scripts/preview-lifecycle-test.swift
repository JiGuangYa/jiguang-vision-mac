import AppKit
import ApplicationServices
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Run against a disposable copy containing realesrgan-ui-smoke-wrapper.sh.
// APP ROOT models|engines|settings active|completed|source-changed (settings: completed only)
enum Failure: Error { case check(String) }
final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?
    private var finished = false
    func complete(_ application: NSRunningApplication?) {
        lock.lock(); defer { lock.unlock() }
        self.application = application; finished = true
    }
    var snapshot: (application: NSRunningApplication?, finished: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (application, finished)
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
        if let result = find(child, matching: matching, depth: depth + 1) { return result }
    }
    return nil
}
func wait(_ message: String, timeout: Double = 20, until check: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !check() && Date() < deadline { spin(0.05) }
    guard check() else { throw Failure.check(message) }
    print("Verified \(message)")
}
func run() throws {
    let arguments = CommandLine.arguments
    guard arguments.count == 5, ["models", "engines", "settings"].contains(arguments[3]),
          ["active", "completed", "source-changed"].contains(arguments[4]) else {
        throw Failure.check("Usage: APP ROOT models|engines|settings active|completed|source-changed")
    }
    guard AXIsProcessTrusted() else { throw Failure.check("Accessibility permission required") }
    let fileManager = FileManager.default
    let appURL = URL(fileURLWithPath: arguments[1])
    let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
    guard !fileManager.fileExists(atPath: root.path) else { throw Failure.check("ROOT must be a fresh test directory") }
    let temporary = root.appendingPathComponent("tmp", isDirectory: true)
    let pidFile = root.appendingPathComponent("owned-preview-child.pid")
    let directoryFile = root.appendingPathComponent("owned-preview-directory.txt")
    let previewReady = root.appendingPathComponent("preview-ready")
    let previewRelease = root.appendingPathComponent("preview-release")
    let active = arguments[4] == "active"
    let sourceChanged = arguments[4] == "source-changed"
    let engines = arguments[3] == "engines"
    guard arguments[3] != "settings" || (!active && !sourceChanged) else { throw Failure.check("Settings has no active inference") }
    try fileManager.createDirectory(at: temporary, withIntermediateDirectories: true)
    let fixture = root.appendingPathComponent("Lifecycle input.png")
    let context = CGContext(data: nil, width: 240, height: 160, bitsPerComponent: 8, bytesPerRow: 960,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
    context.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1))
    context.fillEllipse(in: CGRect(x: 110, y: 50, width: 90, height: 90))
    let destination = CGImageDestinationCreateWithURL(fixture as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw Failure.check("Fixture write") }

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = ["JGV_UI_SMOKE_TEST_ROOT": root.path, "TMPDIR": temporary.path + "/",
                                 "JGV_UI_SMOKE_PREVIEW_DIRECTORY": directoryFile.path]
    if active { configuration.environment["JGV_UI_SMOKE_PREVIEW_STUBBORN_PID"] = pidFile.path }
    if sourceChanged {
        configuration.environment["JGV_UI_SMOKE_PREVIEW_READY"] = previewReady.path
        configuration.environment["JGV_UI_SMOKE_PREVIEW_RELEASE"] = previewRelease.path
    }
    let launch = LaunchState()
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, _ in
        launch.complete(app)
    }
    try wait("isolated application launch") { launch.snapshot.finished }
    guard let app = launch.snapshot.application else { throw Failure.check("Launch failed") }
    func appHasExited() -> Bool {
        if app.isTerminated { return true }
        errno = 0
        return Darwin.kill(app.processIdentifier, 0) == -1 && errno == ESRCH
    }
    defer {
        if sourceChanged { try? Data("release".utf8).write(to: previewRelease) }
        // An identified test child cannot be allowed to survive a failing test.
        // The wrapper uses this exact PID for /bin/sleep and never a real GPU job.
        if let text = try? String(contentsOf: pidFile, encoding: .utf8), let pid = Int32(text), pid > 1 {
            let check = Process(); check.executableURL = URL(fileURLWithPath: "/bin/ps")
            check.arguments = ["-p", String(pid), "-o", "command="]
            let output = Pipe(); check.standardOutput = output
            try? check.run(); check.waitUntilExit()
            let command = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if command == "/bin/sleep 60" { _ = Darwin.kill(pid, SIGKILL) }
        }
        if !appHasExited() { app.forceTerminate(); spin(0.5) }
    }
    app.activate(options: [])
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    func identified(_ id: String) -> AXUIElement? {
        find(ax) { attribute($0, kAXIdentifierAttribute) as? String == id }
    }
    func namedButton(_ name: String) -> AXUIElement? {
        find(ax) { element in
            attribute(element, kAXRoleAttribute) as? String == kAXButtonRole &&
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { key in
                    attribute(element, key) as? String == name
                }
        }
    }
    func press(_ button: AXUIElement?) throws {
        guard let button, AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else {
            throw Failure.check("Missing or unavailable button")
        }
    }
    func captureConfirmation() throws {
        spin(0.25)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        guard let window = windows.first(where: {
            guard ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  let bounds = $0[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return (bounds["Width"] ?? 0) > 100 && (bounds["Height"] ?? 0) > 100
        }),
              let number = window[kCGWindowNumber as String] as? UInt32 else { return }
        let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", String(number), root.appendingPathComponent("quit-confirmation.png").path]
        try capture.run(); capture.waitUntilExit()
    }
    func dumpQuitState() {
        _ = find(ax) { element in
            if let role = attribute(element, kAXRoleAttribute) as? String, [kAXButtonRole, kAXStaticTextRole].contains(role) {
                let values = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].compactMap { attribute(element, $0) as? String }
                print("Quit state: \(role) \(values)")
            }
            return false
        }
    }
    func keyboardQuit() {
        app.activate(options: [])
        spin(0.2)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: down)
            event?.flags = .maskCommand
            event?.postToPid(app.processIdentifier)
        }
    }
    try wait("main window") { identified("toolbar.inspector") != nil }
    if arguments[3] == "settings" {
        guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first else { throw Failure.check("Missing main window") }
        var size = CGSize(width: 760, height: 620)
        guard AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) == .success else {
            throw Failure.check("Cannot resize to compact settings layout")
        }
        spin(0.3)
        try press(identified("toolbar.inspector"))
        try wait("compact autosaved settings sheet") { identified("workspace.inspector.close") != nil }
        keyboardQuit()
        try wait("Command-Q exits directly from autosaved settings") { appHasExited() }
        print("Preview lifecycle passed: settings, completed")
        return
    }
    // The comparison actions live in the inspector, which only the wide
    // layout shows; the window may reopen at a compact saved size.
    if let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first {
        var size = CGSize(width: 1180, height: 780)
        _ = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        spin(0.3)
    }
    NSWorkspace.shared.open([fixture], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    let action = engines ? "preview.compareEngines" : "preview.compareModels"
    try wait("selected preview action enabled") {
        guard let button = identified(action) else { return false }
        return attribute(button, kAXEnabledAttribute) as? Bool == true
    }
    try press(identified(action))
    let resultSheet = engines ? "preview.engineSheet.close" : "preview.modelSheet.close"
    if active {
        try wait("test-owned stubborn preview process started") { fileManager.fileExists(atPath: pidFile.path) }
    } else if sourceChanged {
        try wait("comparison crop is fixed before external source replacement") { fileManager.fileExists(atPath: previewReady.path) }
        let sourceBytes = try Data(contentsOf: fixture)
        try sourceBytes.write(to: fixture, options: .atomic)
        try Data("release".utf8).write(to: previewRelease)
    } else {
        try wait("comparison result displayed", timeout: 180) { identified(resultSheet) != nil }
        // The interactive canvas exists only once both images have decoded.
        try wait("decoded comparison images displayed") {
            identified(engines ? "preview.engineSheet.comparison" : "preview.modelSheet.comparison") != nil
        }
    }
    func previewDirectories() -> [URL] {
        guard let path = try? String(contentsOf: directoryFile, encoding: .utf8) else { return [] }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        guard directory.lastPathComponent.hasPrefix("jgv-preview-") || directory.lastPathComponent.hasPrefix("jgv-engine-preview-") else { return [] }
        return fileManager.fileExists(atPath: directory.path) ? [directory] : []
    }
    if sourceChanged {
        try wait("changed source comparison reports an error", timeout: 180) {
            find(ax) { element in
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { key in
                    (attribute(element, key) as? String ?? "").contains("素材在加载预览期间发生变化")
                }
            } != nil
        }
        guard identified(resultSheet) == nil, previewDirectories().isEmpty else {
            throw Failure.check("Changed-source comparison exposed stale results or retained its cache")
        }
        try captureConfirmation()
        try press(namedButton("好"))
        try wait("changed-source failure releases the launch gate") {
            guard let button = identified(action) else { return false }
            return attribute(button, kAXEnabledAttribute) as? Bool == true
        }
        try press(identified(action))
        try wait("retry on current source completes", timeout: 180) { identified(resultSheet) != nil }
        try press(identified(resultSheet))
        try wait("retry result closes and cleans its cache") { identified(resultSheet) == nil && previewDirectories().isEmpty }
        keyboardQuit()
        try wait("application exits normally after changed-source retry") { appHasExited() }
        print("Preview lifecycle passed: \(arguments[3]), source-changed; stale result rejected, cache cleaned, retry succeeds")
        return
    }
    guard !previewDirectories().isEmpty else { throw Failure.check("Preview cache must be isolated and observable") }
    spin(0.5)
    if active {
        print("Quit request accepted: \(app.terminate())")
    } else {
        keyboardQuit()
        print("Sent Command-Q from completed comparison")
    }
    if active {
        do {
            try wait("quit is confirmed while preview runs") { appHasExited() || namedButton("退出并取消预览") != nil }
        } catch {
            dumpQuitState()
            throw error
        }
        guard !appHasExited() else {
            let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8))!
            print("App exited; test child still alive: \(Darwin.kill(pid, 0) == 0); preview directories: \(previewDirectories().count)")
            throw Failure.check("App exited without cancelling/waiting for preview")
        }
        try captureConfirmation()
        try press(namedButton("继续预览"))
        spin(0.3)
        guard !appHasExited(), identified("preview.cancelAction") != nil else {
            throw Failure.check("Declining quit must preserve active preview")
        }
        print("Verified declining quit preserves active preview")
        app.terminate()
        try wait("second quit confirmation") { namedButton("退出并取消预览") != nil }
        try press(namedButton("退出并取消预览"))
    }
    let started = Date()
    do {
        try wait("application exits after cleanup", timeout: 12) { appHasExited() }
    } catch {
        dumpQuitState(); try captureConfirmation()
        throw error
    }
    if active {
        let pid = Int32(try String(contentsOf: pidFile, encoding: .utf8))!
        errno = 0
        guard Darwin.kill(pid, 0) == -1, errno == ESRCH else { throw Failure.check("Orphan preview child survived exit") }
        guard Date().timeIntervalSince(started) < 8 else { throw Failure.check("Shutdown exceeded bounded child grace period") }
        print("Verified stubborn child has exited")
    }
    guard previewDirectories().isEmpty else { throw Failure.check("Preview directory survived normal exit") }
    print("Preview lifecycle passed: \(arguments[3]), \(arguments[4]); no orphan child or preview directory")
}
do { try run() }
catch { fputs("Preview lifecycle failed: \(error)\n", stderr); exit(1) }
