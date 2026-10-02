import AppKit
import ApplicationServices
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Native long-queue/return-to-window regression. Only generated fixtures and
// an isolated application state directory are used; user preferences are untouched.
enum Failure: Error { case check(String) }
final class LaunchState: @unchecked Sendable {
    private let lock = NSLock()
    private var application: NSRunningApplication?
    private var completed = false
    func finish(_ app: NSRunningApplication?) { lock.withLock { application = app; completed = true } }
    var snapshot: (app: NSRunningApplication?, done: Bool) { lock.withLock { (application, completed) } }
}
func spin(_ seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.005)) }
}
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var result: CFTypeRef?; AXUIElementCopyAttributeValue(element, name as CFString, &result); return result
}
func find(_ element: AXUIElement, _ id: String, skipQueue: Bool = false, depth: Int = 0) -> AXUIElement? {
    let identifier = attribute(element, kAXIdentifierAttribute) as? String
    if identifier == id { return element }
    guard depth < 40, !(skipQueue && identifier == "queue.list") else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
        if let result = find(child, id, skipQueue: skipQueue, depth: depth + 1) { return result }
    }
    return nil
}
func value(_ element: AXUIElement?) -> String {
    guard let element else { return "" }
    return attribute(element, kAXValueAttribute) as? String ?? attribute(element, kAXValueDescriptionAttribute) as? String ?? ""
}
func wait(_ message: String, timeout: Double = 30, until condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { spin(0.01) }
    guard condition() else { throw Failure.check(message) }
    print("Verified \(message)")
}

