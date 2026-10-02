import AppKit
import ApplicationServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Native, isolated warning/decision-flow regression. No image processing starts
// except the explicitly requested local comparison of this generated fixture.
enum Failure: Error { case check(String) }
final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?
    private var completed = false
    func finish(_ app: NSRunningApplication?) {
        lock.lock(); defer { lock.unlock() }
        application = app; completed = true
    }
    var snapshot: (app: NSRunningApplication?, done: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (application, completed)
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
func descendants(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 40 else { return [] }
    return [element] + (attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [])
        .flatMap { descendants($0, depth: depth + 1) }
}
func text(_ element: AXUIElement?) -> String {
    guard let element else { return "" }
    return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute]
        .compactMap { attribute(element, $0) as? String }.joined(separator: " ")
}
func frame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero, dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
    return CGRect(origin: origin, size: dimensions)
}
func wait(_ message: String, timeout: Double = 20, until check: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !check() && Date() < deadline { spin(0.04) }
    guard check() else { throw Failure.check(message) }
    print("Verified \(message)")
}

@MainActor
func run() throws {
    setbuf(stdout, nil)
    let args = CommandLine.arguments
    guard args.count >= 7, let width = Double(args[4]), [760, 1180].contains(width), let height = Double(args[5]) else {
        throw Failure.check("Usage: APP FRESH_ROOT light|dark WIDTH HEIGHT normal|accessibility-flags [--baseline]")
    }
    let baseline = args.contains("--baseline"), root = URL(fileURLWithPath: args[2], isDirectory: true)
    guard AXIsProcessTrusted(), !FileManager.default.fileExists(atPath: root.path) else {
        throw Failure.check("Require Accessibility permission and a fresh ROOT")
    }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.jiguang.visionmac").isEmpty else {
        throw Failure.check("Quit existing app before isolated UI testing")
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let appURL = URL(fileURLWithPath: args[1]), launch = LaunchState(), config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.environment = ["JGV_UI_SMOKE_TEST_ROOT": root.path, "JGV_UI_TEST_APPEARANCE": args[3],
                          "JGV_UI_TEST_ACCESSIBILITY": args[6] == "normal" ? "" : args[6]]
    NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, _ in launch.finish(app) }
    try wait("isolated application launches") { launch.snapshot.done }
    guard let app = launch.snapshot.app else { throw Failure.check("Launch failed") }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    func find(_ id: String) -> AXUIElement? { descendants(ax).first { attribute($0, kAXIdentifierAttribute) as? String == id } }
    defer {
        if let cancel = find("preview.cancelAction") {
            _ = AXUIElementPerformAction(cancel, kAXPressAction as CFString)
            let deadline = Date().addingTimeInterval(20)
            while find("preview.cancelAction") != nil && Date() < deadline { spin(0.05) }
        }
        app.terminate()
        let deadline = Date().addingTimeInterval(8)
        while !app.isTerminated && Date() < deadline { spin(0.05) }
    }
    app.activate(options: [])
    try wait("main window appears") { find("toolbar.inspector") != nil }
    guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first else { throw Failure.check("No window") }
    var size = CGSize(width: width, height: height)
    guard AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) == .success else {
        throw Failure.check("Cannot resize")
    }
    func currentWindowFrame() -> CGRect? {
        // SwiftUI can replace the AX window proxy as inspectors and sheets
        // transition. Re-query the owning window instead of retaining a proxy.
        (attribute(ax, kAXWindowsAttribute) as? [AXUIElement] ?? [])
            .compactMap(frame).first { abs($0.width - width) < 2 && abs($0.height - height) < 2 }
    }
    func press(_ id: String) throws {
        guard let element = find(id), attribute(element, kAXEnabledAttribute) as? Bool != false,
              AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { throw Failure.check("Unavailable control: \(id)") }
    }
    func chooseEngine(_ title: String) throws {
        try wait("engine picker is ready") {
            guard let picker = find("settings.imageEngine") else { return false }
            return attribute(picker, kAXEnabledAttribute) as? Bool != false
        }
        try press("settings.imageEngine")
        try wait("engine menu appears") {
            descendants(ax).contains { attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole && text($0).contains(title) }
        }
        guard let item = descendants(ax).first(where: {
            attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole && text($0).contains(title)
        }), AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { throw Failure.check("Cannot choose engine") }
        try wait("engine selection becomes \(title)") { text(find("settings.imageEngine")).contains(title) }
    }
    func capture(_ name: String) throws {
        app.activate(options: [])
        try wait("capture uses the active application") { app.isActive }
        spin(0.4)
        guard app.isActive else { throw Failure.check("Capture interrupted by focus change") }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        guard let captured = windows.first(where: {
            guard ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  let bounds = $0[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return abs((bounds["Width"] ?? 0) - width) < 2 && abs((bounds["Height"] ?? 0) - height) < 2
        }), let number = captured[kCGWindowNumber as String] as? UInt32 else { throw Failure.check("No capture window") }
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(number), root.appendingPathComponent(name + ".png").path]
        try task.run(); task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure.check("Screenshot failed") }
    }
    func verifyNotice(_ id: String) throws {
        let notice = find(id)
        if baseline { print("Baseline \(id): \(notice == nil ? "missing" : text(notice))"); return }
        guard text(notice).contains("不保留透明度"), let notice, let bounds = frame(notice),
              let windowBounds = currentWindowFrame(), bounds.height > 8, windowBounds.contains(bounds) else {
            throw Failure.check("Missing, unclear or clipped notice: \(id)")
        }
        print("Verified accessible, visible notice \(id): \(bounds)")
    }

    let fixture = root.appendingPathComponent("Transparent input — long filename sample.png")
    let context = CGContext(data: nil, width: 512, height: 320, bitsPerComponent: 8, bytesPerRow: 2048,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.35, blue: 0.6, alpha: 0.5))
    context.fill(CGRect(x: 0, y: 0, width: 512, height: 320))
    context.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 0.8))
    context.fillEllipse(in: CGRect(x: 280, y: 150, width: 130, height: 130))
    let destination = CGImageDestinationCreateWithURL(fixture as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw Failure.check("Fixture failed") }
    NSWorkspace.shared.open([fixture], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    try wait("transparent fixture is previewed") { text(find("workspace.preview.filename")).contains(fixture.lastPathComponent) && find("workspace.preview.dimensions") != nil }
    if width < 1000 { try press("toolbar.inspector") }
    try wait("inspector is ready") { find("settings.imageEngine") != nil }
    try chooseEngine("生成式重绘（实验）")
    try verifyNotice("settings.generativeOutputNotice")
    try capture("01-generative-inspector")
    if width < 1000 { try press("workspace.inspector.close") } else { try press("toolbar.inspector") }
    try wait("inspector is hidden") { find("settings.imageEngine") == nil }
    try verifyNotice("processing.generativeOutputNotice")
    if !baseline {
        guard text(find("processing.start")).contains("不保留透明度") else { throw Failure.check("Start action lacks accessible warning") }
    }
    try capture("02-before-start")
    try press("toolbar.inspector")
    try chooseEngine("忠实超分（推荐）")
    try wait("faithful choice removes generative-only warnings") {
        find("settings.generativeOutputNotice") == nil && find("processing.generativeOutputNotice") == nil
    }
    guard find("processing.cancel") == nil, text(find("workspace.preview.filename")).contains(fixture.lastPathComponent) else {
        throw Failure.check("Choosing faithful must preserve input and not start processing")
    }
    try press("preview.compareEngines")
    try wait("both actual engine previews complete", timeout: 180) { find("preview.engineSheet.close") != nil }
    // AX exposes sheet controls before the presentation animation has settled.
    // Capture and retain their actual geometry before asserting containment.
    try capture("03-engine-comparison")
    let geometry: [String: Any] = [
        "appIsActive": app.isActive,
        "owningWindow": currentWindowFrame().map(NSStringFromRect) ?? "missing",
        "controls": ["preview.engineSheet.close", "preview.chooseEngine.faithful",
                     "preview.chooseEngine.generative", "preview.engineSheet.generativeOutputNotice"]
            .map { id in ["identifier": id, "frame": find(id).flatMap(frame).map(NSStringFromRect) ?? "missing"] }
    ]
    try JSONSerialization.data(withJSONObject: geometry, options: [.prettyPrinted, .sortedKeys])
        .write(to: root.appendingPathComponent("comparison-geometry.json"))
    try verifyNotice("preview.engineSheet.generativeOutputNotice")
    guard let close = find("preview.engineSheet.close"), let closeFrame = frame(close),
          let left = find("preview.chooseEngine.faithful"), let right = find("preview.chooseEngine.generative"),
          let leftFrame = frame(left), let rightFrame = frame(right), let windowFrame = currentWindowFrame(),
          [closeFrame, leftFrame, rightFrame].allSatisfy({ windowFrame.contains($0) }) else {
        throw Failure.check("Comparison decisions clipped")
    }
    if !baseline, let notice = find("preview.engineSheet.generativeOutputNotice"), let bounds = frame(notice) {
        guard !bounds.intersects(leftFrame), !bounds.intersects(rightFrame) else { throw Failure.check("Notice overlaps decisions") }
    }
    try press("preview.chooseEngine.generative")
    try wait("comparison choice returns to workspace without starting") {
        find("preview.engineSheet.close") == nil && find("processing.cancel") == nil
    }
    try verifyNotice("processing.generativeOutputNotice")
    print("Generative guidance regression passed: \(args[3]) \(width)×\(height), baseline=\(baseline)")
}
MainActor.assumeIsolated {
    do { try run() }
    catch { FileHandle.standardError.write(Data("Generative guidance failed: \(error)\n".utf8)); exit(1) }
}
