import SwiftUI

struct GeneralSettingsView: View {
    @ObservedObject var model: AppModel
    @State private var showsWatchFolder = false
    @AppStorage(CompletionNotificationPreference.key) private var notifiesOnCompletion = CompletionNotificationPreference.defaultValue

    var body: some View {
        Form {
            Section("自动化") {
                WatchFolderEntry(service: model.watchFolder) { showsWatchFolder = true }
            }
            Section("后台处理") {
                Toggle("处理时在菜单栏显示进度", isOn: $model.showsMenuBarProgress)
                    .accessibilityIdentifier("settings.menuBarProgress")
                    .accessibilityHint("显示总进度和预计剩余时间，可以暂停、继续或打开主窗口")
                Toggle("低打扰与节能模式", isOn: $model.energySaving)
                    .accessibilityIdentifier("settings.energySaving")
                    .accessibilityHint("下批任务降低优先级并限制并行处理")
                Text("从下一批队列开始降低处理优先级，逐张处理图片，并限制并行任务。可能延长耗时。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Section("完成提醒") {
                Toggle("处理在后台完成时发送通知", isOn: $notifiesOnCompletion)
                    .accessibilityIdentifier("settings.notifiesOnCompletion")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 398)
        .sheet(isPresented: $showsWatchFolder) {
            WatchFolderSettingsView(model: model, service: model.watchFolder)
        }
        .padding()
    }
}
