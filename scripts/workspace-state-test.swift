import AppKit
import ApplicationServices
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Real native UI regression with generated inputs and isolated application state.
enum Failure: Error { case check(String) }
final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?
    private var completed = false
    func finish(_ app: NSRunningApplication?) { lock.lock(); defer { lock.unlock() }; application = app; completed = true }
    var snapshot: (app: NSRunningApplication?, done: Bool) {
        lock.lock(); defer { lock.unlock() }; return (application, completed)
    }
}
func spin(_ seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
}
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?; AXUIElementCopyAttributeValue(element, name as CFString, &result); return result
}
func descendants(_ element: AXUIElement, depth: Int = 0) -> [AXUIElement] {
    guard depth < 40 else { return [] }
    return [element] + (attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap { descendants($0, depth: depth + 1) }
}
func value(_ element: AXUIElement?) -> String {
    guard let element else { return "" }
    return attribute(element, kAXValueAttribute) as? String ?? attribute(element, kAXValueDescriptionAttribute) as? String ?? ""
}
func frame(_ element: AXUIElement?) -> CGRect? {
    guard let element, let origin = attribute(element, kAXPositionAttribute), let size = attribute(element, kAXSizeAttribute) else { return nil }
    var point = CGPoint.zero, dimensions = CGSize.zero
    guard AXValueGetValue(origin as! AXValue, .cgPoint, &point), AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
    return CGRect(origin: point, size: dimensions)
}
func wait(_ message: String, timeout: Double = 20, until condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { spin(0.05) }
    guard condition() else { throw Failure.check(message) }; print("Verified \(message)")
}

@MainActor
func run() throws {
    setbuf(stdout, nil)
    let args = CommandLine.arguments
    guard args.count >= 6, let width = Double(args[4]), let height = Double(args[5]) else {
        throw Failure.check("Usage: APP FRESH_ROOT light|dark WIDTH HEIGHT [--baseline]")
    }
    guard AXIsProcessTrusted(), NSRunningApplication.runningApplications(withBundleIdentifier: "com.jiguang.visionmac").isEmpty else {
        throw Failure.check("Require Accessibility permission and no running application")
    }
    let appURL = URL(fileURLWithPath: args[1]), root = URL(fileURLWithPath: args[2], isDirectory: true)
    let baseline = args.contains("--baseline")
    guard !FileManager.default.fileExists(atPath: root.path) else { throw Failure.check("ROOT must be fresh") }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let launch = LaunchState(), configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = ["JGV_UI_SMOKE_TEST_ROOT": root.path, "JGV_UI_TEST_APPEARANCE": args[3]]
    if args.contains("--queued-alerts") {
        configuration.environment["JGV_UI_SMOKE_QUEUED_ALERTS"] = "队列提示一|队列提示二|队列提示一"
    }
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, _ in launch.finish(app) }
    try wait("isolated app launch") { launch.snapshot.done }
    guard let app = launch.snapshot.app else { throw Failure.check("Launch failed") }
    app.activate(options: [])
    try wait("isolated app activation") { app.isActive }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    func find(_ id: String) -> AXUIElement? { descendants(ax).first { attribute($0, kAXIdentifierAttribute) as? String == id } }
    func press(_ id: String) throws {
        guard let element = find(id), attribute(element, kAXEnabledAttribute) as? Bool != false,
              AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { throw Failure.check("Unavailable: \(id)") }
    }
    func toggleDetails() throws {
        // SwiftUI also propagates this identifier to a non-interactive group;
        // select its native disclosure triangle, which owns AXPress.
        guard let triangle = descendants(ax).first(where: { element in
            attribute(element, kAXRoleAttribute) as? String == kAXDisclosureTriangleRole &&
                attribute(element, kAXIdentifierAttribute) as? String == "workspace.processingDetails"
        }), AXUIElementPerformAction(triangle, kAXPressAction as CFString) == .success else {
            throw Failure.check("Processing details disclosure unavailable")
        }
    }
    defer {
        if let cancel = find("protection.cancel") {
            _ = AXUIElementPerformAction(cancel, kAXPressAction as CFString); spin(0.3)
        }
        if let cancel = find("processing.cancel") { _ = AXUIElementPerformAction(cancel, kAXPressAction as CFString); spin(2) }
        app.terminate()
        let deadline = Date().addingTimeInterval(8)
        while !app.isTerminated && Date() < deadline { spin(0.05) }
    }
    func windowFrame() -> CGRect? { (attribute(ax, kAXWindowsAttribute) as? [AXUIElement] ?? []).compactMap { frame($0) }.first }
    func capture(_ name: String) throws {
        app.activate(options: [])
        try wait("active capture") { app.isActive }; spin(0.4)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        guard let number = windows.first(where: {
            ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0
        })?[kCGWindowNumber as String] as? UInt32 else { throw Failure.check("Missing capture window") }
        let task = Process(); task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l", String(number), root.appendingPathComponent(name + ".png").path]
        try task.run(); task.waitUntilExit()
        guard task.terminationStatus == 0 else { throw Failure.check("Capture failed") }
    }
    func selectedName() -> String { value(find("workspace.preview.filename")) }
    func select(_ file: URL) throws {
        guard var target = find("workspace.queue.item.\(file.lastPathComponent)") else { throw Failure.check("Missing row") }
        for _ in 0..<8 {
            if attribute(target, kAXRoleAttribute) as? String == kAXRowRole {
                guard AXUIElementSetAttributeValue(target, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success else { throw Failure.check("Cannot select row") }
                try wait("selected \(file.lastPathComponent)") { selectedName() == file.lastPathComponent }; return
            }
            guard let parent = attribute(target, kAXParentAttribute) else { break }; target = parent as! AXUIElement
        }
        throw Failure.check("No native row")
    }
    func checkSelection(_ file: URL, message: String) throws {
        spin(0.4)
        print("\(message): expected=\(file.lastPathComponent), observed=\(selectedName())")
        if !baseline { try wait(message) { selectedName() == file.lastPathComponent } }
    }
    func open(_ files: [URL], count: Int) throws {
        NSWorkspace.shared.open(files, withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        try wait("queue has \(count) inputs") { value(find("workspace.queue.count")) == "\(count) 个文件" }
    }
    try wait("main window") { find("toolbar.inspector") != nil }
    if args.contains("--queued-alerts") {
        // Messages raised together are shown in turn; a waiting duplicate is
        // not repeated, and dismissing one alert never skips the next.
        func showsText(_ text: String) -> Bool {
            descendants(ax).contains { attribute($0, kAXValueAttribute) as? String == text }
        }
        func okButton() -> AXUIElement? {
            descendants(ax).first { element in
                attribute(element, kAXRoleAttribute) as? String == kAXButtonRole &&
                    [kAXTitleAttribute, kAXDescriptionAttribute].contains { attribute(element, $0) as? String == "好" }
            }
        }
        try wait("first queued alert") { showsText("队列提示一") && okButton() != nil }
        guard let first = okButton(), AXUIElementPerformAction(first, kAXPressAction as CFString) == .success else {
            throw Failure.check("Cannot dismiss first alert")
        }
        try wait("second queued alert") { showsText("队列提示二") && !showsText("队列提示一") && okButton() != nil }
        guard let second = okButton(), AXUIElementPerformAction(second, kAXPressAction as CFString) == .success else {
            throw Failure.check("Cannot dismiss second alert")
        }
        try wait("alert queue drained") { okButton() == nil && !showsText("队列提示二") }
        spin(1)
        guard okButton() == nil, !showsText("队列提示一") else { throw Failure.check("Duplicate alert was shown again") }
        print("Queued alerts passed: two distinct messages shown in turn, duplicate dropped, queue drained")
        return
    }
    guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first else { throw Failure.check("No main window") }
    var size = CGSize(width: width, height: height)
    guard AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &size)!) == .success else { throw Failure.check("Resize failed") }
    try capture("01-empty")

    let images = (1...3).map { index in
        let suffix = args.contains("--long-name") && index == 3 ? String(repeating: " — 编辑后仍保留完整文件名", count: 4) : ""
        return root.appendingPathComponent("Image \(index) — selected input\(suffix).png")
    }
    for (index, file) in images.enumerated() {
        let context = CGContext(data: nil, width: 160 + index * 40, height: 120, bitsPerComponent: 8, bytesPerRow: (160 + index * 40) * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.12, green: 0.3, blue: CGFloat(index + 1) * 0.25, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 240, height: 120))
        context.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1)); context.fillEllipse(in: CGRect(x: 60, y: 40, width: 40, height: 40))
        let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.check("Fixture write failed") }
    }
    let videos = (1...2).map { root.appendingPathComponent("Video \($0).mp4") }
    let encoder = Process(); encoder.executableURL = appURL.appendingPathComponent("Contents/Resources/tools/ffmpeg")
    encoder.arguments = ["-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=160x120:rate=12", "-t", "0.5", "-c:v", "libx264", videos[0].path]
    try encoder.run(); encoder.waitUntilExit()
    guard encoder.terminationStatus == 0 else { throw Failure.check("Video fixture failed") }
    try FileManager.default.copyItem(at: videos[0], to: videos[1])
    try open(images, count: 3); try select(images[2]); try capture("02-selected-third-image")
    if args.contains("--photo-fidelity") {
        func textContains(_ text: String) -> Bool {
            descendants(ax).contains { element in
                [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { key in
                    (attribute(element, key) as? String ?? "").contains(text)
                }
            }
        }
        func settingsVisible() throws {
            if find("settings.naturalPhotoPreset") == nil { try press("toolbar.inspector") }
            try wait("fidelity settings") { find("settings.naturalPhotoPreset") != nil }
        }
        try settingsVisible()
        try press("settings.naturalPhotoPreset")
        guard let strength = find("settings.imageAIStrength"),
              abs((attribute(strength, kAXValueAttribute) as? Double ?? -1) - 0.25) < 0.001 else {
            throw Failure.check("Preset does not set AI strength to 25%")
        }
        guard let automatic = find("settings.protectImageText"),
              (attribute(automatic, kAXValueAttribute) as? NSNumber)?.boolValue == true else {
            throw Failure.check("Preset did not enable text protection")
        }
        try capture("03-fidelity-settings")
        try press("settings.editImageProtection")
        try wait("fixed editor input", timeout: 45) {
            value(find("protection.inputName")) == images[2].lastPathComponent &&
                find("protection.save").map { attribute($0, kAXEnabledAttribute) as? Bool != false } == true
        }
        if let start = find("processing.start"), attribute(start, kAXEnabledAttribute) as? Bool != false {
            throw Failure.check("Processing remains enabled during annotation")
        }
        try press("protection.add")
        try wait("keyboard rectangle") { textContains("1/32 个手动区域") && find("protection.adjust.左") != nil }
        guard let left = find("protection.adjust.左") else { throw Failure.check("Missing keyboard adjustment") }
        var actions: CFArray?
        AXUIElementCopyActionNames(left, &actions)
        if (actions as? [String] ?? []).contains(kAXIncrementAction) {
            guard AXUIElementPerformAction(left, kAXIncrementAction as CFString) == .success else { throw Failure.check("Keyboard increment failed") }
            try wait("increment rectangle position") { textContains("左 26%") }
        } else {
            let increment = descendants(left).first { element in
                (attribute(element, kAXDescriptionAttribute) as? String ?? "").contains("增加") ||
                (attribute(element, kAXDescriptionAttribute) as? String ?? "").contains("increment")
            }
            guard let increment, AXUIElementPerformAction(increment, kAXPressAction as CFString) == .success else {
                throw Failure.check("Stepper has no accessible increment")
            }
            try wait("increment rectangle position") { textContains("左 26%") }
        }
        if let canvas = find("protection.canvas"), let bounds = frame(canvas) {
            app.activate(options: []); spin(0.2)
            let begin = CGPoint(x: bounds.minX + bounds.width * 0.10, y: bounds.minY + bounds.height * 0.10)
            let end = CGPoint(x: bounds.minX + bounds.width * 0.40, y: bounds.minY + bounds.height * 0.30)
            for (type, location) in [(CGEventType.leftMouseDown, begin), (.leftMouseDragged, end), (.leftMouseUp, end)] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location, mouseButton: .left)?.post(tap: .cghidEventTap)
                spin(0.12)
            }
            try wait("drag creates second rectangle") { textContains("2/32 个手动区域") }
        } else { throw Failure.check("Canvas has no accessible geometry") }
        try capture("04-protection-editor")
        guard let saveButton = find("protection.save"), let saveBounds = frame(saveButton),
              let cancelButton = find("protection.cancel"), let cancelBounds = frame(cancelButton),
              let owner = windowFrame(), owner.contains(saveBounds), owner.contains(cancelBounds) else {
            throw Failure.check("Editor actions are clipped")
        }
        try press("protection.save")
        try wait("saved editor dismissal") { find("protection.save") == nil }
        try settingsVisible()
        try press("settings.editImageProtection")
        try wait("saved per-file rectangles reopen", timeout: 45) { textContains("2/32 个手动区域") }
        try press("protection.add")
        try wait("unsaved third rectangle") { textContains("3/32 个手动区域") }
        try press("protection.cancel")
        try wait("cancel dismissal") { find("protection.save") == nil }
        try settingsVisible()
        try press("settings.editImageProtection")
        try wait("cancel retains saved two regions", timeout: 45) { textContains("2/32 个手动区域") }
        try press("protection.cancel")
        try wait("editor dismissed") { find("protection.save") == nil }
        try select(images[0]); try settingsVisible()
        try press("settings.editImageProtection")
        try wait("different file does not inherit boxes", timeout: 45) { textContains("0/32 个手动区域") && find("protection.add") != nil }
        try press("protection.cancel")
        try wait("final dismissal") { find("protection.save") == nil }
        print("Photo fidelity UI passed: preset, automatic toggle, keyboard stepper, drag, file binding, save/cancel, unclipped actions")
        return
    }
    if args.contains("--recommendation-refresh") {
        // Earlier builds used a disclosure group; the native grouped inspector
        // shows the recommendation as a permanent section with this header.
        func recommendationSection() -> AXUIElement? {
            descendants(ax).first { element in
                [kAXDisclosureTriangleRole, kAXStaticTextRole, kAXHeadingRole]
                    .contains(attribute(element, kAXRoleAttribute) as? String ?? "") &&
                    [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { key in
                        (attribute(element, key) as? String ?? "").contains("当前素材建议")
                    }
            }
        }
        func elementText(_ element: AXUIElement?) -> String {
            guard let element else { return "" }
            return [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
                .compactMap { attribute(element, $0) as? String }.joined(separator: " ")
        }
        func chooseModel(_ title: String) throws {
            try press("settings.upscaleModel")
            try wait("model menu appears") {
                descendants(ax).contains { attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole && elementText($0).contains(title) }
            }
            guard let item = descendants(ax).first(where: {
                attribute($0, kAXRoleAttribute) as? String == kAXMenuItemRole && elementText($0).contains(title)
            }), AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
                throw Failure.check("Cannot choose model")
            }
            try wait("manual model becomes \(title)") { elementText(find("settings.upscaleModel")).contains(title) }
        }
        func expandRecommendation() throws {
            if find("recommendation.dismiss") == nil {
                guard let section = recommendationSection(),
                      attribute(section, kAXRoleAttribute) as? String != kAXDisclosureTriangleRole
                        || AXUIElementPerformAction(section, kAXPressAction as CFString) == .success else {
                    throw Failure.check("Cannot expand recommendation")
                }
            }
            try wait("recommendation can be dismissed") { find("recommendation.dismiss") != nil }
        }
        try wait("initial recommendation is available", timeout: 60) { recommendationSection() != nil }
        let original = try Data(contentsOf: images[2])
        try Data("externally replaced with a corrupt file".utf8).write(to: images[2])
        try press("workspace.preview.reload")
        try wait("changed invalid source fails preview") { find("workspace.preview.retry") != nil }
        spin(1)
        print("Recommendation after corrupt replacement: present=\(recommendationSection() != nil)")
        try capture("03-corrupt-source-recommendation")
        if !baseline {
            try wait("invalid source clears its obsolete recommendation") { recommendationSection() == nil }
            try original.write(to: images[2], options: .atomic)
            try press("workspace.preview.retry")
            try wait("repair retry recomputes recommendation", timeout: 60) {
                value(find("workspace.preview.dimensions")) == "240 × 120" && recommendationSection() != nil
            }
            try expandRecommendation()
            // Adopt an incompatible recommendation, then reload the identical
            // source. A display refresh must not erase the user's undo path.
            let recommendationText = descendants(ax).map { elementText($0) }.joined(separator: " ")
            let manualModel = recommendationText.contains("素材建议：漫画 / 插画") ? "照片保真（自然）" : "动漫视频（快速）"
            try chooseModel(manualModel)
            try wait("recommendation is available to adopt") { find("recommendation.apply") != nil }
            try press("recommendation.apply")
            try wait("adopted recommendation offers undo") { find("recommendation.undo") != nil }
            try press("workspace.preview.reload")
            spin(0.4)
            try wait("unchanged refresh preserves adopted recommendation undo") { find("recommendation.undo") != nil }
            try press("recommendation.undo")
            try wait("undo restores the exact manual model") { elementText(find("settings.upscaleModel")).contains(manualModel) }
            try press("recommendation.dismiss")
            try wait("user dismisses recommendation") { recommendationSection() == nil }
            try press("workspace.preview.reload"); spin(1)
            guard recommendationSection() == nil else { throw Failure.check("Unchanged refresh resurrected a dismissed recommendation") }
            try capture("04-unchanged-refresh-preserves-dismissal")
            try Data(contentsOf: images[0]).write(to: images[2])
            try press("workspace.preview.reload")
            try wait("a different source version receives a new recommendation", timeout: 60) {
                value(find("workspace.preview.dimensions")) == "160 × 120" && recommendationSection() != nil
            }
            guard elementText(find("settings.upscaleModel")).contains(manualModel) else {
                throw Failure.check("Recomputed recommendation overwrote the manual model")
            }
            print("Verified updated advice does not overwrite manual processing parameters")
            try capture("05-changed-source-new-recommendation")
        }
        print("Recommendation refresh workflow finished; baseline=\(baseline)")
        return
    }
    if args.contains("--source-refresh") {
        try wait("original preview decodes") { value(find("workspace.preview.dimensions")) == "240 × 120" }
        try select(images[0])
        try wait("other preview decodes") { value(find("workspace.preview.dimensions")) == "160 × 120" }
        // Rewrite the retained queue URL from another application, then revisit.
        try Data(contentsOf: images[1]).write(to: images[2])
        try select(images[2]); spin(1)
        let observed = value(find("workspace.preview.dimensions"))
        print("External source edit: expected=200 × 120, observed=\(observed)")
        try capture("03-edited-source-revisited")
        if !baseline {
            try wait("revisiting an externally edited source loads current dimensions") {
                value(find("workspace.preview.dimensions")) == "200 × 120"
            }
            try select(images[0])
            try FileManager.default.removeItem(at: images[2])
            try select(images[2])
            try wait("removed source reports failure instead of cached pixels") { find("workspace.preview.retry") != nil }
            try capture("04-missing-source")
            try Data(contentsOf: images[1]).write(to: images[2], options: .atomic)
            try press("workspace.preview.retry")
            try wait("restored source retry succeeds without removing queue entry") {
                value(find("workspace.preview.dimensions")) == "200 × 120" && value(find("workspace.queue.count")) == "3 个文件"
            }
            try capture("05-restored-source")
            try Data(contentsOf: images[0]).write(to: images[2])
            try press("workspace.preview.reload")
            try wait("explicit refresh updates the current input without changing selection") {
                value(find("workspace.preview.dimensions")) == "160 × 120" && selectedName() == images[2].lastPathComponent
                    && value(find("workspace.queue.count")) == "3 个文件"
            }
            try capture("06-explicit-refresh")
            guard let bounds = windowFrame(), let reload = frame(find("workspace.preview.reload")),
                  let filename = frame(find("workspace.preview.filename")), let dimensions = frame(find("workspace.preview.dimensions")),
                  reload.width >= 24, reload.height >= 24,
                  bounds.contains(reload), bounds.contains(filename), bounds.contains(dimensions),
                  !filename.intersects(dimensions), !filename.intersects(reload), !dimensions.intersects(reload) else {
                throw Failure.check("Preview header clips or overlaps its filename, dimensions or reload action")
            }
            print("Verified filename, dimensions and reload remain separately reachable")
        }
        print("Source refresh native workflow finished")
        return
    }
    try open(videos, count: 2); try select(videos[0])
    try press("mode.videoInterpolate")
    try checkSelection(videos[0], message: "video modes retain browsing input")
    try press("mode.imageUpscale")
    try capture("03-returned-to-images")
    try checkSelection(images[2], message: "image queue restores its own browsing input")
    try select(images[1])
    try press("mode.videoEnhance")
    try capture("04-returned-to-videos")
    try checkSelection(videos[0], message: "video queue restores its own browsing input")
    try press("mode.imageUpscale")
    try checkSelection(images[1], message: "second image choice survives another round trip")
    try press("queue.clear")
    try wait("empty queue clears browsing preview") { find("workspace.preview.filename") == nil }
    try press("mode.videoInterpolate")
    try checkSelection(videos[0], message: "clearing images does not reset the parked video cursor")
    try press("mode.imageUpscale")
    try wait("cleared image queue does not resurrect on return") { find("workspace.preview.filename") == nil && find("queue.list") == nil }

    let damaged = root.appendingPathComponent("Damaged image.png")
    try Data("intentionally damaged test image".utf8).write(to: damaged)
    try open([damaged], count: 1)
    try wait("damaged input shows retry") { find("workspace.preview.retry") != nil }
    for _ in 0..<6 {
        guard let resize = find("workspace.queue.resize"), AXUIElementPerformAction(resize, kAXIncrementAction as CFString) == .success else {
            throw Failure.check("Queue adjustment unavailable")
        }; spin(0.07)
    }
    try capture("05-maximum-queue-error")
    try press("processing.start")
    try wait("failed processing finishes", timeout: 90) { find("processing.retryFailures") != nil && find("processing.cancel") == nil }
    try capture("06-failed-processing-details")
    let ids = ["workspace.preview", "workspace.preview.filename", "workspace.preview.retry", "queue.list", "workspace.queue.resize", "processing.start"]
    let geometry: [String: Any] = ["window": windowFrame().map(NSStringFromRect) ?? "missing",
                                   "controls": ids.map { ["id": $0, "frame": frame(find($0)).map(NSStringFromRect) ?? "missing"] }]
    try JSONSerialization.data(withJSONObject: geometry, options: [.prettyPrinted, .sortedKeys])
        .write(to: root.appendingPathComponent("layout-geometry.json"))
    print("Failure layout: \(geometry)")
    if !baseline {
        guard let bounds = windowFrame(), abs(bounds.width - width) < 2, abs(bounds.height - height) < 2,
              let retry = frame(find("workspace.preview.retry")), let canvas = frame(find("workspace.preview")),
              let start = frame(find("processing.start")), let queue = frame(find("queue.list")),
              bounds.contains(canvas), canvas.contains(retry), bounds.contains(start), bounds.contains(queue),
              !queue.intersects(retry), !queue.intersects(start) else { throw Failure.check("Workspace failure layout clips or obscures controls") }
        try toggleDetails()
        try wait("closing details restores requested queue height") {
            find("processing.retryFailures") == nil && value(find("workspace.queue.resize")) == "300"
        }
        try capture("07-details-collapsed")
        try toggleDetails()
        try wait("details reopen without losing the input") {
            find("processing.retryFailures") != nil && selectedName() == damaged.lastPathComponent
        }
        // Repair the exact queued source and use the visible canvas retry.
        try Data(contentsOf: images[2]).write(to: damaged, options: .atomic)
        try press("workspace.preview.retry")
        try wait("canvas retry decodes repaired source without changing queue") {
            value(find("workspace.preview.dimensions")) == "240 × 120" && selectedName() == damaged.lastPathComponent
        }
        try capture("08-repaired-preview")
        try press("processing.start")
        try wait("repaired failed item processes successfully", timeout: 120) {
            find("processing.cancel") == nil && find("processing.successCount") != nil && find("queue.list") == nil
                && find("processing.failureCount") == nil
        }
        try capture("09-recovered-output")
        guard let finalBounds = windowFrame(), let finalStart = frame(find("processing.start")), finalBounds.contains(finalStart) else {
            throw Failure.check("Completed output obscures bottom actions")
        }
    }
    print("Workspace state regression completed; baseline=\(baseline)")
}
MainActor.assumeIsolated {
    do { try run() }
    catch { FileHandle.standardError.write(Data("Workspace state regression failed: \(error)\n".utf8)); exit(1) }
}
