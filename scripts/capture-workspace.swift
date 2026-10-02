import AppKit
import ApplicationServices
import Foundation

// Isolated, repeatable native-window evidence. No user defaults or queue are reused.
setbuf(stdout, nil)
let args = CommandLine.arguments
guard args.count >= 5 else { fatalError("capture-workspace.swift APP OUTPUT ROOT APPEARANCE [WIDTH HEIGHT]") }
let appURL = URL(fileURLWithPath: args[1])
let output = URL(fileURLWithPath: args[2])
let root = URL(fileURLWithPath: args[3])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
func spin(_ seconds: Double) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.03)) }
}
func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(element, name as CFString, &value)
    return value
}
func find(_ element: AXUIElement, _ id: String, depth: Int = 0) -> AXUIElement? {
    if attribute(element, kAXIdentifierAttribute) as? String == id { return element }
    guard depth < 35 else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let match = find(child, id, depth: depth + 1) { return match }
    }
    return nil
}
let config = NSWorkspace.OpenConfiguration()
config.createsNewApplicationInstance = true
config.environment = ["JGV_UI_SMOKE_TEST_ROOT": root.path, "JGV_UI_TEST_APPEARANCE": args[4]]
var app: NSRunningApplication?
var done = false
NSWorkspace.shared.openApplication(at: appURL, configuration: config) { result, error in
    app = result; done = true
    if let error { print(error) }
}
while !done { spin(0.05) }
guard let app else { fatalError("Cannot launch app") }
defer { app.terminate(); spin(1) }
spin(2)
app.activate(options: [])
let ax = AXUIElementCreateApplication(app.processIdentifier)
if let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first {
    var size = CGSize(width: args.count > 5 ? Double(args[5])! : 1180, height: args.count > 6 ? Double(args[6])! : 820)
    AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
}
func capture(_ name: String) {
    spin(0.5)
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
    guard let window = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 }),
          let number = window[kCGWindowNumber as String] as? UInt32 else { print("Missing window: \(name)"); return }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    process.arguments = ["-x", "-o", "-l", String(number), output.appendingPathComponent(name + ".png").path]
    try? process.run(); process.waitUntilExit()
    print("Captured \(name)")
}
func press(_ id: String) -> Bool {
    guard let element = find(ax, id), attribute(element, kAXEnabledAttribute) as? Bool != false else { print("Unavailable: \(id)"); return false }
    return AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
}
func sendKey(_ code: CGKeyCode, flags: CGEventFlags = []) {
    for down in [true, false] {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        event?.flags = flags
        event?.postToPid(app.processIdentifier)
    }
}
func assertState(_ message: String, _ check: () -> Bool) {
    let deadline = Date().addingTimeInterval(10)
    while !check() && Date() < deadline { spin(0.1) }
    guard check() else { fatalError("Workspace verification failed: \(message)") }
    print("Verified \(message)")
}
func leaveVisibleInBackground() {
    // Activation requests are asynchronous. Validate observed state rather
    // than treating NSRunningApplication's immediate return as completion.
    _ = app.hide()
    assertState("isolated application becomes hidden") { app.isHidden }
    _ = app.unhide()
    assertState("isolated application is visible without activation") { !app.isHidden && !app.isActive }
}
func selectedName() -> String {
    guard let label = find(ax, "workspace.preview.filename") else { return "" }
    return attribute(label, kAXValueAttribute) as? String ?? ""
}
func accessibleValue(_ element: AXUIElement) -> String {
    attribute(element, kAXValueAttribute) as? String
        ?? attribute(element, kAXValueDescriptionAttribute) as? String ?? ""
}
func selectRow(_ file: URL) {
    guard var target = find(ax, "workspace.queue.item.\(file.lastPathComponent)") else { fatalError("Missing row") }
    for _ in 0..<8 {
        if attribute(target, kAXRoleAttribute) as? String == kAXRowRole {
            guard AXUIElementSetAttributeValue(target, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else { fatalError("Cannot select row") }
            return
        }
        guard let parent = attribute(target, kAXParentAttribute) else { break }
        target = parent as! AXUIElement
    }
    fatalError("Missing native row ancestor")
}
func firstButton(_ element: AXUIElement) -> AXUIElement? {
    if attribute(element, kAXRoleAttribute) as? String == kAXButtonRole { return element }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let button = firstButton(child) { return button }
    }
    return nil
}
func removeRow(_ name: String) {
    guard let row = find(ax, "workspace.queue.item.\(name)"), let button = firstButton(row) else { fatalError("Missing removal action") }
    guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { fatalError("Removal failed") }
}
func descendants(_ element: AXUIElement) -> [AXUIElement] {
    [element] + (attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap(descendants)
}
func frame(_ element: AXUIElement) -> CGRect? {
    guard let origin = attribute(element, kAXPositionAttribute), let dimensions = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero, size = CGSize.zero
    guard AXValueGetValue(origin as! AXValue, .cgPoint, &point),
          AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
    return CGRect(origin: point, size: size)
}
func verifyComparisonLayout(_ kind: String, actionPrefix: String) {
    guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first,
          let windowBounds = frame(window), let close = find(ax, "preview.\(kind).close"),
          let closeBounds = frame(close) else { fatalError("Missing comparison window") }
    let buttons = descendants(window).filter {
        (attribute($0, kAXIdentifierAttribute) as? String ?? "").hasPrefix(actionPrefix)
    }
    guard buttons.count == 2 else { fatalError("Expected two model decision controls") }
    let originalFrames = buttons.compactMap(frame)
    let geometry: [String: Any] = [
        "kind": kind, "appIsActive": app.isActive,
        "owningWindow": NSStringFromRect(windowBounds), "closeButton": NSStringFromRect(closeBounds),
        "decisionButtons": originalFrames.map(NSStringFromRect)
    ]
    try! JSONSerialization.data(withJSONObject: geometry, options: [.prettyPrinted, .sortedKeys])
        .write(to: output.appendingPathComponent("\(kind)-geometry.json"))
    guard originalFrames.count == 2, originalFrames.allSatisfy({ windowBounds.contains($0) && $0.height > 12 }) else {
        fatalError("Decision controls outside owning window: \(geometry)")
    }
    guard windowBounds.contains(closeBounds) else { fatalError("Close control outside owning window: \(geometry)") }
    guard press("preview.\(kind).details") else { fatalError("Cannot expand original previews") }
    spin(0.4)
    for scrollBar in descendants(window) where attribute(scrollBar, kAXRoleAttribute) as? String == kAXScrollBarRole {
        _ = AXUIElementSetAttributeValue(scrollBar, kAXValueAttribute as CFString, 1 as CFNumber)
    }
    spin(0.4)
    guard frame(close) == closeBounds, buttons.compactMap(frame) == originalFrames else {
        fatalError("Header or decisions scrolled away")
    }
    capture("03-\(kind)-expanded")
    _ = press("preview.\(kind).details")
    print("Verified \(kind): two visible decisions, pinned close/footer after scrolling")
}
capture("01-empty")
let fixture = root.appendingPathComponent("Workspace preview — long filename sample.png")
let image = NSImage(size: NSSize(width: 800, height: 500))
image.lockFocus()
if !args.contains("--alpha") && !args.contains("--translucent") {
    NSColor(calibratedRed: 0.12, green: 0.26, blue: 0.38, alpha: 1).setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: 800, height: 500)).fill()
}
let fixtureOpacity: CGFloat = args.contains("--translucent") ? 0.5 : 1
NSColor(calibratedRed: 0.94, green: 0.64, blue: 0.28, alpha: fixtureOpacity).setFill()
NSBezierPath(ovalIn: NSRect(x: 500, y: 280, width: 110, height: 110)).fill()
let hill = NSBezierPath(); hill.move(to: .init(x: 0, y: 0)); hill.line(to: .init(x: 0, y: 120)); hill.line(to: .init(x: 260, y: 340)); hill.line(to: .init(x: 520, y: 80)); hill.line(to: .init(x: 680, y: 240)); hill.line(to: .init(x: 800, y: 110)); hill.line(to: .init(x: 800, y: 0)); hill.close()
NSColor(calibratedRed: 0.20, green: 0.47, blue: 0.46, alpha: fixtureOpacity).setFill(); hill.fill()
image.unlockFocus()
let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
try bitmap.representation(using: .png, properties: [:])!.write(to: fixture)
let openConfig = NSWorkspace.OpenConfiguration()
NSWorkspace.shared.open([fixture], withApplicationAt: appURL, configuration: openConfig) { _, _ in }
spin(4)
capture("02-imported")
if args.contains("--keyboard-checks") {
    guard let resize = find(ax, "workspace.queue.resize") else { fatalError("Missing queue height control") }
    guard AXUIElementSetAttributeValue(resize, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else { fatalError("Queue height is not keyboard focusable") }
    sendKey(126)
    assertState("up arrow increases queue height to 200") { accessibleValue(resize) == "200" }
    capture("02-keyboard-resize")
    sendKey(125)
    assertState("down arrow restores queue height to 180") { accessibleValue(resize) == "180" }
    for _ in 0..<8 { sendKey(126); spin(0.05) }
    assertState("queue height stays below its 300-point bound") { accessibleValue(resize) == "300" }
    for _ in 0..<12 { sendKey(125); spin(0.05) }
    assertState("queue height stays above its 100-point bound") { accessibleValue(resize) == "100" }
    for _ in 0..<4 { sendKey(126); spin(0.05) }
    assertState("queue height returns to its default") { accessibleValue(resize) == "180" }
    sendKey(34, flags: [.maskCommand, .maskAlternate])
    if args.count > 5, Double(args[5])! < 1000 {
        assertState("inspector shortcut opens compact settings") { find(ax, "workspace.inspector.close") != nil }
        sendKey(53)
        assertState("Escape dismisses compact settings") { find(ax, "workspace.inspector.close") == nil }
    } else {
        assertState("inspector shortcut hides wide settings") { find(ax, "workspace.inspector") == nil }
        sendKey(34, flags: [.maskCommand, .maskAlternate])
        assertState("inspector shortcut restores wide settings") { find(ax, "workspace.inspector") != nil }
    }
    assertState("layout keyboard commands preserve browsing selection") { selectedName() == fixture.lastPathComponent }
}
if args.contains("--resize-checks") {
    guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first else { fatalError("Missing resize target") }
    func resize(_ width: CGFloat, _ height: CGFloat) {
        var size = CGSize(width: width, height: height)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!)
        spin(0.4)
    }
    for cycle in 1...3 {
        resize(760, 620)
        guard press("toolbar.inspector") else { fatalError("Missing compact inspector action") }
        assertState("resize cycle \(cycle): compact settings opens") { find(ax, "workspace.inspector.close") != nil }
        _ = press("workspace.inspector.close")
        assertState("resize cycle \(cycle): compact settings closes") { find(ax, "workspace.inspector.close") == nil }
        spin(0.3)
        resize(1180, 820)
        assertState("resize cycle \(cycle): inspector automatically restores") { find(ax, "workspace.inspector") != nil }
        assertState("resize cycle \(cycle): task mode controls remain accessible") { find(ax, "mode.group") != nil }
        capture("02-resize-restored-\(cycle)")
        _ = press("toolbar.inspector")
        assertState("resize cycle \(cycle): inspector can be hidden") { find(ax, "workspace.inspector") == nil }
        resize(760, 620); resize(1180, 820)
        assertState("resize cycle \(cycle): user-hidden preference survives resizing") { find(ax, "workspace.inspector") == nil }
        _ = press("toolbar.inspector")
        assertState("resize cycle \(cycle): explicit show works") { find(ax, "workspace.inspector") != nil }
        assertState("resize cycle \(cycle): browsing selection stays unchanged") { selectedName() == fixture.lastPathComponent }
    }
    resize(CGFloat(Double(args[5])!), CGFloat(Double(args[6])!))
}
let checks = args.contains("--checks")
if checks {
    let second = root.appendingPathComponent("Selected second image.png")
    let damaged = root.appendingPathComponent("Damaged preview.png")
    // Different dimensions let us verify decoded content, not just the filename
    // that updates synchronously when the browsing selection changes.
    guard let secondContext = CGContext(data: nil, width: 360, height: 540, bitsPerComponent: 8, bytesPerRow: 1440,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { fatalError("Cannot create second fixture") }
    secondContext.setFillColor(CGColor(red: 0.3, green: 0.2, blue: 0.6, alpha: 0.5))
    secondContext.fill(CGRect(x: 0, y: 0, width: 360, height: 540))
    secondContext.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 0.7))
    secondContext.fillEllipse(in: CGRect(x: 190, y: 340, width: 110, height: 110))
    secondContext.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.3, alpha: 0.6))
    secondContext.move(to: CGPoint(x: 0, y: 0)); secondContext.addLine(to: CGPoint(x: 180, y: 340))
    secondContext.addLine(to: CGPoint(x: 360, y: 0)); secondContext.closePath(); secondContext.fillPath()
    let secondBitmap = NSBitmapImageRep(cgImage: secondContext.makeImage()!)
    try secondBitmap.representation(using: .png, properties: [:])!.write(to: second)
    try Data("broken preview fixture".utf8).write(to: damaged)
    NSWorkspace.shared.open([second, damaged], withApplicationAt: appURL, configuration: openConfig) { _, _ in }
    spin(2)
    selectRow(damaged)
    assertState("failed preview preserves queue and exposes retry") {
        find(ax, "workspace.preview.retry") != nil && find(ax, "queue.list") != nil
    }
    capture("02-error")
    try Data(contentsOf: second).write(to: damaged, options: .atomic)
    guard press("workspace.preview.retry") else { fatalError("Preview retry is unavailable") }
    assertState("retry reloads repaired file without removing its queue entry") {
        selectedName() == damaged.lastPathComponent && find(ax, "workspace.preview.retry") == nil
            && find(ax, "workspace.queue.item.\(damaged.lastPathComponent)") != nil
            && find(ax, "workspace.preview.dimensions").map { accessibleValue($0) == "360 × 540" } == true
    }
    capture("02-retried")
    selectRow(second)
    assertState("selection changes canvas to second input") { selectedName() == second.lastPathComponent }
    if let list = find(ax, "queue.list") {
        AXUIElementSetAttributeValue(list, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        assertState("native queue receives keyboard focus") { attribute(list, kAXFocusedAttribute) as? Bool == true }
        spin(0.15)
        CGEvent(keyboardEventSource: nil, virtualKey: 126, keyDown: true)?.postToPid(app.processIdentifier)
        CGEvent(keyboardEventSource: nil, virtualKey: 126, keyDown: false)?.postToPid(app.processIdentifier)
        assertState("arrow key browses preceding file") { selectedName() == fixture.lastPathComponent }
    }
    selectRow(second)
    assertState("second input restored for comparison") { selectedName() == second.lastPathComponent }
    for _ in 0..<12 {
        selectRow(fixture)
        selectRow(second)
    }
    assertState("rapid browsing keeps the final requested input and decoded dimensions") {
        selectedName() == second.lastPathComponent
            && find(ax, "workspace.preview.dimensions").map { accessibleValue($0) == "360 × 540" } == true
    }
    spin(0.5)
    assertState("late preview results do not replace the final decoded input") {
        find(ax, "workspace.preview.dimensions").map { accessibleValue($0) == "360 × 540" } == true
    }
    _ = press("workspace.queue.toggle")
    assertState("queue can collapse") { find(ax, "queue.list") == nil }
    _ = press("workspace.queue.toggle")
    assertState("queue can expand without losing selection") { find(ax, "queue.list") != nil && selectedName() == second.lastPathComponent }
    spin(2)
}
if args.count > 5, Double(args[5])! < 1000 {
    _ = press("toolbar.inspector"); spin(0.5); capture("02-inspector")
}
if args.contains("--comparison-checks") {
    guard press("preview.compareModels") else { fatalError("Cannot begin cancellable preview") }
    assertState("preview has a persistent cancel action") { find(ax, "preview.cancelAction") != nil }
    _ = press("preview.cancelAction")
    assertState("preview cancellation finishes without presenting a result") {
        find(ax, "preview.cancelAction") == nil && find(ax, "preview.modelSheet.close") == nil
    }
    if args.count > 5, Double(args[5])! < 1000 { _ = press("toolbar.inspector"); spin(0.4) }
}
if !args.contains("--preview-only"), press("preview.compareModels") {
    if args.contains("--background-preview") {
        leaveVisibleInBackground()
    }
    let deadline = Date().addingTimeInterval(60)
    while find(ax, "preview.modelSheet.close") == nil && Date() < deadline { spin(0.1) }
    if args.contains("--background-preview") {
        assertState("model result is shown without activating the application") { !app.isActive }
    }
    capture("03-comparison")
    if args.contains("--comparison-checks") { verifyComparisonLayout("modelSheet", actionPrefix: "preview.chooseModel.") }
    if checks {
        guard let input = find(ax, "preview.modelSheet.input"),
              (attribute(input, kAXValueAttribute) as? String ?? "").hasPrefix("Selected second image.png") else { fatalError("Selected comparison input not shown") }
        print("Verified selected-input comparison")
    }
    if args.contains("--comparison-checks") {
        guard press("preview.chooseModel.realesrnet-x4plus") else { fatalError("Cannot choose visible model") }
        assertState("choosing a model dismisses comparison without starting processing") {
            find(ax, "preview.modelSheet.close") == nil && find(ax, "processing.cancel") == nil
        }
        if args.count > 5, Double(args[5])! < 1000 { _ = press("toolbar.inspector"); spin(0.4) }
        assertState("model decision updates processing settings") {
            guard let picker = find(ax, "settings.upscaleModel") else { return false }
            return attribute(picker, kAXValueAttribute) as? String == "照片保真（自然）"
        }
    } else {
        _ = press("preview.modelSheet.close")
    }
}
if checks, press("preview.compareEngines") {
    if args.contains("--background-preview") {
        leaveVisibleInBackground()
    }
    let deadline = Date().addingTimeInterval(180)
    while find(ax, "preview.engineSheet.close") == nil && Date() < deadline { spin(0.1) }
    if args.contains("--background-preview") {
        assertState("engine result is shown without activating the application") { !app.isActive }
    }
    guard let input = find(ax, "preview.engineSheet.input"),
          (attribute(input, kAXValueAttribute) as? String ?? "").hasPrefix("Selected second image.png") else {
        fatalError("Selected dual-engine comparison input not shown")
    }
    capture("03-engine-comparison")
    if args.contains("--comparison-checks") { verifyComparisonLayout("engineSheet", actionPrefix: "preview.chooseEngine.") }
    print("Verified selected-input dual-engine comparison")
    _ = press("preview.engineSheet.close")
}
if checks {
    removeRow("Selected second image.png")
    assertState("removing current item selects following neighbour") { selectedName() == "Damaged preview.png" }
    removeRow("Damaged preview.png")
    assertState("removing last item selects preceding neighbour") { selectedName() == fixture.lastPathComponent }
}
if find(ax, "workspace.inspector.close") != nil { _ = press("workspace.inspector.close"); spin(0.3) }
if !args.contains("--preview-only"), press("processing.start") {
    spin(0.1); capture("04-processing"); _ = press("processing.cancel"); spin(2)
}
