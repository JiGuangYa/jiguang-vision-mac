import SwiftUI

struct GeneralSettingsView: View {
    @AppStorage("notifiesOnCompletion") private var notifiesOnCompletion = true

    var body: some View {
        Form {
            Section("完成提醒") {
                Toggle("处理在后台完成时发送通知", isOn: $notifiesOnCompletion)
                    .accessibilityIdentifier("settings.notifiesOnCompletion")
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 130)
        .padding()
    }
}