@MainActor
func run() throws {
    setbuf(stdout, nil)
    let arguments = CommandLine.arguments
    guard arguments.count >= 3 else { throw Failure.check("Usage: APP FRESH_ROOT [--profile] [--keyboard]") }
    guard AXIsProcessTrusted(), NSRunningApplication.runningApplications(withBundleIdentifier: "com.jiguang.visionmac").isEmpty else {
        throw Failure.check("Require Accessibility permission and no running application")
    }
    let appURL = URL(fileURLWithPath: arguments[1])
    let root = URL(fileURLWithPath: arguments[2], isDirectory: true)
    let manager = FileManager.default
    guard !manager.fileExists(atPath: root.path) else { throw Failure.check("ROOT must be fresh") }
    let inputs = root.appendingPathComponent("inputs")
    try manager.createDirectory(at: inputs, withIntermediateDirectories: true)
    let templates = [(4032, 3024, 1, UTType.jpeg), (3024, 4032, 6, UTType.jpeg), (2560, 1600, 1, UTType.png)]
    let fixtures = try templates.enumerated().map { index, entry -> URL in
        let (width, height, orientation, type) = entry
        let url = root.appendingPathComponent("template-\(index).\(type.preferredFilenameExtension!)")
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.15, green: CGFloat(index + 1) * 0.2, blue: 0.65, alpha: index == 2 ? 0.4 : 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.6, blue: 0.1, alpha: 1))
        context.fillEllipse(in: CGRect(x: width / 4, y: height / 4, width: width / 3, height: height / 3))
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Failure.check("Fixture generation failed") }
        return url
    }
    let files = try (0..<500).map { index -> URL in
        let source = fixtures[index % fixtures.count]
        let url = inputs.appendingPathComponent(String(format: "%04d — Queue input.%@", index, source.pathExtension))
        try manager.linkItem(at: source, to: url)
        return url
    }
    let launch = LaunchState(), configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = ["JGV_UI_SMOKE_TEST_ROOT": root.path, "JGV_UI_TEST_APPEARANCE": "dark"]
    NSWorkspace.shared.openApplication(at: appURL, configuration: configuration) { app, _ in launch.finish(app) }
    try wait("isolated app launch") { launch.snapshot.done }
    guard let app = launch.snapshot.app else { throw Failure.check("Launch failed") }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    defer {
        app.terminate()
        let deadline = Date().addingTimeInterval(8)
        while !app.isTerminated && Date() < deadline { spin(0.02) }
    }
    func identified(_ id: String) -> AXUIElement? { find(ax, id, skipQueue: !id.hasPrefix("workspace.queue.item.")) }
    func press(_ id: String) throws {
        guard let element = identified(id), attribute(element, kAXEnabledAttribute) as? Bool != false,
              AXUIElementPerformAction(element, kAXPressAction as CFString) == .success else { throw Failure.check("Unavailable: \(id)") }
    }
    func capture(_ name: String) throws {
        app.activate(options: []); spin(0.4)
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        guard let number = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0 })?[kCGWindowNumber as String] as? UInt32 else {
            throw Failure.check("Missing window")
        }
        let command = Process(); command.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        command.arguments = ["-x", "-o", "-l", String(number), root.appendingPathComponent(name + ".png").path]
        try command.run(); command.waitUntilExit()
        guard command.terminationStatus == 0 else { throw Failure.check("Screenshot failed") }
    }
    func residentBytes() throws -> Int {
        let command = Process(); command.executableURL = URL(fileURLWithPath: "/bin/ps")
        command.arguments = ["-p", String(app.processIdentifier), "-o", "rss="]
        let output = Pipe(); command.standardOutput = output
        try command.run(); command.waitUntilExit()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let kilobytes = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw Failure.check("No memory sample") }
        return kilobytes * 1024
    }
    try wait("main window ready") { identified("toolbar.inspector") != nil }
    try capture("01-empty")
    var samples: [[String: Any]] = [["phase": "empty", "rssBytes": try residentBytes()]]
    let imported = Date()
    NSWorkspace.shared.open([inputs], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    try wait("500-item folder is imported", timeout: 60) { value(identified("workspace.queue.count")) == "500 个文件" }
    let importSeconds = Date().timeIntervalSince(imported)
    try wait("first full preview is decoded") { identified("workspace.preview.dimensions") != nil }
    try capture("02-imported-500")
    samples.append(["phase": "imported", "rssBytes": try residentBytes()])

    if arguments.contains("--inspect-only"), let list = identified("queue.list") {
        func describe(_ element: AXUIElement, depth: Int = 0) {
            guard depth < 5 else { return }
            var attributes: CFArray?
            AXUIElementCopyAttributeNames(element, &attributes)
            print("AX probe", depth, attribute(element, kAXRoleAttribute) ?? "?" as CFString,
                  attribute(element, kAXIdentifierAttribute) ?? "?" as CFString,
                  "attributes", attributes ?? [] as CFArray)
            for child in (attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(5) { describe(child, depth: depth + 1) }
        }
        describe(list)
        return
    }

    let profiler = Process()
    defer {
        if profiler.isRunning {
            profiler.interrupt()
            let deadline = Date().addingTimeInterval(10)
            while profiler.isRunning && Date() < deadline { spin(0.1) }
            if profiler.isRunning { profiler.terminate() }
        }
    }
    if arguments.contains("--profile") {
        profiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        profiler.arguments = ["xctrace", "record", "--template", "Time Profiler", "--attach", String(app.processIdentifier),
                              "--time-limit", "45s", "--output", root.appendingPathComponent("workspace.trace").path, "--no-prompt"]
        try profiler.run()
        spin(5)
    }
    var latencies = [Double]()
    let keyboard = arguments.contains("--keyboard")
    if keyboard {
        app.activate(options: [])
        guard let list = identified("queue.list"),
              AXUIElementSetAttributeValue(list, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            throw Failure.check("Cannot focus native queue")
        }
    }
    var lastIndex = 0
    for round in 0..<3 {
        for step in 0..<50 {
            let index = keyboard ? round * 50 + step + 1 : (round * 151 + step * 7) % files.count
            // Offscreen SwiftUI group proxies need not have a live parent.
            // Select through the native outline's complete row collection.
            guard let list = identified("queue.list"), let rows = attribute(list, kAXRowsAttribute) as? [AXUIElement], rows.count == files.count else {
                throw Failure.check("Native outline does not expose all queue rows")
            }
            let started = Date()
            if keyboard {
                for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 125, keyDown: down)?.postToPid(app.processIdentifier) }
            } else {
                guard AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [rows[index]] as CFArray) == .success else { throw Failure.check("Selection failed") }
            }
            let deadline = Date().addingTimeInterval(5)
            while value(identified("workspace.preview.filename")) != files[index].lastPathComponent && Date() < deadline { spin(0.005) }
            guard value(identified("workspace.preview.filename")) == files[index].lastPathComponent else {
                let currentList = identified("queue.list")
                let selectedRows = currentList.flatMap { attribute($0, kAXSelectedRowsAttribute) as? [AXUIElement] } ?? []
                print("Selection mismatch: index=\(index), expected=\(files[index].lastPathComponent), canvas=\(value(identified("workspace.preview.filename"))), queue=\(value(identified("workspace.queue.count"))), native selected indices=\(selectedRows.map { attribute($0, kAXIndexAttribute) as? NSNumber })")
                try capture("failure-selection")
                throw Failure.check("Selection did not reach canvas")
            }
            latencies.append(Date().timeIntervalSince(started))
            if step.isMultiple(of: 5) { spin(0.15) }
            lastIndex = index
        }
        let dimensions = lastIndex % 3 == 2 ? "2560 × 1600" : "4032 × 3024"
        try wait("round \(round + 1) settles on its selected image") {
            value(identified("workspace.preview.filename")) == files[lastIndex].lastPathComponent && value(identified("workspace.preview.dimensions")) == dimensions
        }
        spin(1)
        let rss = try residentBytes()
        samples.append(["phase": "browse-\(round + 1)", "rssBytes": rss])
        print("Browse round \(round + 1): RSS \(rss), latest file \(files[lastIndex].lastPathComponent)")
    }
    if profiler.isRunning {
        let deadline = Date().addingTimeInterval(50)
        while profiler.isRunning && Date() < deadline { spin(0.1) }
        guard !profiler.isRunning else { throw Failure.check("Time Profiler did not finish within its recording limit") }
    }
    if arguments.contains("--profile") {
        guard profiler.terminationStatus == 0 else { throw Failure.check("Time Profiler exited with \(profiler.terminationStatus)") }
        print("Official Time Profiler exit: \(profiler.terminationStatus)")
    }
    try capture("03-browsed-500")
    let beforeClose = value(identified("workspace.preview.filename"))
    guard let window = (attribute(ax, kAXWindowsAttribute) as? [AXUIElement])?.first,
          let closeValue = attribute(window, kAXCloseButtonAttribute) else { throw Failure.check("Window close unavailable") }
    let close = closeValue as! AXUIElement
    guard AXUIElementPerformAction(close, kAXPressAction as CFString) == .success else { throw Failure.check("Window did not close") }
    spin(1)
    print("Closing the single main window terminates app: \(app.isTerminated)")
    var reopenState = "single-window-app-terminated"
    if !app.isTerminated {
        NSWorkspace.shared.openApplication(at: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
        try wait("existing application reopens its main window") { identified("workspace.preview.filename") != nil }
        guard value(identified("workspace.preview.filename")) == beforeClose, value(identified("workspace.queue.count")) == "500 个文件" else {
            throw Failure.check("Reopening a live application lost its queue or browsing selection")
        }
        try wait("reopened preview and compare actions recover") {
            identified("workspace.preview.dimensions") != nil && identified("preview.compareModels").flatMap { attribute($0, kAXEnabledAttribute) as? Bool } == true
        }
        try capture("04-reopened")
        try press("queue.clear")
        try wait("clear removes the whole queue without starting work") { identified("workspace.preview.filename") == nil && identified("processing.cancel") == nil }
        spin(1)
        samples.append(["phase": "cleared", "rssBytes": try residentBytes()])
        reopenState = "live-app-restored-queue-selection-preview-and-actions"
    }
    let sorted = latencies.sorted()
    let result: [String: Any] = ["inputCount": files.count, "selectionCount": latencies.count, "interaction": keyboard ? "native-arrow-navigation" : "AX-strided-selection", "importSeconds": importSeconds,
                               "selectionMedianSeconds": sorted[sorted.count / 2], "selectionP95Seconds": sorted[Int(Double(sorted.count - 1) * 0.95)],
                               "selectionMaximumSeconds": sorted.last!, "memory": samples, "windowReopen": reopenState,
                               "note": "RSS includes the whole application; the 96 MiB limit applies only to the decoded preview cache. AX selection timing is not a frame-time benchmark."]
    try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]).write(to: root.appendingPathComponent("workspace-longevity.json"))
    print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    print("Workspace longevity regression passed")
}
MainActor.assumeIsolated {
    do { try run() }
    catch { FileHandle.standardError.write(Data("Workspace longevity failed: \(error)\n".utf8)); exit(1) }
}
