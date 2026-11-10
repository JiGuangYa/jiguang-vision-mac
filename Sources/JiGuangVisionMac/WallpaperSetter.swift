import AppKit
import JiGuangVisionCore
import SwiftUI

@MainActor
protocol DesktopWallpaperWorkspace {
    func desktopImageOptions(for screen: NSScreen) -> [NSWorkspace.DesktopImageOptionKey: Any]?
    func setDesktopImageURL(_ url: URL, for screen: NSScreen,
                            options: [NSWorkspace.DesktopImageOptionKey: Any]) throws
}

extension NSWorkspace: DesktopWallpaperWorkspace {}

/// Isolated UI test launches must never change a real desktop, even if a test
/// accidentally invokes the menu's primary action.
@MainActor
struct TestWallpaperWorkspace: DesktopWallpaperWorkspace {
    func desktopImageOptions(for screen: NSScreen) -> [NSWorkspace.DesktopImageOptionKey: Any]? { [:] }
    func setDesktopImageURL(_ url: URL, for screen: NSScreen,
                            options: [NSWorkspace.DesktopImageOptionKey: Any]) throws {}
}

@MainActor
struct WallpaperSetter {
    let workspace: any DesktopWallpaperWorkspace

    init(workspace: (any DesktopWallpaperWorkspace)? = nil) {
        self.workspace = workspace ?? (ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"] == nil
            ? NSWorkspace.shared as any DesktopWallpaperWorkspace : TestWallpaperWorkspace())
    }

    func setWallpaper(_ url: URL, on screens: [NSScreen]) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw WallpaperError.missingFile
        }
        guard !screens.isEmpty else { throw WallpaperError.missingScreen }
        for screen in screens {
            try workspace.setDesktopImageURL(url, for: screen, options: workspace.desktopImageOptions(for: screen) ?? [:])
        }
    }

    private enum WallpaperError: LocalizedError {
        case missingFile, missingScreen
        var errorDescription: String? {
            switch self {
            case .missingFile: "结果文件已不存在"
            case .missingScreen: "目标显示器已断开"
            }
        }
    }
}

struct ResultWallpaperMenu: View {
    let result: ImageResult
    let model: AppModel
    let fullscreen: ComparisonFullscreenController
    @StateObject private var displays = DisplayCatalog()

    var body: some View {
        Menu {
            Button("设为当前显示器壁纸") { set(on: currentScreen.map { [$0] } ?? []) }
            ForEach(displays.targets, id: \.self) { target in
                Button("\(target.name) · \(target.pixelSizeText)") {
                    set(on: displays.screen(for: target).map { [$0] } ?? [])
                }
            }
            if displays.targets.count > 1 {
                Divider()
                Button("设为所有显示器壁纸") { set(on: NSScreen.screens) }
            }
        } label: {
            Label("设为壁纸", systemImage: "desktopcomputer")
        } primaryAction: {
            let preferred: NSScreen?
            if case .display(let target, _) = result.sizing { preferred = displays.screen(for: target) }
            else { preferred = nil }
            set(on: (preferred ?? currentScreen).map { [$0] } ?? [])
        }
        .help("仅更改所选显示器当前桌面空间（Space）的壁纸，沿用现有缩放、裁切和填充色设置")
        .accessibilityIdentifier("result.setWallpaper")
    }

    private var currentScreen: NSScreen? {
        fullscreen.window?.screen ?? NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
    }

    private func set(on screens: [NSScreen]) {
        do {
            try model.wallpaperSetter.setWallpaper(result.output, on: screens)
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                userInfo: [.announcement: "已设为壁纸", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        } catch {
            model.alertMessage = "无法设为壁纸：\(error.localizedDescription)"
        }
    }
}
