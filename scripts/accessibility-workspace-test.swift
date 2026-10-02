import AppKit
import ApplicationServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Native AX and keyboard regression. Preferences are enabled only in custom
// views in this isolated process; this is not a system-settings/VoiceOver audit.
enum Failure: Error { case check(String) }
final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?
    private var completed = false
    func finish(_ value: NSRunningApplication?) {
        lock.lock(); defer { lock.unlock() }
        application = value; completed = true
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
func value(_ element: AXUIElement?) -> String {
    guard let element else { return "" }
    return attribute(element, kAXValueDescriptionAttribute) as? String
        ?? attribute(element, kAXValueAttribute) as? String ?? ""
}
func wait(_ message: String, timeout: Double = 20, until check: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !check() && Date() < deadline { spin(0.05) }
    guard check() else { throw Failure.check(message) }
    print("Verified \(message)")
}
@MainActor
func run() throws {
    let args = CommandLine.arguments
    guard args.count >= 7, let width = Double(args[4]), [760, 1180].contains(width),
          let height = Double(args[5]) else {
        throw Failure.check("Usage: APP FRESH_ROOT light|dark|high-contrast-light|high-contrast-dark WIDTH HEIGHT normal|comma-separated-accessibility-flags [--baseline]")
    }
    guard AXIsProcessTrusted() else { throw Failure.check("Accessibility permission required") }
    let baseline = args.contains("--baseline")
    let appURL = URL(fileURLWithPath: args[1])
    let root = URL(fileURLWithPath: args[2], isDirectory: true)
    guard !FileManager.default.fileExists(atPath: root.path) else { throw Failure.check("ROOT must be fresh") }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.jiguang.visionmac").isEmpty else {
        throw Failure.check("Quit the existing app before native UI testing")
    }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let requested = args[6] == "normal" ? "" : args[6]
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = [
        "JGV_UI_SMOKE_TEST_ROOT": root.path,
        "JGV_UI_TEST_APPEARANCE": args[3],
        "JGV_UI_TEST_ACCESSIBILITY": requested
    ]
    let launch = LaunchState()
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, _ in launch.finish(app) }
    try wait("isolated app launch") { launch.snapshot.done }
    guard let app = launch.snapshot.app else { throw Failure.check("Could not launch app") }
    defer {
        app.terminate()
        let deadline = Date().addingTimeInterval(8)
        while !app.isTerminated && Date() < deadline { spin(0.1) }
        if !app.isTerminated { app.forceTerminate(); spin(0.5) }
    }
    app.activate(options: [])
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    func find(_ id: String) -> AXUIElement? {
        descendants(ax).first { attribute($0, kAXIdentifierAttribute) as? String == id }
    }
    func press(_ id: String) throws {
        guard let element = find(id), attribute(element, kAXEnabledAttribute) as? Bool != false,
              AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else {
            throw Failure.check("Unavailable action: \(id)")
        }
    }
    func key(_ code: CGKeyCode, flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            event?.flags = flags
            event?.postToPid(app.processIdentifier)
        }
    }
    func capture(_ name: String) throws {
        spin(0.35)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        guard let window = windows.first(where: {
            guard ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  let bounds = $0[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
            return (bounds["Width"] ?? 0) > 100 && (bounds["Height"] ?? 0) > 100
        }), let number = window[kCGWindowNumber as String] as? UInt32 else { throw Failure.check("Missing capture window") }
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(number), root.appendingPathComponent(name + ".png").path]
        try task.run(); task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure.check("Screenshot failed") }
    }
    try wait("main window") { find("toolbar.inspector") != nil }
    guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first else {
        throw Failure.check("Missing main window")
    }
    var size = CGSize(width: width, height: height)
    guard AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) == .success else {
        throw Failure.check("Window resize failed")
    }
    let reportURL = root.appendingPathComponent("accessibility-profile.json")
    try wait("app records actual and effective accessibility preferences") {
        FileManager.default.fileExists(atPath: reportURL.path)
    }
    let report = try JSONSerialization.jsonObject(with: Data(contentsOf: reportURL)) as! [String: Any]
    let effective = report["effective"] as! [String: Bool]
    let mappings = ["reduce-transparency": "reduceTransparency", "reduce-motion": "reduceMotion",
                    "increased-contrast": "increasedContrast", "show-borders": "showBorders"]
    for flag in requested.split(separator: ",").map(String.init) {
        guard let property = mappings[flag], effective[property] == true else { throw Failure.check("Override not active: \(flag)") }
    }
    print("Custom-view accessibility profile: \(effective)")
    try capture("01-empty")

    let fixture = root.appendingPathComponent("Accessibility preview — long filename sample.png")
    let context = CGContext(data: nil, width: 800, height: 500, bitsPerComponent: 8, bytesPerRow: 3200,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.12, green: 0.26, blue: 0.38, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 800, height: 500))
    context.setFillColor(CGColor(red: 0.94, green: 0.64, blue: 0.28, alpha: 1))
    context.fillEllipse(in: CGRect(x: 500, y: 280, width: 110, height: 110))
    context.setFillColor(CGColor(red: 0.2, green: 0.47, blue: 0.46, alpha: 1))
    context.move(to: CGPoint(x: 0, y: 0)); context.addLine(to: CGPoint(x: 0, y: 120))
    context.addLine(to: CGPoint(x: 260, y: 340)); context.addLine(to: CGPoint(x: 520, y: 80))
    context.addLine(to: CGPoint(x: 680, y: 240)); context.addLine(to: CGPoint(x: 800, y: 110))
    context.addLine(to: CGPoint(x: 800, y: 0)); context.closePath(); context.fillPath()
    let destination = CGImageDestinationCreateWithURL(fixture as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    guard CGImageDestinationFinalize(destination) else { throw Failure.check("Fixture write failed") }
    NSWorkspace.shared.open([fixture], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    try wait("file imported and preview loaded") {
        value(find("workspace.preview.filename")) == fixture.lastPathComponent && find("workspace.preview.dimensions") != nil
    }
    try capture("02-imported")
    if !baseline {
        try wait("queue button exposes expanded state") { value(find("workspace.queue.toggle")) == "已展开" }
    }
    try press("workspace.queue.toggle")
    try wait("queue collapse preserves selected preview") {
        find("queue.list") == nil && value(find("workspace.preview.filename")) == fixture.lastPathComponent
    }
    if !baseline {
        try wait("queue button exposes collapsed state") { value(find("workspace.queue.toggle")) == "已折叠" }
    }
    try press("workspace.queue.toggle")
    try wait("queue returns") { find("queue.list") != nil }
    guard let resize = find("workspace.queue.resize"),
          AXUIElementSetAttributeValue(resize, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        throw Failure.check("Queue resize must be keyboard focusable")
    }
    key(126)
    try wait("Up adjusts queue height") { value(find("workspace.queue.resize")) == "200" }
    key(125)
    try wait("Down restores queue height") { value(find("workspace.queue.resize")) == "180" }
    key(34, flags: [.maskCommand, .maskAlternate])
    if width < 1000 {
        try wait("compact settings opens by keyboard") { find("workspace.inspector.close") != nil }
        try capture("03-inspector")
        key(53)
        try wait("Escape closes compact settings") { find("workspace.inspector.close") == nil }
    } else {
        try wait("wide inspector hides by keyboard") { find("workspace.inspector") == nil }
        key(34, flags: [.maskCommand, .maskAlternate])
        try wait("wide inspector returns by keyboard") { find("workspace.inspector") != nil }
    }
    key(35, flags: [.maskCommand, .maskAlternate])
    try wait("current input opens model comparison", timeout: 90) { find("preview.modelSheet.close") != nil }
    try wait("comparison names the selected input") { value(find("preview.modelSheet.input")).hasPrefix(fixture.lastPathComponent) }
    let sliderID = "preview.modelSheet.comparison.slider"
    guard let slider = find(sliderID), attribute(slider, kAXRoleAttribute) as? String == kAXSliderRole else {
        throw Failure.check("Comparison requires a native AX slider")
    }
    func percentage() -> Int? {
        let text = value(find("preview.modelSheet.comparison"))
        let prefix = text.split(separator: "%").first ?? ""
        return Int(String(prefix.reversed().prefix { $0.isNumber }.reversed()))
    }
    try wait("comparison starts at 50 percent") { percentage() == 50 }
    try capture("04-comparison-initial")
    guard AXUIElementSetAttributeValue(slider, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        throw Failure.check("Slider cannot receive keyboard focus")
    }
    spin(0.2)
    try capture("04-comparison-before-keyboard")
    try wait("slider exposes actual keyboard focus") {
        attribute(slider, kAXFocusedAttribute) as? Bool == true
    }
    key(124)
    try wait("Right adjusts comparison by exactly one percent") { percentage() == 51 }
    key(123)
    try wait("Left restores comparison") { percentage() == 50 }
    guard AXUIElementPerformAction(slider, kAXIncrementAction as CFString) == .success else {
        throw Failure.check("Slider has no accessibility increment action")
    }
    try wait("assistive increment adjusts comparison") { (percentage() ?? 0) > 50 }
    guard AXUIElementPerformAction(slider, kAXDecrementAction as CFString) == .success else {
        throw Failure.check("Slider has no accessibility decrement action")
    }
    try wait("assistive decrement restores comparison") { percentage() == 50 }
    try capture("04-comparison")
    for _ in 0..<110 { key(124) }
    try wait("comparison upper bound is 100 percent") { percentage() == 100 }
    for _ in 0..<210 { key(123) }
    try wait("comparison lower bound is zero percent") { percentage() == 0 }
    try press("preview.modelSheet.close")
    try wait("closing comparison preserves input") {
        find("preview.modelSheet.close") == nil && value(find("workspace.preview.filename")) == fixture.lastPathComponent
    }
    print("Accessibility workspace regression passed: \(args[3]), \(Int(width)) × \(Int(height)), \(args[6])")
}
do { setbuf(stdout, nil); try MainActor.assumeIsolated { try run() } }
catch { fputs("Accessibility workspace regression failed: \(error)\n", stderr); exit(1) }
