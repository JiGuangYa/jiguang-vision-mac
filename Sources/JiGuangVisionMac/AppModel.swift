import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    @Published var mode: TaskMode {
        didSet {
            if !isRevertingFrozenConfiguration,
               mode != oldValue,
               isTaskConfigurationFrozen {
                isRevertingFrozenConfiguration = true
                mode = oldValue
                isRevertingFrozenConfiguration = false
                alertMessage = "已暂停任务的处理方式已锁定。请直接继续，或先放弃剩余任务。"
                return
            }
            cancelFileScan(resetStatus: true)
            selectedFiles.removeAll { !SupportedMedia.accepts($0, for: mode) }
            retainFolderDiscoveryMarkersForCurrentQueue()
            closePreview()
            saveSettings()
            refreshModelRecommendation()
        }
    }
    @Published private(set) var selectedFiles: [URL] = []
    @Published var options: ProcessingOptions {
        didSet {
            if !isRevertingFrozenConfiguration,
               options != oldValue,
               isTaskConfigurationFrozen {
                isRevertingFrozenConfiguration = true
                options = oldValue
                isRevertingFrozenConfiguration = false
                alertMessage = "已暂停任务的处理设置已锁定。请直接继续，或先放弃剩余任务。"
                return
            }
            if oldValue.model != options.model && !isChangingModelFromRecommendation {
                recommendationWasApplied = false
                previousModelBeforeRecommendation = nil
            }
            if oldValue.imageEngine != options.imageEngine {
                closePreview()
                refreshModelRecommendation()
            }
            if !isRevertingFrozenConfiguration,
               oldValue.outputDirectory?.standardizedFileURL != options.outputDirectory?.standardizedFileURL {
                applyChangedOutputDirectoryBoundary()
            }
            saveSettings()
        }
    }
    @Published var toolStatus = ToolLocator.discover()
    @Published var isProcessing = false
    @Published var progress = 0.0
    @Published var stage = "等待开始"
    @Published var stageDetail = ""
    @Published var logLines: [String] = []
    @Published var completedOutputs: [URL] = []
    @Published private(set) var failedItems: [BatchProcessingFailure] = []
    @Published var alertMessage: String?
    @Published private(set) var modelRecommendation: ModelRecommendationDecision?
    @Published private(set) var isAnalyzingRecommendation = false
    @Published private(set) var isScanningFiles = false
    @Published private(set) var fileScanDetail = ""
    @Published private(set) var recommendationWasApplied = false
    @Published private(set) var previewComparison: PreviewComparison?
    @Published private(set) var enginePreviewComparison: EnginePreviewComparison?
    @Published private(set) var isGeneratingPreview = false
    @Published private(set) var previewStage = ""
    @Published private(set) var isInstallingGenerativeModels = false
    @Published private(set) var modelInstallProgress = 0.0
    @Published private(set) var modelInstallStage = ""
    @Published private(set) var modelInstallDetail = ""
    @Published private(set) var interruptedSession: PendingProcessingSession?
    @Published private(set) var recoveryPersistenceWarning: String?
    @Published private(set) var recoveryRecordCleanupWarning: String?
    @Published private(set) var recoveryWorkDirectoryWarning: String?
    @Published private(set) var continuationSavePending = false

    private let processor = MediaProcessor()
    private let previewProcessor = MediaProcessor()
    private let generativeModelInstaller = GenerativeModelInstaller()
    private var processingTask: Task<Void, Never>?
    private var recommendationTask: Task<Void, Never>?
    private var fileScanTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var modelInstallTask: Task<Void, Never>?
    private var recommendationGeneration = 0
    private var fileScanGeneration = 0
    private var previousModelBeforeRecommendation: UpscaleModel?
    private var isChangingModelFromRecommendation = false
    private var recommendationDismissed = false
    private let settingsStore: AppSettingsStore?
    private let processingSessionStore: ProcessingSessionStore
    private let processInstanceLease: ProcessLifetimeLease
    private var activeProcessingSession: PendingProcessingSession?
    private var restoredSessionPendingTakeover: PendingProcessingSession?
    private var completedOutputPaths = Set<String>()
    private var processingActivity: NSObjectProtocol?
    private var preservesSessionForTermination = false
    private var preservesRecoveredOutputsOnNextStart = false
    private var softwareEncoderFallbackDecision: Bool?
    private var recoverySnapshotNeedsRewrite = false
    private var recoveryCleanupPending = false
    private var activeProgressMailbox: ProgressUpdateMailbox?
    private var isRevertingFrozenConfiguration = false
    private var folderDiscoveredInputPaths = Set<String>()
    private var terminalDiagnosticFailure: String?
    private var lastAttemptedDiagnosticInputs: DiagnosticInputSummary?

    init(
        defaults: UserDefaults = .standard,
        processingSessionStore: @autoclosure () -> ProcessingSessionStore = ProcessingSessionStore()
    ) {
        let processInstanceLease = JiGuangInstanceLease.shared
        let uiSmokeTestRoot = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        let settingsStore = uiSmokeTestRoot == nil ? AppSettingsStore(defaults: defaults) : nil
        let activeProcessingSessionStore: ProcessingSessionStore
        if !processInstanceLease.isHeld {
            // Do not even evaluate the default store factory: resolving its
            // legacy path probes the recovery directory. This inert instance
            // exists only to finish stored-property initialization before the
            // guarded early return below.
            activeProcessingSessionStore = ProcessingSessionStore(
                fileURL: URL(fileURLWithPath: "/dev/null/jgv-no-instance-lease")
            )
        } else if let uiSmokeTestRoot {
            let recoveryFile = uiSmokeTestRoot
                .appendingPathComponent("Library/Application Support/JiGuang Vision Mac/recovery", isDirectory: true)
                .appendingPathComponent("pending-session.json")
            activeProcessingSessionStore = ProcessingSessionStore(fileURL: recoveryFile)
        } else {
            activeProcessingSessionStore = processingSessionStore()
        }
        self.settingsStore = settingsStore
        self.processingSessionStore = activeProcessingSessionStore
        self.processInstanceLease = processInstanceLease
        if let saved = settingsStore?.load() {
            mode = saved.mode
            options = saved.options
        } else {
            mode = .imageUpscale
            options = ProcessingOptions()
        }
        // A losing second process must not even read the recovery store: load
        // can legitimately finish committed clear transactions or quarantine
        // corrupt files. The shared lifetime lease makes this independent of
        // whether SwiftUI initializes the model or delegate first.
        guard processInstanceLease.isHeld else { return }
        switch activeProcessingSessionStore.loadForLaunch() {
        case .noSession:
            break
        case .session(let session):
            interruptedSession = session
        case .corruptFilesArchived(let archive):
            alertMessage = """
            检测到上次任务的恢复记录已损坏，未自动继续，以免错误清理或覆盖文件。

            原记录已完整保留在：
            \(archive.path)

            已完成的输出不会被删除；请重新加入仍需处理的源文件。
            """
        case .corruptFilesMissing:
            alertMessage = "检测到上次任务的恢复记录已损坏，但记录文件已经不存在。"
        case .corruptFilesCouldNotBeArchived(let decodingError, let archiveError):
            alertMessage = """
            检测到上次任务的恢复记录已损坏，但无法完整归档。应用未继续恢复，也不会自动清理相关暂存目录；请保留恢复目录并导出诊断。

            解码错误：\(decodingError)
            归档错误：\(archiveError)
            """
        case .readFailed(let message):
            alertMessage = """
            暂时无法读取上次任务的恢复记录，原文件未被修改，稍后重新启动仍可再次尝试。

            \(message)
            """
        }
    }

    var canStart: Bool {
        let interruptedSessionIsPrepared = interruptedSession == nil || isTaskConfigurationLocked
        return processInstanceLease.isHeld &&
            !isProcessing && !isGeneratingPreview && !isInstallingGenerativeModels && !isScanningFiles &&
            interruptedSessionIsPrepared && !recoveryCleanupPending && !continuationSavePending &&
            !selectedFiles.isEmpty && toolStatus.isReady(for: mode, options: options) &&
            options.validationIssue(for: mode) == nil
    }

    var isTaskConfigurationLocked: Bool {
        guard hasPreparedSessionIdentity, let interruptedSession else { return false }
        return interruptedSession.matchesPreparedResume(
            mode: mode,
            options: options,
            remainingInputs: selectedFiles
        )
    }

    var isTaskConfigurationFrozen: Bool {
        hasPreparedSessionIdentity || continuationSavePending
    }

    private var hasPreparedSessionIdentity: Bool {
        guard let interruptedSession else { return false }
        return restoredSessionPendingTakeover?.identifier == interruptedSession.identifier
    }

    var canRetryContinuationSave: Bool {
        !isProcessing && continuationSavePending && activeProcessingSession != nil
    }

    var startActionTitle: String {
        if isTaskConfigurationLocked {
            return "继续处理剩余 \(selectedFiles.count) 项"
        }
        if isRetryingFailedQueue {
            return "仅重试失败 \(failedItems.count) 项"
        }
        return "应用设置后开始"
    }

    var startActionHint: String {
        if isTaskConfigurationLocked {
            return "继续原任务，仅处理尚未完成的素材；已完成输出不会重复计算"
        }
        if isRetryingFailedQueue {
            return "仅重新处理失败项；已完成输出不会重复计算"
        }
        return canStart ? "开始处理任务列表中的素材" : "请先添加兼容素材并确认本机环境可用"
    }

    var environmentReady: Bool { toolStatus.isReady(for: mode, options: options) }
    var environmentSummary: String { toolStatus.missingSummary(for: mode, options: options) }
    var usesGenerativeImageEngine: Bool { options.usesGenerativeImageEngine(for: mode) }
    var recoveryWarning: String? {
        let warning = [
            recoveryPersistenceWarning,
            recoveryRecordCleanupWarning,
            recoveryWorkDirectoryWarning,
        ]
            .compactMap { $0 }
            .joined(separator: "\n\n")
        return warning.isEmpty ? nil : warning
    }
    var canRetryRecoveryCleanup: Bool { !isProcessing && recoveryCleanupPending }

    private var isRetryingFailedQueue: Bool {
        guard !failedItems.isEmpty else { return false }
        return failedItems.map { $0.input.standardizedFileURL.path }
            == selectedFiles.map { $0.standardizedFileURL.path }
    }

    var showsModelRecommendation: Bool {
        !recommendationDismissed && (isAnalyzingRecommendation || modelRecommendation != nil)
    }

    var canGeneratePreview: Bool {
        mode == .imageUpscale && options.imageEngine == .faithful && !selectedFiles.isEmpty && !isProcessing && !isGeneratingPreview && !isInstallingGenerativeModels &&
            !isScanningFiles && !isAnalyzingRecommendation && environmentReady
    }

    var canGenerateEnginePreview: Bool {
        mode == .imageUpscale && !selectedFiles.isEmpty && !isProcessing && !isGeneratingPreview && !isInstallingGenerativeModels &&
            !isScanningFiles && toolStatus.imageReady && toolStatus.generativeImageReady
    }

    var hasPreviewComparison: Bool { previewComparison != nil || enginePreviewComparison != nil }

    func refreshTools() {
        toolStatus = ToolLocator.discover()
    }

    func openReleaseDownloads() {
        guard let url = URL(string: "https://github.com/JiGuangYa/jiguang-vision-mac/releases/latest") else { return }
        NSWorkspace.shared.open(url)
    }

    func chooseAndInstallGenerativeModels() {
        guard !isProcessing, !isGeneratingPreview, !isInstallingGenerativeModels, !isScanningFiles else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 VOSR Core ML 模型包"
        panel.message = "可选择 JiGuang-VOSR-CoreML.zip，或包含 models/vosr-coreml 的已解压目录。安装前会进行完整 SHA-256 校验。"
        panel.prompt = "校验并安装"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.zip]
        if panel.runModal() == .OK, let source = panel.url {
            installGenerativeModels(from: source)
        }
    }

    func installGenerativeModels(from source: URL) {
        guard !isProcessing, !isGeneratingPreview, !isInstallingGenerativeModels, !isScanningFiles else { return }
        isInstallingGenerativeModels = true
        modelInstallProgress = 0
        modelInstallStage = "准备模型安装"
        modelInstallDetail = source.lastPathComponent
        modelInstallTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await generativeModelInstaller.install(from: source) { [weak self] update in
                    Task { @MainActor in
                        self?.modelInstallProgress = update.fraction
                        self?.modelInstallStage = update.stage
                        self?.modelInstallDetail = update.detail
                    }
                }
                // A successful return means the installer crossed its
                // non-cancellable atomic replacement boundary and completed
                // post-install validation. Do not relabel that durable success
                // as cancelled merely because the UI task was cancelled late.
                self.refreshTools()
                let successMessage: String
                if result.wasAlreadyInstalled {
                    successMessage = "VOSR Core ML 模型已经完整安装，无需重复复制。"
                } else if let backup = result.backupURL {
                    successMessage = "VOSR Core ML 模型安装并复核完成。\n旧模型已安全备份到：\n\(backup.path)"
                } else {
                    successMessage = "VOSR Core ML 模型安装并复核完成，现在可以使用生成式重绘和双引擎局部对比。"
                }
                if let warning = result.warning {
                    self.modelInstallStage = "模型安装完成（有警告）"
                    self.modelInstallDetail = "⚠️ \(warning)"
                    self.alertMessage = "\(successMessage)\n\n⚠️ 安装警告\n\(warning)"
                } else {
                    self.alertMessage = successMessage
                }
            } catch is CancellationError {
                self.modelInstallStage = "模型安装已取消"
                self.modelInstallDetail = "临时文件已清理"
            } catch ProcessorError.cancelled {
                self.modelInstallStage = "模型安装已取消"
                self.modelInstallDetail = "临时文件已清理"
            } catch {
                self.modelInstallStage = "模型安装失败"
                self.modelInstallDetail = error.localizedDescription
                self.alertMessage = error.localizedDescription
            }
            self.isInstallingGenerativeModels = false
            self.modelInstallTask = nil
        }
    }

    func cancelGenerativeModelInstall() {
        guard isInstallingGenerativeModels else { return }
        generativeModelInstaller.cancel()
        modelInstallTask?.cancel()
        modelInstallStage = "正在取消模型安装…"
    }

    func chooseFiles() {
        guard !isProcessing, !isScanningFiles, allowTaskConfigurationEditing() else { return }
        let panel = NSOpenPanel()
        panel.title = mode.expectsImages ? "选择要超分的图片" : "选择要处理的视频"
        panel.prompt = "添加"
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowedContentTypes = mode.expectsImages ? [.image] : [.movie, .video]
        if panel.runModal() == .OK { addURLs(panel.urls) }
    }

    func openExternalURLs(_ urls: [URL]) {
        guard !isProcessing else {
            alertMessage = "当前任务正在处理，请完成或取消后再添加素材。"
            return
        }
        guard allowTaskConfigurationEditing() else { return }
        let directories = urls.filter { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
        }
        let directoryPaths = Set(directories.map { $0.standardizedFileURL.path })
        let firstSupported = urls.first(where: {
            !directoryPaths.contains($0.standardizedFileURL.path)
                && (SupportedMedia.accepts($0, for: .imageUpscale)
                    || SupportedMedia.accepts($0, for: .videoUpscale))
        })
        guard firstSupported != nil || !directories.isEmpty else {
            alertMessage = urls.count == 1
                ? "不支持的素材格式：\(urls[0].lastPathComponent)"
                : "所选文件中没有支持的图片或视频。"
            return
        }

        let targetMode: TaskMode = if let firstSupported {
            if SupportedMedia.accepts(firstSupported, for: .imageUpscale) {
                .imageUpscale
            } else {
                mode.expectsImages ? .videoUpscale : mode
            }
        } else {
            mode
        }
        if mode != targetMode { mode = targetMode }

        let accepted = urls.filter {
            !directoryPaths.contains($0.standardizedFileURL.path)
                && SupportedMedia.accepts($0, for: targetMode)
        }
        addURLs(accepted + directories)
        let skippedCount = urls.count - accepted.count - directories.count
        if skippedCount > 0 {
            alertMessage = "已添加 \(accepted.count) 个素材；另有 \(skippedCount) 个与当前任务类型不兼容，已跳过。"
        }
    }

    func chooseFolder() {
        guard !isProcessing, !isScanningFiles, allowTaskConfigurationEditing() else { return }
        let panel = NSOpenPanel()
        panel.title = "选择素材文件夹"
        panel.prompt = "扫描文件夹"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let directory = panel.url { addDirectory(directory) }
    }

    func chooseOutputDirectory() {
        guard allowTaskConfigurationEditing() else { return }
        let panel = NSOpenPanel()
        panel.title = "选择输出目录"
        panel.prompt = "选择"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK { options.outputDirectory = panel.url }
    }

    func useDefaultOutputDirectory() {
        guard allowTaskConfigurationEditing() else { return }
        options.outputDirectory = nil
    }

    func restoreDefaultSettings() {
        guard !isProcessing, allowTaskConfigurationEditing() else { return }
        mode = .imageUpscale
        options = ProcessingOptions()
        settingsStore?.reset()
        saveSettings()
    }

    func addURLs(_ urls: [URL]) {
        guard !isProcessing else {
            alertMessage = "当前任务正在处理，请完成或取消后再添加素材。"
            return
        }
        guard !isScanningFiles else {
            alertMessage = "正在扫描素材文件夹；可等待完成或先取消扫描。"
            return
        }
        guard allowTaskConfigurationEditing() else { return }
        var existing = Set(selectedFiles.map(\.standardizedFileURL))
        var filesToAdd: [URL] = []
        var directories: [URL] = []
        for url in urls {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                directories.append(url)
            } else {
                let standardized = url.standardizedFileURL
                // An explicitly selected file is intentional even if the same
                // path was previously found by a folder scan.
                folderDiscoveredInputPaths.remove(standardized.path)
                if SupportedMedia.accepts(standardized, for: mode), existing.insert(standardized).inserted {
                    filesToAdd.append(standardized)
                }
            }
        }
        if !filesToAdd.isEmpty {
            selectedFiles.append(contentsOf: filesToAdd)
            closePreview()
            if directories.isEmpty { refreshModelRecommendation() }
        }
        if !directories.isEmpty { scanDirectories(directories) }
    }

    func addDirectory(_ directory: URL) {
        guard !isProcessing, !isScanningFiles, allowTaskConfigurationEditing() else { return }
        scanDirectories([directory])
    }

    func cancelFileScan() {
        cancelFileScan(resetStatus: false)
        refreshModelRecommendation()
    }

    func remove(_ url: URL) {
        guard allowTaskConfigurationEditing() else { return }
        selectedFiles.removeAll { $0 == url }
        folderDiscoveredInputPaths.remove(url.standardizedFileURL.path)
        closePreview()
        refreshModelRecommendation()
    }

    func clearFiles() {
        guard !isProcessing, allowTaskConfigurationEditing() else { return }
        cancelFileScan(resetStatus: true)
        selectedFiles.removeAll()
        folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
        completedOutputs.removeAll()
        completedOutputPaths.removeAll(keepingCapacity: true)
        failedItems.removeAll()
        terminalDiagnosticFailure = nil
        lastAttemptedDiagnosticInputs = nil
        preservesRecoveredOutputsOnNextStart = false
        restoredSessionPendingTakeover = nil
        continuationSavePending = false
        progress = 0
        stage = "等待开始"
        stageDetail = ""
        closePreview()
        refreshModelRecommendation()
    }

    func restoreInterruptedSession() {
        guard !isProcessing, let session = interruptedSession else { return }
        restoredSessionPendingTakeover = nil
        preservesRecoveredOutputsOnNextStart = false
        continuationSavePending = false
        let mountedVolumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ) ?? []
        let unavailableVolumes = ProcessingSessionStore.unmountedVolumeRoots(
            for: session,
            mountedVolumeURLs: mountedVolumes
        )
        guard unavailableVolumes.isEmpty else {
            let paths = unavailableVolumes.map(\.path).joined(separator: "\n")
            alertMessage = """
            上次任务使用的外置磁盘尚未挂载，恢复记录和卡片已完整保留。请先重新连接磁盘后再恢复：

            \(paths)
            """
            return
        }

        var remaining: [URL] = []
        var missingCount = 0
        for input in session.remainingInputs {
            do {
                if try ProcessingSessionStore.readableRegularFileExists(at: input),
                   SupportedMedia.accepts(input, for: session.mode) {
                    remaining.append(input)
                } else {
                    missingCount += 1
                }
            } catch {
                alertMessage = """
                暂时无法读取待恢复素材，恢复记录和卡片已完整保留。请修复磁盘、权限或文件系统问题后重试：

                \(input.path)
                \(error.localizedDescription)
                """
                return
            }
        }
        var outputs: [URL] = []
        var missingOutputCount = 0
        for output in session.completedOutputs {
            do {
                if try ProcessingSessionStore.readableRegularFileExists(at: output) {
                    outputs.append(output)
                } else {
                    missingOutputCount += 1
                }
            } catch {
                alertMessage = """
                暂时无法读取上次任务的已完成输出，恢复记录和卡片已完整保留。请修复磁盘、权限或文件系统问题后重试：

                \(output.path)
                \(error.localizedDescription)
                """
                return
            }
        }

        let preparedSession = PendingProcessingSession(
            identifier: session.identifier,
            startedAt: session.startedAt,
            mode: session.mode,
            options: session.options,
            remainingInputs: remaining,
            completedOutputs: outputs,
            workDirectories: session.workDirectories
        )

        // Keep the on-disk session and its recovery card until Start has
        // removed stale work directories and durably saved an owned takeover
        // snapshot with this exact identifier.
        recoveryCleanupPending = false
        recoveryRecordCleanupWarning = nil
        recoveryWorkDirectoryWarning = nil
        closePreview()
        mode = session.mode
        options = session.options
        selectedFiles = remaining
        folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
        completedOutputs = outputs
        completedOutputPaths = Set(outputs.map { $0.standardizedFileURL.path })
        interruptedSession = preparedSession
        restoredSessionPendingTakeover = preparedSession
        preservesRecoveredOutputsOnNextStart = !outputs.isEmpty
        failedItems.removeAll()
        terminalDiagnosticFailure = nil
        lastAttemptedDiagnosticInputs = DiagnosticPrivacy.summarizeInputs(
            remaining,
            totalCount: remaining.count + outputs.count
        )
        progress = outputs.isEmpty ? 0 : Double(outputs.count) / Double(max(1, outputs.count + remaining.count))
        stage = remaining.isEmpty ? "已恢复完成结果" : "已恢复上次未完成任务"
        stageDetail = remaining.isEmpty
            ? "找到 \(outputs.count) 个已完成文件；恢复点仍安全保留"
            : "待继续 \(remaining.count) 个，已完成 \(outputs.count) 个；开始时安全接管恢复点"
        var notices: [String] = []
        if missingCount > 0 { notices.append("恢复时有 \(missingCount) 个源文件已移动或删除，未加入队列。") }
        if missingOutputCount > 0 {
            notices.append("恢复时有 \(missingOutputCount) 个已完成输出已移动或删除，未加入结果列表。")
        }
        if !notices.isEmpty { alertMessage = notices.joined(separator: "\n\n") }
        refreshModelRecommendation()
    }

    func requestDismissInterruptedSession() {
        guard let session = interruptedSession else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if hasPreparedSessionIdentity {
            alert.messageText = "放弃剩余 \(session.remainingInputs.count) 个任务？"
            alert.informativeText = "已完成的 \(session.completedOutputs.count) 个输出不会被删除，但安全续跑点和剩余队列会被清除。此操作无法撤销。"
            alert.addButton(withTitle: "继续保留")
            alert.addButton(withTitle: "放弃剩余任务")
        } else {
            alert.messageText = "忽略这份任务恢复记录？"
            alert.informativeText = "已完成输出不会被删除，但剩余队列和恢复点会被清除。此操作无法撤销。"
            alert.addButton(withTitle: "继续保留")
            alert.addButton(withTitle: "忽略恢复记录")
        }
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        dismissInterruptedSession()
    }

    private func dismissInterruptedSession() {
        guard let session = interruptedSession else { return }
        let discardingPreparedContinuation = hasPreparedSessionIdentity
        let retainedOutputCount = completedOutputs.count
        let cleanupFailures: [URL]
        do {
            cleanupFailures = try processingSessionStore.clearSessionArtifacts(for: session)
        } catch {
            reportRecoveryCleanupFailure(
                "无法清除旧恢复记录，因此尚未忽略该任务。记录与恢复卡片均保持不变，可稍后重试",
                error: error
            )
            return
        }
        guard cleanupFailures.isEmpty else {
            reportRecoveryWorkDirectoryCleanupFailure(
                cleanupFailures,
                context: "尚未忽略该任务；部分旧暂存目录无法清理，恢复记录与卡片均已保留"
            )
            return
        }
        interruptedSession = nil
        restoredSessionPendingTakeover = nil
        preservesRecoveredOutputsOnNextStart = false
        continuationSavePending = false
        if activeProcessingSession?.identifier == session.identifier {
            activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
        }
        recoveryCleanupPending = false
        recoveryRecordCleanupWarning = nil
        recoveryWorkDirectoryWarning = nil
        if discardingPreparedContinuation {
            selectedFiles.removeAll()
            folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
            progress = retainedOutputCount > 0 ? 1 : 0
            stage = "剩余任务已放弃"
            stageDetail = retainedOutputCount > 0
                ? "已完成的 \(retainedOutputCount) 个输出仍然保留"
                : "没有输出文件被删除"
            refreshModelRecommendation()
        }
    }

    func applyModelRecommendation() {
        guard allowTaskConfigurationEditing(),
              let recommendation = modelRecommendation,
              options.model != recommendation.recommendedModel else { return }
        previousModelBeforeRecommendation = options.model
        isChangingModelFromRecommendation = true
        options.model = recommendation.recommendedModel
        isChangingModelFromRecommendation = false
        recommendationWasApplied = true
    }

    func undoModelRecommendation() {
        guard allowTaskConfigurationEditing(),
              recommendationWasApplied,
              let previousModelBeforeRecommendation else { return }
        isChangingModelFromRecommendation = true
        options.model = previousModelBeforeRecommendation
        isChangingModelFromRecommendation = false
        self.previousModelBeforeRecommendation = nil
        recommendationWasApplied = false
    }

    func dismissModelRecommendation() {
        recommendationTask?.cancel()
        recommendationTask = nil
        isAnalyzingRecommendation = false
        recommendationDismissed = true
    }

    func generatePreview() {
        guard canGeneratePreview, let input = selectedFiles.first else { return }
        closePreview()
        isGeneratingPreview = true
        previewStage = "准备智能裁切"
        let family = modelRecommendation?.family ?? options.model.contentFamily
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let comparison = try await PreviewComparisonGenerator.generate(
                    input: input,
                    family: family,
                    processor: previewProcessor
                ) { [weak self] detail in
                    Task { @MainActor in self?.previewStage = detail }
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: comparison.workingDirectory)
                    return
                }
                self.previewComparison = comparison
                self.previewStage = "局部对比已完成"
            } catch is CancellationError {
                self.previewStage = "预览已取消"
            } catch ProcessorError.cancelled {
                self.previewStage = "预览已取消"
            } catch {
                self.previewStage = "预览失败"
                self.alertMessage = "局部对比生成失败：\(error.localizedDescription)"
            }
            self.isGeneratingPreview = false
            self.previewTask = nil
        }
    }

    func generateEnginePreview() {
        guard canGenerateEnginePreview, let input = selectedFiles.first else { return }
        closePreview()
        isGeneratingPreview = true
        previewStage = "准备双引擎局部对比"
        let faithfulModel = options.model
        let seed = options.generativeSeed
        let colorAlignment = options.generativeColorAlignment
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let comparison = try await EnginePreviewComparisonGenerator.generate(
                    input: input,
                    faithfulModel: faithfulModel,
                    seed: seed,
                    colorAlignment: colorAlignment,
                    processor: previewProcessor
                ) { [weak self] detail in
                    Task { @MainActor in self?.previewStage = detail }
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: comparison.workingDirectory)
                    return
                }
                self.enginePreviewComparison = comparison
                self.previewStage = "双引擎局部对比已完成"
            } catch is CancellationError {
                self.previewStage = "预览已取消"
            } catch ProcessorError.cancelled {
                self.previewStage = "预览已取消"
            } catch {
                self.previewStage = "预览失败"
                self.alertMessage = "双引擎局部对比生成失败：\(error.localizedDescription)"
            }
            self.isGeneratingPreview = false
            self.previewTask = nil
        }
    }

    func cancelPreview() {
        guard isGeneratingPreview else { return }
        previewProcessor.cancel()
        previewTask?.cancel()
        previewTask = nil
        isGeneratingPreview = false
        previewStage = "预览已取消"
    }

    func choosePreviewModel(_ selectedModel: UpscaleModel) {
        guard allowTaskConfigurationEditing() else { return }
        options.model = selectedModel
        closePreview()
    }

    func choosePreviewEngine(_ engine: ImageProcessingEngine) {
        guard allowTaskConfigurationEditing() else { return }
        options.imageEngine = engine
        closePreview()
    }

    func closePreview() {
        if isGeneratingPreview { cancelPreview() }
        if let directory = previewComparison?.workingDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
        if let directory = enginePreviewComparison?.workingDirectory {
            try? FileManager.default.removeItem(at: directory)
        }
        previewComparison = nil
        enginePreviewComparison = nil
    }

    func start() {
        if isRetryingFailedQueue {
            retryFailed()
            return
        }
        let preserveRecoveredOutputs = preservesRecoveredOutputsOnNextStart
        if beginProcessing(inputs: selectedFiles, preservingCompletedOutputs: preserveRecoveredOutputs) {
            preservesRecoveredOutputsOnNextStart = false
        }
    }

    func retryFailed() {
        guard !isProcessing, !isScanningFiles, !failedItems.isEmpty else { return }
        let retryInputs = failedItems.map(\.input)
        selectedFiles = retryInputs
        retainFolderDiscoveryMarkersForCurrentQueue()
        closePreview()
        refreshModelRecommendation()
        beginProcessing(inputs: retryInputs, preservingCompletedOutputs: true)
    }

    @discardableResult
    private func beginProcessing(inputs: [URL], preservingCompletedOutputs: Bool) -> Bool {
        if let issue = options.validationIssue(for: mode) {
            alertMessage = "处理参数无效：\(issue)"
            return false
        }
        guard canStart, !inputs.isEmpty else { return false }
        let resumedSession = restoredSessionPendingTakeover.flatMap { restored in
            interruptedSession?.identifier == restored.identifier ? restored : nil
        }
        if let resumedSession {
            for input in inputs {
                do {
                    guard try ProcessingSessionStore.readableRegularFileExists(at: input) else {
                        alertMessage = "待恢复素材已不存在，任务尚未开始，原恢复记录仍保留。请重新点击“恢复任务”刷新队列：\n\(input.path)"
                        return false
                    }
                } catch {
                    alertMessage = "待恢复素材暂时不可读，任务尚未开始，原恢复记录仍保留：\n\(input.path)\n\(error.localizedDescription)"
                    return false
                }
            }
            for output in completedOutputs {
                do {
                    guard try ProcessingSessionStore.readableRegularFileExists(at: output) else {
                        alertMessage = "已完成输出在接管前已不存在，任务尚未开始，原恢复记录仍保留。请重新点击“恢复任务”刷新结果：\n\(output.path)"
                        return false
                    }
                } catch {
                    alertMessage = "已完成输出在接管前暂时不可读，任务尚未开始，原恢复记录仍保留：\n\(output.path)\n\(error.localizedDescription)"
                    return false
                }
            }
            do {
                let cleanupFailures = try processingSessionStore.prepareSessionForResume(resumedSession)
                guard cleanupFailures.isEmpty else {
                    reportRecoveryWorkDirectoryCleanupFailure(
                        cleanupFailures,
                        context: "恢复任务尚未开始；旧暂存目录无法安全清理，恢复记录与卡片均已保留"
                    )
                    return false
                }
            } catch {
                reportRecoveryCleanupFailure(
                    "恢复任务尚未开始；无法验证或准备原恢复记录，记录与卡片均已保留",
                    error: error
                )
                return false
            }
        }

        let existingOutputs = resumedSession == nil
            ? (preservingCompletedOutputs ? completedOutputs : [])
            : completedOutputs
        let selectedMode = mode
        let selectedOptions = options
        activeProcessingSession = PendingProcessingSession(
            identifier: resumedSession?.identifier ?? UUID(),
            startedAt: resumedSession?.startedAt ?? Date(),
            mode: selectedMode,
            options: selectedOptions,
            remainingInputs: inputs,
            completedOutputs: existingOutputs
        )
        recoverySnapshotNeedsRewrite = false
        recoveryCleanupPending = false
        guard persistActiveProcessingSession(
            failureContext: "无法创建任务恢复记录，处理没有开始"
        ) else {
            self.activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
            stage = "无法开始处理"
            stageDetail = "请解决恢复记录写入问题后重试"
            return false
        }
        if !preservingCompletedOutputs || lastAttemptedDiagnosticInputs == nil {
            lastAttemptedDiagnosticInputs = DiagnosticPrivacy.summarizeInputs(
                inputs,
                totalCount: inputs.count + existingOutputs.count
            )
        }
        if resumedSession != nil {
            interruptedSession = nil
            restoredSessionPendingTakeover = nil
        }
        continuationSavePending = false
        preservesSessionForTermination = false
        recoveryRecordCleanupWarning = nil
        isProcessing = true
        processingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "JiGuang Vision 正在处理图片或视频"
        )
        progress = 0
        stage = "准备处理"
        stageDetail = inputs.first?.lastPathComponent ?? ""
        logLines.removeAll()
        if !preservingCompletedOutputs {
            completedOutputs.removeAll()
            completedOutputPaths.removeAll(keepingCapacity: true)
        }
        failedItems.removeAll()
        terminalDiagnosticFailure = nil
        softwareEncoderFallbackDecision = nil
        let progressMailbox = ProgressUpdateMailbox()
        activeProgressMailbox = progressMailbox

        processingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let report = try await processor.processBatch(
                    inputs: inputs,
                    mode: selectedMode,
                    options: selectedOptions,
                    encoderFallbackHandler: { [weak self] request in
                        guard let self else { return false }
                        return await self.confirmSoftwareEncoderFallback(request)
                    }
                ) { [weak self] update in
                    let shouldScheduleDrain = progressMailbox.submit(update)
                    let requiresImmediateDrain: Bool
                    switch update.kind {
                    case .completedFile, .failedFile, .workingDirectory:
                        requiresImmediateDrain = true
                    case .stage, .log:
                        requiresImmediateDrain = false
                    }
                    guard shouldScheduleDrain || requiresImmediateDrain else { return }
                    Task { [weak self] in
                        if !requiresImmediateDrain {
                            try? await Task.sleep(for: .milliseconds(33))
                        }
                        await self?.drainProgressUpdates(from: progressMailbox)
                    }
                }
                self.drainProgressUpdates(from: progressMailbox)
                self.completedOutputs = Array(Set(existingOutputs + self.completedOutputs + report.outputs)).sorted {
                    $0.path.localizedStandardCompare($1.path) == .orderedAscending
                }
                self.completedOutputPaths = Set(self.completedOutputs.map { $0.standardizedFileURL.path })
                self.failedItems = report.failures
                self.selectedFiles = report.failures.map(\.input)
                self.retainFolderDiscoveryMarkersForCurrentQueue()
                self.progress = 1
                if report.failures.isEmpty {
                    self.stage = "全部完成"
                    self.stageDetail = "累计完成 \(self.completedOutputs.count) 个文件"
                } else if report.outputs.isEmpty {
                    self.stage = "本批文件均未完成"
                    self.stageDetail = "\(report.failedCount) 个失败；可展开原因后只重试失败项"
                } else {
                    self.stage = "批量处理完成，部分文件失败"
                    self.stageDetail = "成功 \(report.succeededCount) 个，失败 \(report.failedCount) 个"
                }
                self.appendLog("[批量汇总] 尝试 \(report.attemptedCount) 个，成功 \(report.succeededCount) 个，失败 \(report.failedCount) 个")
                if !self.preservesSessionForTermination { self.announceTerminalState() }
                self.finishActiveProcessingSession()
            } catch is CancellationError {
                self.drainProgressUpdates(from: progressMailbox)
                self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.cancelled {
                self.drainProgressUpdates(from: progressMailbox)
                self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.encoderFallbackDeclined {
                self.drainProgressUpdates(from: progressMailbox)
                self.appendLog("硬件视频编码不可用，用户取消了本次 CPU 编码回退")
                self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch {
                self.drainProgressUpdates(from: progressMailbox)
                if let processorError = error as? ProcessorError,
                   case .missingTools = processorError {
                    self.refreshTools()
                }
                let technicalDetail = error.localizedDescription
                let safeSummary = DiagnosticPrivacy.safeFailureSummary(technicalDetail)
                self.terminalDiagnosticFailure = technicalDetail
                self.alertMessage = "\(safeSummary)\n\n完整技术信息已保留在折叠的处理日志中。"
                self.appendLog(technicalDetail)
                self.applyInterruptedSessionState(
                    terminalStage: "处理已暂停",
                    failureDetail: safeSummary
                )
            }
            self.isProcessing = false
            self.processingTask = nil
            self.activeProgressMailbox = nil
            self.endProcessingActivity()
            if !self.isTaskConfigurationFrozen && !self.selectedFiles.isEmpty {
                self.refreshModelRecommendation()
            }
        }
        return true
    }

    private func applyInterruptedSessionState(
        terminalStage: String,
        failureDetail: String? = nil
    ) {
        guard let session = activeProcessingSession else {
            selectedFiles.removeAll()
            folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
            preservesRecoveredOutputsOnNextStart = false
            continuationSavePending = false
            stage = terminalStage
            stageDetail = "无法确认剩余队列；为避免重复处理，请重新添加仍需处理的素材"
            appendLog("[任务续跑] 活动任务缺少恢复状态，已阻止原队列直接重跑")
            announceTerminalState()
            return
        }

        var outputsByPath: [String: URL] = [:]
        for output in completedOutputs + session.completedOutputs {
            let normalized = output.standardizedFileURL
            outputsByPath[normalized.path] = normalized
        }
        completedOutputs = outputsByPath.values.sorted {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        completedOutputPaths = Set(completedOutputs.map { $0.path })
        failedItems.removeAll()

        let remaining = session.remainingInputs
        let completedCount = completedOutputs.count
        if remaining.isEmpty {
            selectedFiles.removeAll()
            folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
            preservesRecoveredOutputsOnNextStart = false
            continuationSavePending = false
            progress = 1
            stage = "全部完成"
            stageDetail = "取消生效前，\(completedCount) 个文件均已完成并提交"
            appendLog("[任务续跑] 取消边界前所有输出均已提交，无剩余队列")
            if !preservesSessionForTermination { announceTerminalState() }
            preservesSessionForTermination = false
            finishActiveProcessingSession()
            return
        }

        guard persistActiveProcessingSession(
            failureContext: "任务已停止，但无法保存最新续跑点；为避免重复处理，已阻止再次开始"
        ) else {
            restoredSessionPendingTakeover = nil
            preservesRecoveredOutputsOnNextStart = false
            continuationSavePending = true
            stage = "续跑点尚未保存"
            stageDetail = "已完成 \(completedCount) 个，仍有 \(remaining.count) 个；请重试保存后再继续"
            if !preservesSessionForTermination { announceTerminalState() }
            return
        }

        continuationSavePending = false
        interruptedSession = session
        restoredSessionPendingTakeover = session
        selectedFiles = remaining
        retainFolderDiscoveryMarkersForCurrentQueue()
        preservesRecoveredOutputsOnNextStart = !completedOutputs.isEmpty
        progress = completedOutputs.isEmpty
            ? 0
            : Double(completedOutputs.count) / Double(max(1, completedOutputs.count + remaining.count))
        stage = terminalStage
        let continuationDetail = "已完成 \(completedCount) 个，剩余 \(remaining.count) 个已安全保存；继续时不会重复处理"
        stageDetail = failureDetail.map { "\($0)；\(continuationDetail)" } ?? continuationDetail
        recommendationTask?.cancel()
        recommendationTask = nil
        isAnalyzingRecommendation = false
        modelRecommendation = nil
        appendLog("[任务续跑] \(continuationDetail)")
        if !preservesSessionForTermination { announceTerminalState() }
    }

    func retryContinuationSave() {
        guard canRetryContinuationSave else { return }
        applyInterruptedSessionState(terminalStage: "任务已暂停")
    }

    private func allowTaskConfigurationEditing() -> Bool {
        guard !isTaskConfigurationFrozen else {
            alertMessage = continuationSavePending
                ? "最新续跑点尚未保存。请先点击“重试保存续跑点”，避免已完成素材被重复处理。"
                : "当前队列是已暂停任务的安全续跑点。请直接继续，或先选择“放弃剩余任务”再创建新任务。"
            return false
        }
        return true
    }

    private func announceTerminalState() {
        let message = stageDetail.isEmpty ? stage : "\(stage)。\(stageDetail)"
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    private func confirmSoftwareEncoderFallback(_ request: EncoderFallbackRequest) -> Bool {
        if let decision = softwareEncoderFallbackDecision { return decision }

        let failedChecks = request.failedHardwareChecks
            .map { "• \($0)" }
            .joined(separator: "\n")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Apple 硬件编码未通过预检"
        alert.informativeText = """
        目标视频：\(request.targetSize.description)（\(request.requestedCodec.title)）

        未通过的硬件预检：
        \(failedChecks)

        可以仅为本次任务改用 \(request.softwareEncoderTitle)。处理会更慢、耗电可能增加，但不会修改已保存的编码设置。
        """
        alert.addButton(withTitle: "仅本次改用 CPU")
        alert.addButton(withTitle: "取消任务")
        let decision = alert.runModal() == .alertFirstButtonReturn
        softwareEncoderFallbackDecision = decision
        return decision
    }

    func cancel() {
        preservesSessionForTermination = false
        processor.cancel()
        processingTask?.cancel()
        stage = "正在取消…"
    }

    func prepareForRecoveryTermination() async -> Bool {
        guard isProcessing else { return !continuationSavePending }
        if let activeProgressMailbox { drainProgressUpdates(from: activeProgressMailbox) }
        guard persistActiveProcessingSession(
            failureContext: "无法保存退出恢复点，已取消退出"
        ) else {
            preservesSessionForTermination = false
            return false
        }
        preservesSessionForTermination = true
        let task = processingTask
        processor.cancel()
        task?.cancel()
        await processor.cancelAndWait()
        await task?.value
        if let remainingInputs = activeProcessingSession?.remainingInputs {
            if remainingInputs.isEmpty {
                preservesSessionForTermination = false
                finishActiveProcessingSession()
            } else {
                applyInterruptedSessionState(terminalStage: "任务已暂停")
            }
        }
        guard !continuationSavePending, !recoveryCleanupPending else {
            preservesSessionForTermination = false
            return false
        }
        return true
    }

    func retryRecoveryCleanup() {
        guard canRetryRecoveryCleanup else { return }
        guard let activeProcessingSession else {
            let message = "无法确认残留恢复记录的任务所有者，未执行无主清理；请重启应用重新读取记录。"
            recoveryRecordCleanupWarning = message
            alertMessage = message
            appendLog("[任务恢复] \(message)")
            return
        }
        do {
            let cleanupFailures = try processingSessionStore.clearSessionArtifacts(
                for: activeProcessingSession
            )
            guard cleanupFailures.isEmpty else {
                reportRecoveryWorkDirectoryCleanupFailure(
                    cleanupFailures,
                    context: "仍有暂存目录无法清理；恢复记录继续保留，可修复权限或占用后重试"
                )
                return
            }
            self.activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
            recoveryCleanupPending = false
            continuationSavePending = false
            recoveryPersistenceWarning = nil
            recoveryRecordCleanupWarning = nil
            recoveryWorkDirectoryWarning = nil
            stageDetail = "残留暂存目录与恢复记录已清理"
            appendLog("[任务恢复] 残留暂存目录与恢复记录已清除")
        } catch {
            reportRecoveryCleanupFailure("仍无法清除残留恢复记录，可修复权限或磁盘问题后重试", error: error)
        }
    }

    func openOutputFolder() {
        if !completedOutputs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(completedOutputs)
        } else if let directory = options.outputDirectory {
            NSWorkspace.shared.open(directory)
        }
    }

    func revealOutput(_ output: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([output])
    }

    func copyLog() {
        let report = diagnosticReport()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        alertMessage = "已复制脱敏诊断摘要。文件名、路径、工具命令与原始日志均未进入剪贴板。"
    }

    func copyFullLog() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "复制包含隐私信息的完整日志？"
        alert.informativeText = "完整日志可能包含文件名、绝对路径、用户名、工具命令及原始输出。系统剪贴板还可能被其他应用或跨设备同步读取。"
        alert.addButton(withTitle: "复制完整日志")
        alert.addButton(withTitle: "取消")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logLines.joined(separator: "\n"), forType: .string)
        alertMessage = "已按你的选择复制完整日志。"
    }

    func exportDiagnostics() {
        let disclosureAlert = NSAlert()
        disclosureAlert.alertStyle = .informational
        disclosureAlert.messageText = "导出哪一种诊断报告？"
        disclosureAlert.informativeText = "脱敏报告会保留版本、设置、工具状态、匿名素材与错误分类，同时隐藏文件名、绝对路径、工具命令和原始日志。建议先发送脱敏报告。"
        disclosureAlert.addButton(withTitle: "导出脱敏报告（推荐）")
        disclosureAlert.addButton(withTitle: "导出完整报告…")
        disclosureAlert.addButton(withTitle: "取消")
        disclosureAlert.buttons.last?.keyEquivalent = "\u{1b}"

        let disclosure: DiagnosticDisclosure
        switch disclosureAlert.runModal() {
        case .alertFirstButtonReturn:
            disclosure = .redacted
        case .alertSecondButtonReturn:
            guard confirmFullDiagnosticExport() else { return }
            disclosure = .full
        default:
            return
        }

        let panel = NSSavePanel()
        panel.title = disclosure == .redacted ? "导出脱敏诊断报告" : "导出完整诊断报告"
        panel.prompt = "导出"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        let privacySuffix = disclosure == .redacted ? "Redacted" : "Full"
        panel.nameFieldStringValue = "JiGuang-Vision-Diagnostics-\(privacySuffix)-\(Self.fileTimestamp()).txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            try DiagnosticReportFileWriter.write(diagnosticReport(disclosure: disclosure), to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            let privacyLabel = disclosure == .redacted ? "脱敏诊断报告" : "完整诊断报告"
            alertMessage = "\(privacyLabel)已导出到：\n\(url.path)"
        } catch {
            alertMessage = "诊断报告导出失败：\(error.localizedDescription)"
        }
    }

    private func confirmFullDiagnosticExport() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认导出完整诊断报告？"
        alert.informativeText = "报告将包含文件与文件夹名、绝对路径、工具位置、完整命令、错误输出和逐行日志。仅在可信支持人员明确需要时分享。"
        alert.addButton(withTitle: "继续导出完整报告")
        alert.addButton(withTitle: "返回")
        alert.buttons.last?.keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func drainProgressUpdates(from mailbox: ProgressUpdateMailbox) {
        receive(mailbox.drain())
    }

    private func receive(_ updates: [ProgressUpdate]) {
        guard !updates.isEmpty else { return }
        var newLogEntries: [String] = []
        let recoveryChanges: [ProcessingSessionChange] = updates.compactMap { update in
            switch update.kind {
            case .completedFile:
                guard let input = update.input else { return nil }
                return .completed(input: input, output: URL(fileURLWithPath: update.detail))
            case .workingDirectory:
                return .workDirectory(URL(fileURLWithPath: update.detail))
            case .stage, .log, .failedFile:
                return nil
            }
        }
        if let sessionIdentifier = activeProcessingSession?.identifier,
           !recoveryChanges.isEmpty,
           !recoverySnapshotNeedsRewrite {
            do {
                try processingSessionStore.append(recoveryChanges, to: sessionIdentifier)
            } catch {
                recoverySnapshotNeedsRewrite = true
                newLogEntries.append("[任务恢复] 无法追加恢复记录，将改写完整快照：\(error.localizedDescription)")
            }
        }

        for update in updates {
            switch update.kind {
            case .stage:
                if update.fraction > 0 { progress = max(progress, update.fraction) }
                stage = update.stage
                if !update.detail.isEmpty { stageDetail = update.detail }
            case .log:
                newLogEntries.append("[\(update.stage)] \(update.detail)")
            case .completedFile:
                newLogEntries.append("[完成] \(update.detail)")
                let output = URL(fileURLWithPath: update.detail).standardizedFileURL
                if FileManager.default.fileExists(atPath: output.path),
                   completedOutputPaths.insert(output.path).inserted {
                    completedOutputs.append(output)
                }
                if let input = update.input {
                    activeProcessingSession?.markCompleted(input: input, output: output)
                }
            case .failedFile:
                newLogEntries.append("[失败] \(update.detail)")
            case .workingDirectory:
                activeProcessingSession?.registerWorkDirectory(URL(fileURLWithPath: update.detail))
            }
        }
        appendLogs(newLogEntries)
        if recoverySnapshotNeedsRewrite {
            _ = persistActiveProcessingSession(
                failureContext: "无法更新任务恢复记录；当前任务仍在运行，请勿强制退出"
            )
        }
    }

    @discardableResult
    private func persistActiveProcessingSession(failureContext: String) -> Bool {
        guard let activeProcessingSession else { return true }
        do {
            try processingSessionStore.save(activeProcessingSession)
            recoverySnapshotNeedsRewrite = false
            recoveryPersistenceWarning = nil
            return true
        } catch {
            let message = "\(failureContext)：\(error.localizedDescription)"
            let shouldAlert = recoveryPersistenceWarning != message
            recoverySnapshotNeedsRewrite = true
            recoveryPersistenceWarning = message
            appendLog("[任务恢复] \(message)")
            if shouldAlert { alertMessage = message }
            return false
        }
    }

    private func finishActiveProcessingSession() {
        guard !preservesSessionForTermination else { return }
        guard let activeProcessingSession else { return }
        do {
            let cleanupFailures = try processingSessionStore.clearSessionArtifacts(
                for: activeProcessingSession
            )
            guard cleanupFailures.isEmpty else {
                recoveryCleanupPending = true
                if stageDetail.contains("临时文件已清理") {
                    stageDetail = "部分暂存目录尚未清理；恢复记录已保留，可重试清理"
                }
                reportRecoveryWorkDirectoryCleanupFailure(
                    cleanupFailures,
                    context: "任务已经结束，但部分暂存目录无法清理；恢复记录已保留，已完成输出不会受影响"
                )
                return
            }
            self.activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
            recoveryCleanupPending = false
            continuationSavePending = false
            recoveryPersistenceWarning = nil
            recoveryRecordCleanupWarning = nil
            recoveryWorkDirectoryWarning = nil
        } catch {
            recoveryCleanupPending = true
            reportRecoveryCleanupFailure(
                "任务已经结束，但残留恢复记录无法清除；下次启动前请重试清理，已完成输出不会受影响",
                error: error
            )
        }
    }

    private func reportRecoveryCleanupFailure(_ context: String, error: Error) {
        let message = "\(context)：\(error.localizedDescription)"
        recoveryRecordCleanupWarning = message
        alertMessage = message
        appendLog("[任务恢复] \(message)")
    }

    private func reportRecoveryWorkDirectoryCleanupFailure(_ failures: [URL], context: String) {
        let message = cleanupFailureMessage(failures, prefix: context)
        recoveryWorkDirectoryWarning = message
        alertMessage = message
        appendLog("[任务恢复] \(message)")
    }

    private func cleanupFailureMessage(_ failures: [URL], prefix: String) -> String {
        let paths = failures.prefix(3).map(\.path).joined(separator: "\n")
        let remainder = failures.count > 3 ? "\n另有 \(failures.count - 3) 个目录" : ""
        return "\(prefix)（\(failures.count) 个）：\n\(paths)\(remainder)"
    }

    private func endProcessingActivity() {
        if let processingActivity {
            ProcessInfo.processInfo.endActivity(processingActivity)
            self.processingActivity = nil
        }
    }

    private func appendLog(_ text: String) {
        appendLogs([text])
    }

    private func appendLogs(_ entries: [String]) {
        let newLines = entries.flatMap { text in
            text.split(whereSeparator: \Character.isNewline).map(String.init)
        }
        guard !newLines.isEmpty else { return }
        if newLines.count >= 800 {
            logLines = Array(newLines.suffix(800))
            return
        }
        let overflow = max(0, logLines.count + newLines.count - 800)
        if overflow > 0 { logLines.removeFirst(overflow) }
        logLines.append(contentsOf: newLines)
    }

    private func saveSettings() {
        settingsStore?.save(SavedAppSettings(mode: mode, options: options))
    }

    private func scanDirectories(_ directories: [URL]) {
        guard !directories.isEmpty, !isProcessing, !isScanningFiles else { return }
        let selectedOutputDirectory = options.outputDirectory?.standardizedFileURL
        let scannableDirectories: [URL]
        let blockedDirectoryCount: Int
        if let selectedOutputDirectory {
            scannableDirectories = directories.filter {
                !MediaFileDiscovery.isInsideExcludedSubtree(
                    $0,
                    excludedSubtrees: [selectedOutputDirectory]
                )
            }
            blockedDirectoryCount = directories.count - scannableDirectories.count
        } else {
            scannableDirectories = directories
            blockedDirectoryCount = 0
        }
        guard !scannableDirectories.isEmpty else {
            fileScanDetail = "素材文件夹位于自定义输出目录内，已阻止回扫"
            alertMessage = "所选素材文件夹位于自定义输出目录内。为避免把生成结果再次加入队列，请改选输出目录之外的素材文件夹，或先恢复为素材旁默认输出。手动选择单个文件仍可继续。"
            return
        }
        closePreview()
        recommendationTask?.cancel()
        recommendationTask = nil
        recommendationGeneration += 1
        isAnalyzingRecommendation = false
        modelRecommendation = nil
        fileScanGeneration += 1
        let generation = fileScanGeneration
        let selectedMode = mode
        let excludedOutputSubtrees = selectedOutputDirectory.map { [$0] } ?? []
        let directoryNames = scannableDirectories.map(\.lastPathComponent)
        isScanningFiles = true
        fileScanDetail = scannableDirectories.count == 1
            ? "正在扫描 \(directoryNames[0])…"
            : "正在扫描 \(scannableDirectories.count) 个文件夹…"

        let discoveryTask = Task.detached(priority: .utility) {
            try MediaFileDiscovery.discover(
                in: scannableDirectories,
                mode: selectedMode,
                excludingSubtrees: excludedOutputSubtrees
            )
        }
        fileScanTask = Task { [weak self] in
            do {
                let result = try await withTaskCancellationHandler {
                    try await discoveryTask.value
                } onCancel: {
                    discoveryTask.cancel()
                }
                guard let self,
                      !Task.isCancelled,
                      generation == self.fileScanGeneration,
                      selectedMode == self.mode,
                      selectedOutputDirectory == self.options.outputDirectory?.standardizedFileURL else { return }

                var existing = Set(self.selectedFiles.map(\.standardizedFileURL))
                let filesToAdd = result.files.filter { existing.insert($0.standardizedFileURL).inserted }
                let addedCount = filesToAdd.count
                if !filesToAdd.isEmpty {
                    self.selectedFiles.append(contentsOf: filesToAdd)
                    self.folderDiscoveredInputPaths.formUnion(
                        filesToAdd.map { $0.standardizedFileURL.path }
                    )
                }
                self.isScanningFiles = false
                self.fileScanTask = nil
                let skippedSuffix = result.skippedEntryCount > 0
                    ? "，跳过 \(result.skippedEntryCount) 个非普通或不可读项目"
                    : ""
                let blockedSuffix = blockedDirectoryCount > 0
                    ? "，另阻止回扫 \(blockedDirectoryCount) 个输出目录内文件夹"
                    : ""
                self.fileScanDetail = "已检查 \(result.examinedEntryCount) 项，新增 \(addedCount) 个素材\(skippedSuffix)\(blockedSuffix)"
                if !self.selectedFiles.isEmpty {
                    self.refreshModelRecommendation()
                } else {
                    self.alertMessage = "所选文件夹中没有找到当前任务支持的素材。"
                }
            } catch is CancellationError {
                guard let self, generation == self.fileScanGeneration else { return }
                self.isScanningFiles = false
                self.fileScanTask = nil
                self.fileScanDetail = "文件夹扫描已取消"
                if !self.selectedFiles.isEmpty { self.refreshModelRecommendation() }
            } catch {
                guard let self, generation == self.fileScanGeneration else { return }
                self.isScanningFiles = false
                self.fileScanTask = nil
                self.fileScanDetail = "文件夹扫描失败"
                self.alertMessage = "无法扫描素材文件夹：\(error.localizedDescription)"
                if !self.selectedFiles.isEmpty { self.refreshModelRecommendation() }
            }
        }
    }

    private func cancelFileScan(resetStatus: Bool) {
        guard fileScanTask != nil || isScanningFiles else {
            if resetStatus { fileScanDetail = "" }
            return
        }
        fileScanGeneration += 1
        fileScanTask?.cancel()
        fileScanTask = nil
        isScanningFiles = false
        fileScanDetail = resetStatus ? "" : "文件夹扫描已取消"
    }

    private func applyChangedOutputDirectoryBoundary() {
        let interruptedScan = fileScanTask != nil || isScanningFiles
        if interruptedScan { cancelFileScan(resetStatus: true) }

        var removedCount = 0
        if let outputDirectory = options.outputDirectory?.standardizedFileURL {
            let filtered = MediaFileDiscovery.excludingDiscoveredInputs(
                selectedFiles,
                discoveredPaths: folderDiscoveredInputPaths,
                excludedSubtrees: [outputDirectory]
            )
            selectedFiles = filtered.kept
            removedCount = filtered.removed.count
            folderDiscoveredInputPaths.subtract(
                filtered.removed.map { $0.standardizedFileURL.path }
            )
        }
        retainFolderDiscoveryMarkersForCurrentQueue()

        guard interruptedScan || removedCount > 0 else { return }
        closePreview()
        refreshModelRecommendation()
        var notices: [String] = []
        if interruptedScan {
            notices.append("输出目录已改变，正在进行的文件夹扫描已取消；请重新扫描以应用新边界。")
        }
        if removedCount > 0 {
            notices.append("已从队列移除位于新输出目录内的 \(removedCount) 个扫描素材，避免再次处理软件输出。手动选择的文件不受影响。")
        }
        fileScanDetail = notices.joined(separator: " ")
        alertMessage = notices.joined(separator: "\n\n")
    }

    private func retainFolderDiscoveryMarkersForCurrentQueue() {
        let currentPaths = Set(selectedFiles.map { $0.standardizedFileURL.path })
        folderDiscoveredInputPaths.formIntersection(currentPaths)
    }

    private func refreshModelRecommendation() {
        recommendationTask?.cancel()
        recommendationTask = nil
        recommendationGeneration += 1
        let generation = recommendationGeneration
        recommendationDismissed = false
        recommendationWasApplied = false
        previousModelBeforeRecommendation = nil

        guard !isTaskConfigurationFrozen else {
            isAnalyzingRecommendation = false
            modelRecommendation = nil
            return
        }

        guard mode.performsUpscale,
              !options.usesGenerativeImageEngine(for: mode),
              !selectedFiles.isEmpty else {
            isAnalyzingRecommendation = false
            modelRecommendation = nil
            return
        }

        isAnalyzingRecommendation = true
        modelRecommendation = nil
        let inputs = Array(selectedFiles.prefix(3))
        let expectsImages = mode.expectsImages
        recommendationTask = Task { [weak self] in
            let decision = await VisualContentAnalyzer.analyze(
                urls: inputs,
                expectsImages: expectsImages,
                sampleLimit: 3
            )
            guard let self, !Task.isCancelled, generation == self.recommendationGeneration else { return }
            self.modelRecommendation = decision
            self.isAnalyzingRecommendation = false
            self.recommendationTask = nil
        }
    }

    private func diagnosticReport(disclosure: DiagnosticDisclosure = .redacted) -> String {
        switch disclosure {
        case .redacted:
            return DiagnosticPrivacy.redactedReport(from: redactedDiagnosticSnapshot())
        case .full:
            return fullDiagnosticReport()
        }
    }

    private func redactedDiagnosticSnapshot() -> RedactedDiagnosticSnapshot {
        let processInfo = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        let recoveryWarnings = [
            recoveryPersistenceWarning,
            recoveryRecordCleanupWarning,
            recoveryWorkDirectoryWarning,
        ].compactMap { $0 }.count
        var diagnosticFailures = failedItems.map(\.message)
        if let terminalDiagnosticFailure, diagnosticFailures.isEmpty {
            diagnosticFailures.append(terminalDiagnosticFailure)
        }
        let inputSummary = lastAttemptedDiagnosticInputs
            ?? DiagnosticPrivacy.summarizeInputs(selectedFiles)
        return DiagnosticPrivacy.makeSnapshot(
            applicationVersion: version,
            applicationBuild: build,
            operatingSystem: processInfo.operatingSystemVersionString,
            mode: mode,
            options: options,
            isProcessing: isProcessing,
            isScanning: isScanningFiles,
            inputSummary: inputSummary,
            completedOutputCount: completedOutputs.count,
            failureMessages: diagnosticFailures,
            toolStatus: toolStatus,
            bundleResourceURL: Bundle.main.resourceURL,
            interruptedRemainingCount: interruptedSession?.remainingInputs.count ?? 0,
            interruptedCompletedCount: interruptedSession?.completedOutputs.count ?? 0,
            recoveryWarningCount: recoveryWarnings,
            logLineCount: logLines.count
        )
    }

    private func fullDiagnosticReport() -> String {
        let processInfo = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        let optionsText: String
        if let data = try? JSONEncoder.pretty.encode(options), let text = String(data: data, encoding: .utf8) {
            optionsText = text
        } else {
            optionsText = "无法序列化设置"
        }
        let files = selectedFiles.map { url -> String in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return "- \(url.path)（\(values?.fileSize ?? 0) bytes）"
        }.joined(separator: "\n")
        let outputs = completedOutputs.map { "- \($0.path)" }.joined(separator: "\n")
        let failures = failedItems.map { "- \($0.input.path)\n  \($0.message)" }.joined(separator: "\n")

        return """
        JiGuang Vision Mac 完整诊断报告
        ========================================
        隐私级别：完整（用户已明确确认）
        隐私说明：包含文件名、绝对路径、工具命令与原始日志；仅与可信支持人员分享。
        生成时间：\(ISO8601DateFormatter().string(from: Date()))
        应用版本：\(version) (\(build))
        macOS：\(processInfo.operatingSystemVersionString)
        CPU 核心：\(processInfo.processorCount)
        内存：\(String(format: "%.1f GB", Double(processInfo.physicalMemory) / 1_000_000_000))

        当前任务：\(mode.title)
        是否处理中：\(isProcessing ? "是" : "否")
        是否扫描文件夹：\(isScanningFiles ? "是（\(fileScanDetail)）" : "否")
        当前阶段：\(stage)
        阶段详情：\(stageDetail)
        素材建议：\(modelRecommendation.map { "\($0.family.title) / \($0.recommendedModel.title) / \($0.confidenceTitle)" } ?? "未生成")
        待恢复任务：\(interruptedSession.map { "待处理 \($0.remainingInputs.count) 个 / 已完成 \($0.completedOutputs.count) 个" } ?? "无")
        恢复记录警告：\(recoveryWarning ?? "无")

        处理设置
        ----------------------------------------
        \(optionsText)

        工具链
        ----------------------------------------
        FFmpeg：\(toolStatus.ffmpeg?.path ?? "缺少")
        FFprobe：\(toolStatus.ffprobe?.path ?? "缺少")
        Real-ESRGAN：\(toolStatus.realESRGAN?.path ?? "缺少")
        Real-ESRGAN 模型：\(toolStatus.realESRGANModels?.path ?? "缺少")
        RIFE：\(toolStatus.rife?.path ?? "缺少")
        RIFE 模型：\(toolStatus.rifeModel?.path ?? "缺少")
        VOSR Core ML：\(toolStatus.generativeModels?.path ?? "缺少（可选模型包）")

        输入文件
        ----------------------------------------
        \(files.isEmpty ? "无" : files)

        成功输出
        ----------------------------------------
        \(outputs.isEmpty ? "无" : outputs)

        批量失败项
        ----------------------------------------
        \(failures.isEmpty ? "无" : failures)

        处理日志
        ----------------------------------------
        \(logLines.isEmpty ? "无" : logLines.joined(separator: "\n"))
        """
    }

    private static func fileTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
