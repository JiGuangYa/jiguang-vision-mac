import AppKit
import JiGuangVisionCore
import SwiftUI

/// A separate panel keeps the workspace's delegate, sheets and fullscreen controls intact.
@MainActor
final class UpdateWindow: NSObject, NSWindowDelegate {
    private let panel = NSPanel(
        contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false
    )
    private weak var controller: UpdateController?
    private weak var workspace: NSWindow?

    init(controller: UpdateController, model: AppModel) {
        self.controller = controller
        super.init()
        panel.title = "软件更新"
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.isExcludedFromWindowsMenu = true
        panel.delegate = self
        let view = NSHostingView(rootView: UpdatePanelView(controller: controller, model: model))
        panel.contentView = view
        panel.setContentSize(view.fittingSize)
        if let main = NSApp.windows.first(where: { $0.delegate is ComparisonFullscreenController }) ?? NSApp.mainWindow {
            workspace = main
            centerOnWorkspace()
            NotificationCenter.default.addObserver(
                self, selector: #selector(mainWindowWillClose(_:)), name: NSWindow.willCloseNotification, object: main
            )
        } else {
            panel.center()
        }
    }

    private func centerOnWorkspace() {
        guard let frame = workspace?.frame else { return }
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
    }

    func windowDidResize(_ notification: Notification) {
        // SwiftUI resizes the panel as phases change, pinning its top edge by default.
        centerOnWorkspace()
    }

    func windowWillMove(_ notification: Notification) {
        // Respect a manual drag for the rest of this presentation.
        workspace = nil
    }

    func present() {
        if NSApp.isActive {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFront(nil)
        }
    }

    @objc private func mainWindowWillClose(_ notification: Notification) {
        close()
    }

    func close() {
        panel.close()
    }

    func windowWillClose(_ notification: Notification) {
        controller?.windowWillClose(self)
    }
}

