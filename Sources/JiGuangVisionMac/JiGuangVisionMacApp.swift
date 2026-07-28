import AppKit
import SwiftUI

@MainActor
final class JiGuangApplicationDelegate: NSObject, NSApplicationDelegate {
    private weak var model: AppModel?
    private var pendingURLs: [URL] = []

    func connect(to model: AppModel) {
        self.model = model
        guard !pendingURLs.isEmpty else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        model.openExternalURLs(urls)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let model {
            model.openExternalURLs(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model else { return .terminateNow }
        if model.canRetryRecoveryCleanup {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "恢复记录尚未清理"
            alert.informativeText = "任务已经结束，但恢复记录仍留在磁盘。建议返回应用点击“重试清理”；若现在退出，下次启动可能再次显示旧任务，已完成输出不会受影响。"
            alert.addButton(withTitle: "返回并重试清理")
            alert.addButton(withTitle: "仍然退出")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateCancel : .terminateNow
        }
        guard model.isProcessing else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "任务仍在处理"
        alert.informativeText = "继续运行可等待当前任务完成；现在退出会停止当前步骤，下次启动时可恢复剩余队列，已经完成并验收的输出仍会保留。"
        alert.addButton(withTitle: "继续处理")
        alert.addButton(withTitle: "退出并稍后恢复")
        if alert.runModal() == .alertSecondButtonReturn {
            return model.prepareForRecoveryTermination() ? .terminateNow : .terminateCancel
        }
        return .terminateCancel
    }
}

@main
struct JiGuangVisionMacApp: App {
    @NSApplicationDelegateAdaptor(JiGuangApplicationDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("JiGuang Vision Mac", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 940, minHeight: 680)
                .onAppear { appDelegate.connect(to: model) }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .newItem) {
                Button("选择文件…") { model.chooseFiles() }
                    .keyboardShortcut("o")
                    .disabled(model.isProcessing || model.isScanningFiles)
                Button("选择文件夹…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.isProcessing || model.isScanningFiles)
                Divider()
                Button("智能局部对比") { model.generatePreview() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                    .disabled(!model.canGeneratePreview)
                Button("忠实 / 生成式局部对比") { model.generateEnginePreview() }
                    .keyboardShortcut("p", modifiers: [.command, .control])
                    .disabled(!model.canGenerateEnginePreview)
                Divider()
                Button("应用设置后开始") { model.start() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!model.canStart)
                Button("仅重试失败项") { model.retryFailed() }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(model.isProcessing || model.isScanningFiles || model.failedItems.isEmpty)
                if model.isProcessing {
                    Button("取消任务") { model.cancel() }
                        .keyboardShortcut(.escape, modifiers: [])
                }
                Divider()
                Button("安装 VOSR 模型包…") { model.chooseAndInstallGenerativeModels() }
                    .disabled(model.isProcessing || model.isGeneratingPreview || model.isInstallingGenerativeModels || model.isScanningFiles)
            }
        }
    }
}
