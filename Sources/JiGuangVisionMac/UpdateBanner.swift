import JiGuangVisionCore
import SwiftUI

struct UpdateBanner: View {
    @ObservedObject var controller: UpdateController
    let canRestart: Bool

    var body: some View {
        switch controller.phase {
        case .available(let manifest) where !controller.isBannerDismissed:
            banner(icon: "arrow.down.circle.fill", title: "发现新版本 JiGuang Vision \(manifest.version)") {
                Button("查看更新", action: controller.checkForUpdates)
                    .visionSecondaryButtonStyle()
                    .accessibilityIdentifier("update.view")
                dismissButton
            }
        case .downloading(_, let progress):
            progressBanner(title: progress.retryMessage ?? "正在下载更新", progress: progress)
        case .preparing:
            progressBanner(title: "正在校验并准备更新…", progress: nil)
        case .ready(let update) where !controller.isBannerDismissed:
            banner(icon: "checkmark.circle.fill", title: "JiGuang Vision \(update.manifest.version) 已就绪") {
                Text(canRestart ? (controller.needsPassword ? "安装需要管理员密码" : "退出时自动安装") : "任务结束后可重启")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("重启并更新", action: controller.restartToUpdate)
                    .visionPrimaryButtonStyle()
                    .disabled(!canRestart)
                    .accessibilityIdentifier("update.restart")
                dismissButton
            }
        default:
            EmptyView()
        }
    }

    private func progressBanner(title: String, progress: UpdateDownloadProgress?) -> some View {
        banner(icon: "arrow.down.circle", title: title) {
            ProgressView(value: progress?.fraction)
                .progressViewStyle(.linear)
                .frame(maxWidth: 110)
                .accessibilityLabel("更新进度")
            if let percentage = progress?.percentageText {
                Text(percentage).monospacedDigit()
            }
            Button("查看进度", action: controller.checkForUpdates)
                .visionSecondaryButtonStyle()
                .accessibilityIdentifier("update.viewProgress")
        }
    }

    private func banner(icon: String, title: String, @ViewBuilder actions: () -> some View) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(VisionDesign.accent)
                .accessibilityHidden(true)
            Text(title)
                .font(.callout.weight(.semibold))
                .monospacedDigit()
            Spacer(minLength: 0)
            actions()
        }
        .visionFloatingGlass(.bar) { content in
            content.padding(10).visionSurface(cornerRadius: VisionDesign.compactRadius)
        }
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("update.banner")
    }

    private var dismissButton: some View {
        Button { controller.isBannerDismissed = true } label: {
            Image(systemName: "xmark")
        }
        .visionIconButtonStyle()
        .help("隐藏此提示")
        .accessibilityLabel("隐藏此提示")
        .accessibilityIdentifier("update.dismiss")
    }
}
