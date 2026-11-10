import AppKit
import JiGuangVisionCore
import SwiftUI

struct UpdateBanner: View {
    let update: StagedUpdate
    let currentVersion: String
    let needsPassword: Bool
    let canRestart: Bool
    let restart: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle.fill")
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("JiGuang Vision \(update.manifest.version) 已下载")
                    .font(.callout.weight(.semibold))
                Text("\(needsPassword ? "安装时需要管理员密码" : "退出时自动安装") · 当前版本 \(currentVersion)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .help(update.manifest.notes ?? "")
            Spacer(minLength: 0)
            Button(action: restart) {
                Label("重新启动以更新", systemImage: "arrow.clockwise")
            }
            .visionPrimaryButtonStyle()
            .disabled(!canRestart)
            .accessibilityIdentifier("update.restart")
            Button(action: dismiss) { Image(systemName: "xmark") }
                .visionIconButtonStyle()
                .help("隐藏此提示")
                .accessibilityLabel("忽略")
                .accessibilityIdentifier("update.dismiss")
        }
        .foregroundStyle(.primary)
        .visionFloatingGlass(.bar) { content in
            content.padding(12).visionSurface(cornerRadius: VisionDesign.compactRadius)
        }
        .padding(8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("更新已就绪")
        .accessibilityIdentifier("update.banner")
    }
}

@MainActor
enum UpdateAlerts {
    static func confirmRestart(for update: StagedUpdate, needsPassword: Bool) -> Bool {
        let alert = NSAlert()
        alert.messageText = "JiGuang Vision \(update.manifest.version) 已下载"
        var message = needsPassword
            ? "现在重新启动以完成更新吗？安装时需要输入管理员密码。"
            : "现在重新启动以完成更新吗？否则会在退出 JiGuang Vision 时自动安装。"
        if let notes = update.manifest.notes, !notes.isEmpty { message += "\n\n" + notes }
        alert.informativeText = message
        alert.addButton(withTitle: "重新启动以更新")
        alert.addButton(withTitle: "稍后").keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func showUpToDate(version: String) {
        show(title: "JiGuang Vision 已是最新版本", message: "\(version) 是目前的最新版本。")
    }

    static func showMoveToApplications() {
        show(title: "更新失败", message: "请先把 JiGuang Vision 移到「应用程序」文件夹，再检查更新。")
    }

    static func showBusy() {
        show(title: "稍后重新启动以更新", message: "当前任务结束后可以重新启动以更新；退出时也会自动安装。")
    }

    static func showFailure(_ error: Error) {
        show(title: "更新失败", message: error.localizedDescription, style: .warning)
    }

    private static func show(title: String, message: String, style: NSAlert.Style = .informational) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
