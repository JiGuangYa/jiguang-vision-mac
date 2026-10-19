import SwiftUI

struct UpdateSettingsView: View {
    @ObservedObject var updateController: UpdateController
    @AppStorage("notifiesOnCompletion") private var notifiesOnCompletion = true
    @State private var token = ""

    var body: some View {
        Form {
            Section("完成提醒") {
                Toggle("处理在后台完成时发送通知", isOn: $notifiesOnCompletion)
                    .accessibilityIdentifier("settings.notifiesOnCompletion")
            }
            Section("自动更新") {
                Toggle(
                    "自动检查更新",
                    isOn: Binding(
                        get: { updateController.automaticallyChecksForUpdates },
                        set: { updateController.setAutomaticallyChecksForUpdates($0) }
                    )
                )
                Toggle(
                    "自动下载更新",
                    isOn: Binding(
                        get: { updateController.automaticallyDownloadsUpdates },
                        set: { updateController.setAutomaticallyDownloadsUpdates($0) }
                    )
                )
                .disabled(!updateController.allowsAutomaticDownloads)
                Button("现在检查更新…") { updateController.checkForUpdates() }
                    .disabled(!updateController.canCheckForUpdates)
            }

            Section("私有 GitHub 仓库") {
                Text(updateController.hasGitHubToken
                     ? "已配置只读访问令牌。令牌仅保存在 macOS 钥匙串，不会写入设置文件或日志。"
                     : "当前更新源位于私有 GitHub 仓库。请创建仅能读取该仓库 Contents 的 fine-grained token，并保存到钥匙串；仓库公开后无需令牌。")
                    .foregroundStyle(.secondary)

                SecureField(
                    updateController.hasGitHubToken ? "输入新令牌以替换" : "粘贴只读 GitHub token",
                    text: $token
                )
                .textFieldStyle(.roundedBorder)

                HStack {
                    Button(updateController.hasGitHubToken ? "替换令牌" : "保存令牌") {
                        if updateController.saveGitHubToken(token) {
                            token = ""
                        }
                    }
                    .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if updateController.hasGitHubToken {
                        Button("移除令牌", role: .destructive) {
                            updateController.removeGitHubToken()
                            token = ""
                        }
                    }
                }

                if let message = updateController.tokenStatusMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 460)
        .padding()
        .onAppear { updateController.refreshSettings() }
    }
}
