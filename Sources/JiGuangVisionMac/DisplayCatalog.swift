import AppKit
import Combine
import JiGuangVisionCore

@MainActor
final class DisplayCatalog: ObservableObject {
    @Published private(set) var targets: [DisplayTarget] = []
    private var screenChanges: AnyCancellable?

    init() {
        refresh()
        screenChanges = NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
    }

    func refresh() {
        let newTargets: [DisplayTarget] = NSScreen.screens.compactMap { screen in
            guard let id = Self.displayID(of: screen), let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            var width = mode.pixelWidth, height = mode.pixelHeight
            if (screen.frame.width > screen.frame.height) != (width > height) { swap(&width, &height) }
            let target = DisplayTarget(width: width, height: height, name: screen.localizedName, displayUUID: Self.uuid(of: id))
            return target.isValid ? target : nil
        }
        if newTargets != targets { targets = newTargets }
    }

    func screen(for target: DisplayTarget) -> NSScreen? {
        guard let uuid = target.displayUUID else { return nil }
        return NSScreen.screens.first { Self.displayID(of: $0).flatMap(Self.uuid(of:)) == uuid }
    }

    func menuTargets(selected: DisplayTarget) -> [DisplayTarget] {
        var result = targets
        for preset in DisplayTarget.presets where !result.contains(where: { $0.width == preset.width && $0.height == preset.height }) {
            result.append(preset)
        }
        if !result.contains(selected) { result.insert(selected, at: 0) }
        return result
    }

    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private static func uuid(of id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }
}
