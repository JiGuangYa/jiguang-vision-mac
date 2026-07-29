import AppKit
import JiGuangVisionCore
import SwiftUI

enum JiGuangInstanceLease {
    static let shared = ProcessLifetimeLease(fileURL: leaseURL())

    private static func leaseURL() -> URL {
        if let smokeRoot = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"],
           !smokeRoot.isEmpty {
            return URL(fileURLWithPath: smokeRoot, isDirectory: true)
                .appendingPathComponent(
                    "Library/Application Support/JiGuang Vision Mac/instance.lock"
                )
        }
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport
            .appendingPathComponent("JiGuang Vision Mac", isDirectory: true)
            .appendingPathComponent("instance.lock")
    }
}

@MainActor
final class JiGuangApplicationDelegate: NSObject, NSApplicationDelegate {
    private weak var model: AppModel?
    private var pendingURLs: [URL] = []
    private var terminationIsWaitingForProcessing = false
    private let instanceLease = JiGuangInstanceLease.shared

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let instanceLeaseError = instanceLease.acquisitionError else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "JiGuang Vision Mac 已在运行"
        alert.informativeText = instanceLeaseError
        alert.addButton(withTitle: "退出此实例")
        alert.runModal()
        NSApplication.shared.terminate(nil)
    }

    func connect(to model: AppModel) {
        guard instanceLease.isHeld else { return }
        self.model = model
        guard !pendingURLs.isEmpty else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        model.openExternalURLs(urls)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard instanceLease.isHeld else { return }
        if let model {
            model.openExternalURLs(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationIsWaitingForProcessing { return .terminateLater }
        guard instanceLease.isHeld else { return .terminateNow }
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
        if model.canRetryContinuationSave {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "最新续跑点尚未保存"
            alert.informativeText = "任务已经停止，但磁盘上的恢复记录尚未包含全部完成结果。建议返回应用点击“重试保存续跑点”；强制退出可能导致下次恢复时重复处理已完成素材。"
            alert.addButton(withTitle: "返回并重试保存")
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
            terminationIsWaitingForProcessing = true
            Task { [weak self, weak sender] in
                guard let self else {
                    sender?.reply(toApplicationShouldTerminate: false)
                    return
                }
                let canTerminate = await model.prepareForRecoveryTermination()
                self.terminationIsWaitingForProcessing = false
                sender?.reply(toApplicationShouldTerminate: canTerminate)
            }
            return .terminateLater
        }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        instanceLease.release()
    }
}

@main
struct JiGuangVisionMacApp: App {
    @NSApplicationDelegateAdaptor(JiGuangApplicationDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @StateObject private var updateController = UpdateController()

    var body: some Scene {
        Window("JiGuang Vision Mac", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 940, minHeight: 680)
                .onAppear { appDelegate.connect(to: model) }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { updateController.checkForUpdates() }
                    .disabled(!updateController.canCheckForUpdates)
            }
            CommandGroup(after: .newItem) {
                Button("选择文件…") { model.chooseFiles() }
                    .keyboardShortcut("o")
                    .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                Button("选择文件夹…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                Divider()
                Button("智能局部对比") { model.generatePreview() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                    .disabled(!model.canGeneratePreview)
                Button("忠实 / 生成式局部对比") { model.generateEnginePreview() }
                    .keyboardShortcut("p", modifiers: [.command, .control])
                    .disabled(!model.canGenerateEnginePreview)
                Divider()
                Button(model.startActionTitle) { model.start() }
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
                Button("打开 Release 下载页") { model.openReleaseDownloads() }
                Divider()
                Button("安装 VOSR 模型包…") { model.chooseAndInstallGenerativeModels() }
                    .disabled(model.isProcessing || model.isGeneratingPreview || model.isInstallingGenerativeModels || model.isScanningFiles)
            }
        }

        Settings {
            UpdateSettingsView(updateController: updateController)
        }
    }
}
