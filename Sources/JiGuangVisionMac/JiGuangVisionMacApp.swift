import AppKit
import JiGuangVisionCore
import SwiftUI

enum JiGuangInstanceLease {
    // The delegate and AppModel can initialize in either order. Migrate once,
    // before the first model lookup, only in the process owning the lease.
    static let shared: ProcessLifetimeLease = {
        let lease = ProcessLifetimeLease(fileURL: leaseURL())
        let environment = ProcessInfo.processInfo.environment
        if lease.isHeld, (environment["JGV_UI_SMOKE_TEST_ROOT"] ?? "").isEmpty,
           environment["JGV_ISOLATED_TOOL_DISCOVERY"] != "1" {
            ToolLocator.migrateLegacyGenerativeModelsIfNeeded()
        }
        return lease
    }()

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
final class JiGuangApplicationDelegate: NSResponder, NSApplicationDelegate, NSUserInterfaceValidations {
    private weak var model: AppModel?
    private weak var updateController: UpdateController?
    private var pendingURLs: [URL] = []
    private var terminationIsWaitingForWork = false
    private var serviceProvider: JiGuangServiceProvider?
    private let instanceLease = JiGuangInstanceLease.shared

    func applicationWillFinishLaunching(_ notification: Notification) {
        let environment = ProcessInfo.processInfo.environment
        guard environment["JGV_UI_SMOKE_TEST_ROOT"] != nil else { return }
        switch environment["JGV_UI_TEST_APPEARANCE"]?.lowercased() {
        case "dark":
            NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        case "light":
            NSApplication.shared.appearance = NSAppearance(named: .aqua)
        case "high-contrast-light":
            NSApplication.shared.appearance = NSAppearance(named: .accessibilityHighContrastAqua)
        case "high-contrast-dark":
            NSApplication.shared.appearance = NSAppearance(named: .accessibilityHighContrastDarkAqua)
        default:
            break
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Cold-launch odoc events have already been handled by SwiftUI, which creates the main window.
        // Route subsequent odoc events around SwiftUI's external event handling: on macOS 27.3,
        // activating this single-instance Window for an external event closes it, and the app
        // exits when its last window closes. Do not use handlesExternalEvents(matching: []):
        // with a 27.x SDK, it prevents window creation when cold-launching with files.
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleOpenDocumentsEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEOpenDocuments)
        )
        // Unlike an opened document, a service call does not bring the app forward.
        let provider = JiGuangServiceProvider { [weak self] urls in
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.application(NSApp, open: urls)
        }
        serviceProvider = provider
        NSApp.servicesProvider = provider

        guard let instanceLeaseError = instanceLease.acquisitionError else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "JiGuang Vision 已在运行"
        alert.informativeText = instanceLeaseError
        alert.addButton(withTitle: "退出此实例")
        alert.runModal()
        NSApplication.shared.terminate(nil)
    }

    func connect(to model: AppModel, updateController: UpdateController) {
        guard instanceLease.isHeld else { return }
        self.model = model
        model.queueStatusItem.connect(to: model)
        self.updateController = updateController
        model.completionActionEnvironmentIsIdle = { [weak updateController] in
            updateController?.readyUpdate == nil && updateController?.isActivelyUpdating == false
        }
        updateController.start(model: model)
        guard !pendingURLs.isEmpty else { return }
        let urls = pendingURLs
        pendingURLs.removeAll()
        model.openExternalURLs(urls)
    }

    // Paste and copy reach this delegate only when nothing in the window, such
    // as a text field, handles them first.
    @objc func paste(_ sender: Any?) {
        _ = model?.pasteFromPasteboard()
    }

    @objc func copy(_ sender: Any?) {
        model?.copyCurrentSelection()
    }

