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
            swapSelectedQueue(from: oldValue, to: mode)
            closePreview()
            saveSettings()
            refreshModelRecommendation()
            refreshVideoUpscaleEstimate()
        }
    }
    @Published private(set) var selectedFiles: [URL] = [] {
        didSet {
            reconcileBrowsingSelection(previousFiles: oldValue)
            if selectedFiles != oldValue { refreshVideoUpscaleEstimate() }
        }
    }
    @Published private(set) var browsingURL: URL? {
        didSet {
            guard browsingURL != oldValue else { return }
            isLoadingWorkspacePreview = false
            workspacePreviewInput = nil
            workspacePreviewSourceRevision = nil
            unavailableWorkspacePreviewInput = nil
        }
    }
    @Published private(set) var isLoadingWorkspacePreview = false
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
            if oldValue.model != options.model || oldValue.scale != options.scale || oldValue.useTTA != options.useTTA {
                refreshVideoUpscaleEstimate()
            }
            saveSettings()
        }
    }
    @Published var toolStatus = ToolLocator.discover()
    @Published var isProcessing = false {
        didSet {
            // A finished run may have recorded this Mac's speed.
            if oldValue && !isProcessing { refreshVideoUpscaleEstimate() }
        }
    }
    @Published var videoUpscaleEstimate: VideoUpscaleEstimateSummary?
    var videoWorkloadTask: Task<Void, Never>?
    var videoWorkloads: [URL: VideoWorkload] = [:]
    let aiCalibration: AIUpscaleCalibrationStore
    @Published var progress = 0.0
    @Published var stage = "等待开始"
    @Published var stageDetail = ""
    @Published var logLines: [String] = []
    @Published var completedOutputs: [URL] = []
    @Published private(set) var failedItems: [BatchProcessingFailure] = []
    /// Messages waiting to be read, oldest first; the first is on screen.
    /// Changed through `alertMessage` and `dismissAlert(_:)`.
    @Published var pendingAlerts: [QueuedAlert] = []
    @Published private(set) var modelRecommendation: ModelRecommendationDecision?
    @Published private(set) var isAnalyzingRecommendation = false
    @Published private(set) var isScanningFiles = false
    @Published private(set) var fileScanDetail = ""
    @Published private(set) var recommendationWasApplied = false
    @Published var previewComparison: PreviewComparison?
    @Published var enginePreviewComparison: EnginePreviewComparison?
    @Published var isGeneratingPreview = false
    @Published var isEditingImageProtection = false
    @Published var previewStage = ""
    @Published var isCancellingPreview = false
    var previewGeneration = 0
    @Published var isInstallingGenerativeModels = false
    @Published var isCancellingGenerativeModelInstall = false
    @Published var modelInstallProgress = 0.0
    @Published var modelInstallStage = ""
    @Published var modelInstallDetail = ""
    @Published private(set) var interruptedSession: PendingProcessingSession?
    @Published private(set) var recoveryPersistenceWarning: String?
    @Published private(set) var recoveryRecordCleanupWarning: String?
    @Published private(set) var recoveryWorkDirectoryWarning: String?
    @Published private(set) var continuationSavePending = false

    private let processor = MediaProcessor()
    let previewProcessor = MediaProcessor()
    let generativeModelInstaller = GenerativeModelInstaller()
    let generativeModelDestinationURL: URL
    private var processingTask: Task<Void, Never>?
    private var recommendationTask: Task<Void, Never>?
    private var fileScanTask: Task<Void, Never>?
    var previewTask: Task<Void, Never>?
    var modelInstallTask: Task<Void, Never>?
    var modelInstallGeneration = 0
    var modelInstallTerminationRequested = false
    var modelInstallRequiresAttention = false
    private var recommendationGeneration = 0
    private var recommendationSourceRevision: WorkspaceSourceRevision?
    private var workspacePreviewInput: URL?
    private var workspacePreviewSourceRevision: WorkspaceSourceRevision?
    private var unavailableWorkspacePreviewInput: URL?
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
    /// True while recovery files are cleaned or prepared off the main thread;
    /// Start and the recovery actions wait for it.
    @Published private(set) var isCleaningRecoveryArtifacts = false
    private var activeProgressMailbox: ProgressUpdateMailbox?
    private var isRevertingFrozenConfiguration = false
    private var folderDiscoveredInputPaths = Set<String>()
    private var parkedImageQueue = ParkedMediaQueue()
    private var parkedVideoQueue = ParkedMediaQueue()
    var terminalDiagnosticFailure: String?
    var lastAttemptedDiagnosticInputs: DiagnosticInputSummary?

    init(
        defaults: UserDefaults = .standard,
        processingSessionStore: @autoclosure () -> ProcessingSessionStore = ProcessingSessionStore()
    ) {
        let processInstanceLease = JiGuangInstanceLease.shared
        let uiSmokeTestRoot = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        // Native UI tests must never install into the user's real model store.
        generativeModelDestinationURL = uiSmokeTestRoot?
            .appendingPathComponent("Library/Application Support/JiGuang Vision Mac/models/vosr-coreml", isDirectory: true)
            ?? GenerativeModelInstaller.defaultDestinationURL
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
        // Isolated UI tests keep measured speeds in memory only.
        self.aiCalibration = AIUpscaleCalibrationStore(defaults: uiSmokeTestRoot == nil ? defaults : nil)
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
        // GUI regression for the alert queue; isolated test launches only.
        if uiSmokeTestRoot != nil, let queued = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_QUEUED_ALERTS"] {
            for message in queued.split(separator: "|") { alertMessage = String(message) }
        }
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
            !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels && !isScanningFiles &&
            interruptedSessionIsPrepared && !recoveryCleanupPending && !continuationSavePending && !isCleaningRecoveryArtifacts &&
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
        !isProcessing && !isCleaningRecoveryArtifacts && continuationSavePending && activeProcessingSession != nil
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
    var canRetryRecoveryCleanup: Bool { !isProcessing && !isCleaningRecoveryArtifacts && recoveryCleanupPending }

    private var isRetryingFailedQueue: Bool {
        guard !failedItems.isEmpty else { return false }
        return failedItems.map { $0.input.standardizedFileURL.path }
            == selectedFiles.map { $0.standardizedFileURL.path }
    }

    var showsModelRecommendation: Bool {
        !recommendationDismissed && (isAnalyzingRecommendation || modelRecommendation != nil)
    }

    var canGeneratePreview: Bool {
        mode == .imageUpscale && options.imageEngine == .faithful && !selectedFiles.isEmpty && !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels &&
            !isScanningFiles && !isAnalyzingRecommendation && !isLoadingWorkspacePreview && environmentReady
    }

    var canGenerateEnginePreview: Bool {
        mode == .imageUpscale && !selectedFiles.isEmpty && !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels &&
            !isScanningFiles && !isLoadingWorkspacePreview && toolStatus.imageReady && toolStatus.generativeImageReady
    }

    var hasPreviewComparison: Bool { previewComparison != nil || enginePreviewComparison != nil }

    func refreshTools() {
        toolStatus = ToolLocator.discover()
        refreshVideoUpscaleEstimate()
    }

    func openReleaseDownloads() {
        guard let url = URL(string: "https://github.com/JiGuangYa/jiguang-vision-mac/releases/latest") else { return }
        NSWorkspace.shared.open(url)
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
        guard !isProcessing, !isCleaningRecoveryArtifacts, let session = interruptedSession else { return }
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
        guard !isCleaningRecoveryArtifacts, let session = interruptedSession else { return }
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
        performRecoveryAction { await self.dismissInterruptedSession() }
    }

    /// Runs a user-initiated recovery action whose file work happens off the
    /// main thread. Start and the other recovery actions wait until it ends.
    private func performRecoveryAction(_ action: @escaping @MainActor () async -> Void) {
        guard !isCleaningRecoveryArtifacts else { return }
        isCleaningRecoveryArtifacts = true
        Task { @MainActor in
            await action()
            self.isCleaningRecoveryArtifacts = false
        }
    }

    /// Recovery-store work that may delete large work directories (video
    /// frames can take seconds) runs off the main thread. The store
    /// serializes its own file access.
    private func recoveryStoreWork<T: Sendable>(
        _ work: @escaping @Sendable (ProcessingSessionStore) throws -> T
    ) async throws -> T {
        let store = processingSessionStore
        return try await Task.detached(priority: .userInitiated) { try work(store) }.value
    }

    private func dismissInterruptedSession() async {
        guard let session = interruptedSession else { return }
        let discardingPreparedContinuation = hasPreparedSessionIdentity
        let retainedOutputCount = completedOutputs.count
        let cleanupFailures: [URL]
        do {
            cleanupFailures = try await recoveryStoreWork { try $0.clearSessionArtifacts(for: session) }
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
        guard !isAnalyzingRecommendation, !isLoadingWorkspacePreview, allowTaskConfigurationEditing(),
              let recommendation = modelRecommendation,
              options.model != recommendation.recommendedModel else { return }
        previousModelBeforeRecommendation = options.model
        isChangingModelFromRecommendation = true
        options.model = recommendation.recommendedModel
        isChangingModelFromRecommendation = false
        recommendationWasApplied = true
    }

    func undoModelRecommendation() {
        guard !isAnalyzingRecommendation, !isLoadingWorkspacePreview, allowTaskConfigurationEditing(),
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

    func start() {
        if isRetryingFailedQueue {
            retryFailed()
            return
        }
        let preserveRecoveredOutputs = preservesRecoveredOutputsOnNextStart
        let inputs = selectedFiles
        Task { @MainActor in
            if await self.beginProcessing(inputs: inputs, preservingCompletedOutputs: preserveRecoveredOutputs) {
                self.preservesRecoveredOutputsOnNextStart = false
            }
        }
    }

    var canRetryFailed: Bool {
        !isProcessing && !isScanningFiles && BatchProcessingFailure.retryableInputs(failedItems, for: mode) != nil
    }

    func retryFailed() {
        guard !isProcessing, !isScanningFiles, !failedItems.isEmpty else { return }
        guard let retryInputs = BatchProcessingFailure.retryableInputs(failedItems, for: mode) else {
            alertMessage = "失败项与当前任务类型不符。请切换回原来的\(mode.expectsImages ? "视频" : "图片")任务后再重试。"
            return
        }
        selectedFiles = retryInputs
        retainFolderDiscoveryMarkersForCurrentQueue()
        closePreview()
        refreshModelRecommendation()
        Task { @MainActor in await self.beginProcessing(inputs: retryInputs, preservingCompletedOutputs: true) }
    }

    @discardableResult
    private func beginProcessing(inputs: [URL], preservingCompletedOutputs: Bool) async -> Bool {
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
                isCleaningRecoveryArtifacts = true
                defer { isCleaningRecoveryArtifacts = false }
                let cleanupFailures = try await recoveryStoreWork { try $0.prepareSessionForResume(resumedSession) }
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
        let processingSessionIdentifier = activeProcessingSession!.identifier
        let recoveryStore = processingSessionStore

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
                    },
                    recoveryCheckpointHandler: { change in
                        // This synchronous append is the durable acknowledgement
                        // for a work-directory intent or committed output. Core
                        // does not create/clean the directory or return from the
                        // output commit boundary until this call succeeds.
                        try recoveryStore.append([change], to: processingSessionIdentifier)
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
                await self.finishActiveProcessingSession()
            } catch is CancellationError {
                self.drainProgressUpdates(from: progressMailbox)
                await self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.cancelled {
                self.drainProgressUpdates(from: progressMailbox)
                await self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.encoderFallbackDeclined {
                self.drainProgressUpdates(from: progressMailbox)
                self.appendLog("硬件视频编码不可用，用户取消了本次 CPU 编码回退")
                await self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.recoveryCheckpointFailed(let change, let detail) {
                self.drainProgressUpdates(from: progressMailbox)
                // A completed change means the output rename has already
                // linearized. Fold it into memory before rewriting the full
                // snapshot so retry can never process that input again.
                self.applyRecoveryCheckpointChange(change)
                let technicalDetail = ProcessorError.recoveryCheckpointFailed(
                    change: change,
                    detail: detail
                ).localizedDescription
                let safeSummary = DiagnosticPrivacy.safeFailureSummary(technicalDetail)
                self.terminalDiagnosticFailure = technicalDetail
                self.alertMessage = "\(safeSummary)\n\n已立即停止后续文件；完整技术信息已保留在折叠的处理日志中。"
                self.appendLog(technicalDetail)
                // Even when this was the final input, never enter the
                // remaining-is-empty cleanup branch until a full snapshot has
                // replaced the failed journal append. Otherwise a crash during
                // record cleanup could resurrect the just-committed input.
                if self.persistActiveProcessingSession(
                    failureContext: "恢复检查点写入失败，且无法改写包含已发布输出的完整续跑点"
                ) {
                    await self.applyInterruptedSessionState(
                        terminalStage: "处理已暂停",
                        failureDetail: safeSummary
                    )
                } else {
                    self.restoredSessionPendingTakeover = nil
                    self.preservesRecoveredOutputsOnNextStart = false
                    self.continuationSavePending = true
                    let completedCount = self.completedOutputs.count
                    let remainingCount = self.activeProcessingSession?.remainingInputs.count ?? 0
                    self.stage = "续跑点尚未保存"
                    self.stageDetail = "已完成 \(completedCount) 个，仍有 \(remainingCount) 个；请重试保存后再继续"
                    if !self.preservesSessionForTermination { self.announceTerminalState() }
                }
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
                await self.applyInterruptedSessionState(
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
    ) async {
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
            await finishActiveProcessingSession()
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
        performRecoveryAction { await self.applyInterruptedSessionState(terminalStage: "任务已暂停") }
    }

    /// Every configuration mutator passes through here, so controls outside
    /// the disabled settings form (such as the recommendation panel) cannot
    /// change the saved options while a run uses an earlier snapshot.
    func allowTaskConfigurationEditing() -> Bool {
        guard !isProcessing else {
            alertMessage = "任务正在处理，处理设置已锁定。请等待完成或先取消任务。"
            return false
        }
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
                await finishActiveProcessingSession()
            } else {
                await applyInterruptedSessionState(terminalStage: "任务已暂停")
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
        performRecoveryAction { await self.retryRecoveryCleanupNow() }
    }

    private func retryRecoveryCleanupNow() async {
        guard let activeProcessingSession else {
            let message = "无法确认残留恢复记录的任务所有者，未执行无主清理；请重启应用重新读取记录。"
            recoveryRecordCleanupWarning = message
            alertMessage = message
            appendLog("[任务恢复] \(message)")
            return
        }
        do {
            let cleanupFailures = try await recoveryStoreWork { try $0.clearSessionArtifacts(for: activeProcessingSession) }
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

    private func drainProgressUpdates(from mailbox: ProgressUpdateMailbox) {
        receive(mailbox.drain())
    }

    private func receive(_ updates: [ProgressUpdate]) {
        guard !updates.isEmpty else { return }
        var newLogEntries: [String] = []

        for update in updates {
            switch update.kind {
            case .stage:
                if let sample = update.aiCostSample { aiCalibration.record(sample) }
                if update.fraction > 0 { progress = max(progress, update.fraction) }
                stage = update.stage
                if !update.detail.isEmpty { stageDetail = update.detail }
            case .log:
                newLogEntries.append("[\(update.stage)] \(update.detail)")
            case .completedFile:
                newLogEntries.append("[完成] \(update.detail)")
                if let input = update.input {
                    applyRecoveryCheckpointChange(.completed(
                        input: input,
                        output: URL(fileURLWithPath: update.detail)
                    ))
                }
            case .failedFile:
                newLogEntries.append("[失败] \(update.detail)")
            case .workingDirectory:
                applyRecoveryCheckpointChange(.workDirectory(
                    URL(fileURLWithPath: update.detail)
                ))
            }
        }
        appendLogs(newLogEntries)
        if recoverySnapshotNeedsRewrite {
            _ = persistActiveProcessingSession(
                failureContext: "无法更新任务恢复记录；当前任务仍在运行，请勿强制退出"
            )
        }
    }

    /// Mirrors a checkpoint that is already durable, or preserves a change
    /// carried by `recoveryCheckpointFailed` so the full-snapshot fallback can
    /// safely take over. This method never performs I/O itself.
    private func applyRecoveryCheckpointChange(_ change: ProcessingSessionChange) {
        switch change {
        case .completed(let input, let output):
            let normalizedOutput = output.standardizedFileURL
            if FileManager.default.fileExists(atPath: normalizedOutput.path),
               completedOutputPaths.insert(normalizedOutput.path).inserted {
                completedOutputs.append(normalizedOutput)
            }
            activeProcessingSession?.markCompleted(
                input: input,
                output: normalizedOutput
            )
        case .workDirectory(let directory):
            activeProcessingSession?.registerWorkDirectory(directory)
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

    private func finishActiveProcessingSession() async {
        guard !preservesSessionForTermination else { return }
        guard let activeProcessingSession else { return }
        do {
            let cleanupFailures = try await recoveryStoreWork { try $0.clearSessionArtifacts(for: activeProcessingSession) }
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
            text.split(whereSeparator: { $0.isNewline }).map(String.init)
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

    private func swapSelectedQueue(from oldMode: TaskMode, to newMode: TaskMode) {
        guard oldMode.expectsImages != newMode.expectsImages else {
            selectedFiles.removeAll { !SupportedMedia.accepts($0, for: newMode) }
            retainFolderDiscoveryMarkersForCurrentQueue()
            return
        }

        let outgoing = ParkedMediaQueue(
            files: selectedFiles,
            folderDiscoveredInputPaths: folderDiscoveredInputPaths,
            browsingURL: browsingURL
        )
        let incoming: ParkedMediaQueue
        if oldMode.expectsImages {
            parkedImageQueue = outgoing
            incoming = parkedVideoQueue
        } else {
            parkedVideoQueue = outgoing
            incoming = parkedImageQueue
        }

        selectedFiles = incoming.files.filter { SupportedMedia.accepts($0, for: newMode) }
        // Each media family has its own browsing cursor. An index in the
        // outgoing queue does not identify the user's choice in this queue.
        browsingURL = incoming.browsingURL.flatMap { selectedFiles.contains($0) ? $0 : nil }
            ?? selectedFiles.first
        let selectedPaths = Set(selectedFiles.map { $0.standardizedFileURL.path })
        folderDiscoveredInputPaths = incoming.folderDiscoveredInputPaths.intersection(selectedPaths)
    }

    func selectBrowsingFile(_ url: URL) {
        guard selectedFiles.contains(url), browsingURL != url, !isGeneratingPreview else { return }
        browsingURL = url
        refreshModelRecommendation()
    }

    private func reconcileBrowsingSelection(previousFiles: [URL]) {
        guard browsingURL == nil || !selectedFiles.contains(browsingURL!) else { return }
        let index = browsingURL.flatMap { previousFiles.firstIndex(of: $0) } ?? 0
        browsingURL = selectedFiles.isEmpty ? nil : selectedFiles[min(index, selectedFiles.count - 1)]
        refreshModelRecommendation()
    }

    func workspacePreviewDidStart(_ input: URL) {
        guard browsingURL == input else { return }
        if workspacePreviewInput != input { workspacePreviewSourceRevision = nil }
        workspacePreviewInput = input
        unavailableWorkspacePreviewInput = nil
        isLoadingWorkspacePreview = true
    }

    func workspacePreviewDidFinish(_ input: URL, media: WorkspaceMedia?) {
        guard browsingURL == input, workspacePreviewInput == input else { return }
        isLoadingWorkspacePreview = false
        workspacePreviewSourceRevision = media?.sourceRevision
        guard let media else {
            unavailableWorkspacePreviewInput = input
            invalidateModelRecommendation()
            return
        }
        // An unchanged reload is display-only: keep dismissal and undo state.
        if !isAnalyzingRecommendation, recommendationSourceRevision != media.sourceRevision {
            refreshModelRecommendation()
        }
    }

    private func invalidateModelRecommendation() {
        recommendationTask?.cancel()
        recommendationTask = nil
        recommendationGeneration += 1
        recommendationSourceRevision = nil
        modelRecommendation = nil
        isAnalyzingRecommendation = false
        recommendationDismissed = false
        recommendationWasApplied = false
        previousModelBeforeRecommendation = nil
    }

    private func refreshModelRecommendation() {
        invalidateModelRecommendation()
        let generation = recommendationGeneration

        guard !isTaskConfigurationFrozen, !isProcessing else {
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
        guard let input = browsingURL ?? selectedFiles.first else { isAnalyzingRecommendation = false; return }
        let expectsImages = mode.expectsImages
        recommendationTask = Task { [weak self] in
            var result = await WorkspaceRecommendationService.shared.analyze(input, expectsImages: expectsImages)
            guard let self, !Task.isCancelled, generation == self.recommendationGeneration else { return }
            // If newer decoded pixels won a race with an older analysis,
            // retry once only when those pixels still match the actual file.
            // Never loop trying to match an already-outdated canvas.
            if let loaded = self.workspacePreviewSourceRevision, self.workspacePreviewInput == input,
               !self.isLoadingWorkspacePreview, result?.sourceRevision != loaded,
               await WorkspaceSourceRevision.read(input) == loaded {
                result = await WorkspaceRecommendationService.shared.analyze(input, expectsImages: expectsImages)
            }
            guard !Task.isCancelled, generation == self.recommendationGeneration else { return }
            let matchesCanvas = self.isLoadingWorkspacePreview || self.workspacePreviewInput != input ||
                self.workspacePreviewSourceRevision == nil || self.workspacePreviewSourceRevision == result?.sourceRevision
            if self.unavailableWorkspacePreviewInput != input, matchesCanvas {
                self.recommendationSourceRevision = result?.sourceRevision
                self.modelRecommendation = result?.decision
            }
            self.isAnalyzingRecommendation = false
            self.recommendationTask = nil
        }
    }

}

private struct ParkedMediaQueue {
    var files: [URL] = []
    var folderDiscoveredInputPaths = Set<String>()
    var browsingURL: URL?
}