private struct UpdatePanelView: View {
    @ObservedObject var controller: UpdateController
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            switch controller.phase {
            case .idle:
                EmptyView()
            case .checking:
                header("正在检查更新…", subtitle: "当前版本 \(controller.currentVersion)")
                preparingBar("正在检查更新")
                closeButton("关闭")
            case .available(let manifest):
                header("发现新版本 JiGuang Vision", subtitle: versionChange(manifest))
                releaseNotes(UpdateReleaseNotes(manifest: manifest))
                HStack(spacing: 10) {
                    Button("跳过此版本", action: controller.skipAvailableVersion)
                        .visionInlineActionStyle()
                        .accessibilityIdentifier("update.skip")
                    Spacer()
                    laterButton
                    Button("立即更新", action: controller.startDownload)
                        .visionPrimaryButtonStyle()
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("update.start")
                }
            case .downloading(let manifest, let progress):
                header("正在下载更新…", subtitle: versionChange(manifest))
                downloadProgress(progress)
                downloadButtons(background: "后台下载")
            case .preparing(let manifest):
                header("正在准备更新…", subtitle: versionChange(manifest))
                VStack(alignment: .leading, spacing: 8) {
                    preparingBar("正在准备更新")
                    Text("正在校验签名并解压更新包，请稍候。")
                        .foregroundStyle(.secondary)
                }
                downloadButtons(background: "后台准备")
            case .ready(let update):
                header("更新已就绪", subtitle: versionChange(update.manifest), ready: true)
                readyDetails
                HStack(spacing: 10) {
                    Spacer()
                    laterButton
                    Button("重启并更新", action: controller.restartToUpdate)
                        .visionPrimaryButtonStyle()
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.canRestartForUpdate)
                        .accessibilityIdentifier("update.restartNow")
                }
            case .installing(let update):
                header("正在安装更新并重新启动…", subtitle: versionChange(update.manifest))
                preparingBar("正在安装更新")
            case .upToDate(let version):
                header("JiGuang Vision 已是最新版本", subtitle: "当前版本 \(version)")
                closeButton("好")
            case .cannotUpdateInPlace:
                header("无法在当前位置更新", subtitle: "请先将 JiGuang Vision 移到“应用程序”文件夹，再打开应用检查更新。")
                closeButton("好")
            case .failed(let manifest, let message):
                header(manifest == nil ? "无法检查更新" : "更新失败", subtitle: message)
                HStack(spacing: 10) {
                    Spacer()
                    Button("关闭", action: controller.deferUpdate)
                        .visionSecondaryButtonStyle()
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("update.close")
                    Button("重试", action: controller.retry)
                        .visionPrimaryButtonStyle()
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("update.retry")
                }
            }
        }
        .padding(22)
        .frame(width: 460, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.window")
    }

    private func versionChange(_ manifest: UpdateManifest) -> String {
        let versions = "\(controller.currentVersion) → \(manifest.version)"
        guard manifest.length > 0 else { return versions }
        return "\(versions)  ·  \(UpdateDownloadProgress.formattedBytes(manifest.length))"
    }

    private func header(_ title: String, subtitle: String, ready: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 60, height: 60)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    if ready {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                    }
                    Text(title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("update.title")
                }
                .font(.title2.weight(.semibold))
                Text(subtitle)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func releaseNotes(_ notes: UpdateReleaseNotes) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("此版本的新内容")
                .font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(notes.items.indices, id: \.self) { index in
                        switch notes.items[index] {
                        case .bullet(let text):
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("•").foregroundStyle(VisionDesign.accent).accessibilityHidden(true)
                                Text(text)
                            }
                        case .paragraph(let text):
                            Text(text)
                        }
                    }
                }
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
            .frame(height: min(180, max(88, CGFloat(notes.items.count) * 28 + 28)))
            .visionSurface(.inset, cornerRadius: VisionDesign.compactRadius)
            .accessibilityIdentifier("update.notes")
        }
    }

    private func downloadProgress(_ progress: UpdateDownloadProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .accessibilityLabel("下载进度")
                .accessibilityIdentifier("update.progress")
            HStack {
                Text(progress.byteCountText).accessibilityIdentifier("update.bytes")
                Spacer()
                if let percentage = progress.percentageText {
                    Text(percentage).fontWeight(.semibold)
                }
            }
            .monospacedDigit()
            if let message = progress.retryMessage {
                Label(message, systemImage: "wifi.exclamationmark")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityIdentifier("update.retryStatus")
            } else {
                // Expire the last speed even when URLSession has stopped
                // delivering callbacks (offline, sleep or a stalled server).
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Text(progress.transferText(at: .now) ?? "正在估算下载速度和剩余时间…")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("update.speed")
                }
            }
        }
    }

    private func preparingBar(_ title: String) -> some View {
        ProgressView()
            .progressViewStyle(.linear)
            .accessibilityLabel(title)
            .accessibilityIdentifier("update.progress")
    }

    private var readyDetails: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("更新包已通过校验。安装完成后，JiGuang Vision 将自动重新启动。")
                .lineSpacing(3)
            Label(
                controller.needsPassword ? "安装时需要输入管理员密码。" : "选择“稍后”将在退出应用时自动安装。",
                systemImage: controller.needsPassword ? "lock" : "clock"
            )
            .foregroundStyle(.secondary)
            if !model.canRestartForUpdate {
                Label(restartBlockedReason, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("update.busy")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var restartBlockedReason: String {
        if model.canRetryContinuationSave { return "请先在工作区重试保存续跑点，再重启。" }
        if model.canRetryRecoveryCleanup { return "请先在工作区重试清理恢复记录，再重启。" }
        if model.isGeneratingPreview { return "正在生成局部对比，请在完成后重启。" }
        if model.isInstallingGenerativeModels { return "正在安装模型，请在完成后重启。" }
        if model.isScanningFiles { return "正在扫描素材，请在完成后重启。" }
        if model.isCleaningRecoveryArtifacts { return "正在清理恢复记录，请在完成后重启。" }
        if model.completionActionRemainingSeconds > 0 { return "请等待完成操作倒计时结束，或先取消倒计时。" }
        return "当前任务尚未结束，请稍后再重启。"
    }

    private var laterButton: some View {
        Button("稍后", action: controller.deferUpdate)
            .visionSecondaryButtonStyle()
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("update.later")
    }

    private func downloadButtons(background: String) -> some View {
        HStack(spacing: 10) {
            Spacer()
            Button(background, action: controller.deferUpdate)
                .visionSecondaryButtonStyle()
                .keyboardShortcut("w", modifiers: .command)
                .accessibilityIdentifier("update.background")
            Button("取消", action: controller.cancelDownload)
                .visionSecondaryButtonStyle()
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("取消更新")
                .accessibilityIdentifier("update.cancel")
        }
    }

    private func closeButton(_ title: String) -> some View {
        HStack {
            Spacer()
            Button(title, action: controller.deferUpdate)
                .visionPrimaryButtonStyle()
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("update.close")
        }
    }
}