    /// SwiftUI's own delegate stands between AppKit and this one. It forwards
    /// this method but not `validateMenuItem`, which would never be called.
    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(paste(_:)): model?.isTaskConfigurationFrozen == false
        case #selector(copy(_:)): model?.copyableSelectionURL != nil
        default: true
        }
    }

    @objc private func handleOpenDocumentsEvent(
        _ event: NSAppleEventDescriptor,
        withReplyEvent reply: NSAppleEventDescriptor
    ) {
        guard let directObject = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)) else { return }
        let urls: [URL]
        if directObject.numberOfItems > 0 {
            urls = (1...directObject.numberOfItems).compactMap { directObject.atIndex($0)?.fileURLValue }
        } else {
            urls = directObject.fileURLValue.map { [$0] } ?? []
        }
        guard !urls.isEmpty else { return }
        application(NSApplication.shared, open: urls)
    }

    // Shared entry point for cold-launch opens via SwiftUI and runtime opens via the odoc handler.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard instanceLease.isHeld else { return }
        if let model {
            model.openExternalURLs(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationIsWaitingForWork { return .terminateLater }
        guard instanceLease.isHeld else { return .terminateNow }
        guard let model else { return .terminateNow }
        if model.canRestartForUpdate {
            model.closePreview()
            return .terminateNow
        }
        if model.canRetryRecoveryCleanup {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "恢复记录尚未清理"
            alert.informativeText = "任务已经结束，但恢复记录仍留在磁盘。建议返回应用点击“重试清理”；若现在退出，下次启动可能再次显示旧任务，已完成输出不会受影响。"
            alert.addButton(withTitle: "返回并重试清理")
            alert.addButton(withTitle: "仍然退出")
            return alert.runModal() == .alertFirstButtonReturn
                ? .terminateCancel : finishTermination(sender, model: model, preservingProcessing: false)
        }
        if model.canRetryContinuationSave {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "最新续跑点尚未保存"
            alert.informativeText = "任务已经停止，但磁盘上的恢复记录尚未包含全部完成结果。建议返回应用点击“重试保存续跑点”；强制退出可能导致下次恢复时重复处理已完成素材。"
            alert.addButton(withTitle: "返回并重试保存")
            alert.addButton(withTitle: "仍然退出")
            return alert.runModal() == .alertFirstButtonReturn
                ? .terminateCancel : finishTermination(sender, model: model, preservingProcessing: false)
        }
        if model.isGeneratingPreview {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "局部对比仍在生成"
            alert.informativeText = "继续预览可等待对比结果；退出会取消本次预览，等待后台推理停止并清理临时文件。原始素材不会被修改。"
            alert.addButton(withTitle: "继续预览")
            alert.addButton(withTitle: "退出并取消预览")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            return finishTermination(sender, model: model, preservingProcessing: false)
        }
        if model.isInstallingGenerativeModels {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = model.isCancellingGenerativeModelInstall ? "模型安装正在安全结束" : "模型安装仍在进行"
            alert.informativeText = "退出会请求取消尚未提交的安装，并等待解压进程和临时文件清理完成。若已开始替换模型，会先完成校验与安全收尾，再退出应用。"
            alert.addButton(withTitle: model.isCancellingGenerativeModelInstall ? "返回并等待" : "继续安装")
            alert.addButton(withTitle: "安全停止并退出")
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            return finishTermination(sender, model: model, preservingProcessing: false)
        }
        guard model.isProcessing else {
            // Completed comparison sheets also own temporary result files.
            model.closePreview()
            return .terminateNow
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if model.isRunningSample {
            alert.messageText = "试做仍在进行"
            alert.informativeText = "现在退出会停止试做，不保留未完成的成品。"
            alert.addButton(withTitle: "继续试做")
            alert.addButton(withTitle: "退出")
        } else {
            alert.messageText = "任务仍在处理"
            alert.informativeText = "继续运行可等待当前任务完成；现在退出会停止当前步骤，下次启动时可恢复剩余队列，已经完成并验收的输出仍会保留。"
            alert.addButton(withTitle: "继续处理")
            alert.addButton(withTitle: "退出并稍后恢复")
        }
        if alert.runModal() == .alertSecondButtonReturn {
            return finishTermination(sender, model: model, preservingProcessing: true)
        }
        return .terminateCancel
    }

    private func finishTermination(
        _ sender: NSApplication,
        model: AppModel,
        preservingProcessing: Bool
    ) -> NSApplication.TerminateReply {
        terminationIsWaitingForWork = true
        model.isWaitingForTermination = true
        Task { [weak self, weak sender] in
            guard let self else {
                sender?.reply(toApplicationShouldTerminate: false)
                return
            }
            var canTerminate = preservingProcessing ? await model.prepareForRecoveryTermination() : true
            if canTerminate { canTerminate = await model.prepareForModelInstallTermination() }
            if canTerminate { await model.prepareForPreviewTermination() }
            self.terminationIsWaitingForWork = false
            model.isWaitingForTermination = false
            sender?.reply(toApplicationShouldTerminate: canTerminate)
        }
        return .terminateLater
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model?.completionNotifier.applicationBecameActive()
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.flushPendingSettingsSave()
        updateController?.installReadyUpdateOnQuit()
        instanceLease.release()
    }
}

@main
enum JiGuangVisionMain {
    @MainActor
    static func main() {
        // dyld has loaded the executable. Exercise Core without constructing
        // the SwiftUI app, its delegate, or the process lease.
        if CommandLine.arguments.dropFirst().contains("--jgv-release-launch-probe") {
            _ = MediaProcessor()
            print("JGV_RELEASE_LAUNCH_PROBE_OK")
            return
        }
        JiGuangVisionMacApp.main()
    }
}

struct JiGuangVisionMacApp: App {
    @NSApplicationDelegateAdaptor(JiGuangApplicationDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @StateObject private var updateController = UpdateController()

    var body: some Scene {
        Window("JiGuang Vision", id: "main") {
            ContentView(model: model, updateController: updateController)
                // The unified toolbar adds 52 pt; keep the complete window at 760 × 620.
                .frame(minWidth: 760, minHeight: 568)
                .onAppear { appDelegate.connect(to: model, updateController: updateController) }
        }
        .defaultSize(width: 1180, height: 820)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { updateController.checkForUpdates() }
                    .disabled(!updateController.isEnabled)
            }
            CommandGroup(after: .newItem) {
                Button("选择文件…") { model.chooseFiles() }
                    .keyboardShortcut("o")
                    .disabled(model.isScanningFiles || model.isTaskConfigurationFrozen)
                Button("选择文件夹…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(model.isScanningFiles || model.isTaskConfigurationFrozen)
                Button("粘贴素材") { model.pasteFromPasteboard() }
                    .disabled(model.isTaskConfigurationFrozen)
                    .accessibilityIdentifier("queue.paste")
                Button("上移选中素材") { model.browsingURL.map { model.moveQueueItem($0, .up) } }
                    .keyboardShortcut(.upArrow, modifiers: [.command, .option])
                    .disabled(model.browsingURL.map { !model.canMoveQueueItem($0, .up) } ?? true)
                Button("下移选中素材") { model.browsingURL.map { model.moveQueueItem($0, .down) } }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .option])
                    .disabled(model.browsingURL.map { !model.canMoveQueueItem($0, .down) } ?? true)
                Divider()
                Button("打开对比（空格）") { model.openQueueComparison() }
                    .disabled(!model.canOpenQueueComparison)
                    .accessibilityIdentifier("queue.compare")
                Button("历史记录…") {
                    model.queueStatusItem.openMainWindow()
                    model.showsProcessingHistory = true
                }
                .disabled(model.hasPreviewComparison || model.isEditingImageProtection)
                .accessibilityIdentifier("queue.history")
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
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(!model.canRetryFailed)
                if model.isProcessing {
                    Button(model.isPaused ? "继续任务" : "暂停任务") { model.togglePause() }
                        .keyboardShortcut("p", modifiers: [.command, .option])
                    Button("取消任务") { model.cancel() }
                        .keyboardShortcut(".", modifiers: .command)
                } else if model.isGeneratingPreview {
                    Button("取消预览") { model.cancelPreview() }
                        .keyboardShortcut(".", modifiers: .command)
                } else if model.isInstallingGenerativeModels {
                    Button("取消模型安装") { model.cancelGenerativeModelInstall() }
                        .keyboardShortcut(".", modifiers: .command)
                        .disabled(model.isCancellingGenerativeModelInstall)
                }
                Divider()
                Button("打开 Release 下载页") { model.openReleaseDownloads() }
                Divider()
                Button("安装 VOSR 模型包…") { model.chooseAndInstallGenerativeModels() }
                    .disabled(model.isProcessing || model.isGeneratingPreview || model.isInstallingGenerativeModels || model.isScanningFiles)
            }
        }

        Settings {
            GeneralSettingsView(model: model)
        }
    }
}
