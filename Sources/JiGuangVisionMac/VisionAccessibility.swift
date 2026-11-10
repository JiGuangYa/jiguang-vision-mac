import Foundation
import SwiftUI

/// Custom views follow the live system environment. UI tests may additionally
/// enable a preference in their isolated instance, without changing macOS
/// preferences or using SwiftUI's underscored environment setters. This does
/// not simulate the system's rendering of native controls or window chrome.
@propertyWrapper
struct VisionAccessibility: DynamicProperty {
    @Environment(\.accessibilityReduceTransparency) private var systemReduceTransparency
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.colorSchemeContrast) private var systemContrast
#if compiler(>=6.2)
    @Environment(\.accessibilityShowBorders) private var systemShowBorders
#else
    @Environment(\.accessibilityShowButtonShapes) private var systemShowBorders
#endif

    struct Preferences {
        let reduceTransparency: Bool
        let reduceMotion: Bool
        let increasedContrast: Bool
        let showBorders: Bool
        let systemValues: [String: Bool]

        var emphasizesBoundaries: Bool { increasedContrast || showBorders }

        /// Floating controls render as Liquid Glass on macOS 26 and later
        /// unless the person asked for opaque or high-contrast surfaces.
        var floatsControlsOnGlass: Bool {
            VisionDesign.supportsLiquidGlass && !reduceTransparency && !increasedContrast
        }

        func recordIsolatedTestConfiguration() {
            guard let root = testConfiguration.root else { return }
            let report: [String: Any] = [
                "scope": "Custom-view overrides only; not a system accessibility certification",
                "requested": testConfiguration.flags.sorted(),
                "system": systemValues,
                "effective": [
                    "reduceTransparency": reduceTransparency,
                    "reduceMotion": reduceMotion,
                    "increasedContrast": increasedContrast,
                    "showBorders": showBorders
                ]
            ]
            do {
                let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
                try data.write(to: root.appendingPathComponent("accessibility-profile.json"), options: .atomic)
            } catch {
                // Test runners require this file and fail if it cannot be saved.
                // Production launches never write an accessibility report.
                NSLog("Could not record isolated accessibility test configuration: %@", error.localizedDescription)
            }
        }
    }

    var wrappedValue: Preferences {
        let flags = Self.testConfiguration.flags
        return Preferences(
            reduceTransparency: systemReduceTransparency || flags.contains("reduce-transparency"),
            reduceMotion: systemReduceMotion || flags.contains("reduce-motion"),
            increasedContrast: systemContrast == .increased || flags.contains("increased-contrast"),
            showBorders: systemShowBorders || flags.contains("show-borders"),
            systemValues: Self.testConfiguration.root != nil ? [
                "reduceTransparency": systemReduceTransparency,
                "reduceMotion": systemReduceMotion,
                "increasedContrast": systemContrast == .increased,
                "showBorders": systemShowBorders
            ] : [:]
        )
    }

    private struct TestConfiguration: Sendable {
        let root: URL?
        let flags: Set<String>
    }

    private static let testConfiguration: TestConfiguration = {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["JGV_UI_SMOKE_TEST_ROOT"], !path.isEmpty else {
            return TestConfiguration(root: nil, flags: [])
        }
        let flags = Set((environment["JGV_UI_TEST_ACCESSIBILITY"] ?? "").split(separator: ",").map(String.init))
        return TestConfiguration(root: URL(fileURLWithPath: path, isDirectory: true), flags: flags)
    }()
}
