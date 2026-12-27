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
               (isTaskConfigurationFrozen || isProcessing) {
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
            markPresetModifiedIfNeeded()
            refreshModelRecommendation()
            refreshVideoUpscaleEstimate()
        }
    }
    @Published var selectedFiles: [URL] = [] {
        didSet {
            let previousPaths = Set(oldValue)
            if selectedFiles.contains(where: { !previousPaths.contains($0) }) { showsImageResults = false }
            reconcileBrowsingSelection(previousFiles: oldValue)
            if selectedFiles != oldValue { refreshVideoUpscaleEstimate() }
        }
    }
    @Published var browsingURL: URL? {
        didSet {
            guard browsingURL != oldValue else { return }
            isLoadingWorkspacePreview = false
            browsingVideoTime = 0
            browsingVideoDuration = nil
            workspacePreviewInput = nil
            workspacePreviewSourceRevision = nil
            unavailableWorkspacePreviewInput = nil
        }
    }
    @Published var isLoadingWorkspacePreview = false
    /// Length of the browsed video once its preview is loaded.
    @Published var browsingVideoDuration: Double?
    /// The moment the canvas shows. Only read when a button uses it, so
    /// moving along the timeline does not redraw the window.
    var browsingVideoTime = 0.0
    @Published var options: ProcessingOptions {
        didSet {
            if !isRevertingFrozenConfiguration,
               !isProcessing && !isTaskConfigurationFrozen,
               options.customModelName != nil,
               options.scale == 1,
               customModels.first(where: { $0.name == options.customModelName })?.nativeScale != 1 {
                // Assigning here does not run this observer again, so go on:
                // the change still has to be saved and shown.
                options.scale = 2
            }
            if !isRevertingFrozenConfiguration,
               options != oldValue,
               (isTaskConfigurationFrozen || isProcessing) {
                isRevertingFrozenConfiguration = true
                options = oldValue
                isRevertingFrozenConfiguration = false
                alertMessage = "已暂停任务的处理设置已锁定。请直接继续，或先放弃剩余任务。"
                return
            }
            if (oldValue.model != options.model || oldValue.customModelName != options.customModelName) && !isChangingModelFromRecommendation {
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
            if oldValue.model != options.model || oldValue.customModelName != options.customModelName || oldValue.scale != options.scale || oldValue.useTTA != options.useTTA
                || oldValue.videoRangeSelections != options.videoRangeSelections {
                refreshVideoUpscaleEstimate()
            }
            saveSettings()
            markPresetModifiedIfNeeded()
        }
    }
    @Published var toolStatus: ToolchainStatus
    @Published var isProcessing = false {
        didSet {
            // A finished run may have recorded this Mac's speed.
            if oldValue && !isProcessing { refreshVideoUpscaleEstimate() }
        }
    }
    @Published var isPaused = false
    /// Chosen during a batch and valid for that batch only.
    @Published var completionAction: CompletionAction = .none
    /// The action whose countdown is running.
    @Published var pendingCompletionAction: CompletionAction = .none
    @Published var completionActionRemainingSeconds: Int = 0
    var completionActionTask: Task<Void, Never>?
    var completionActionEnvironmentIsIdle: (@MainActor () -> Bool) = { true }
    var completionActionExecutor: (@MainActor (CompletionAction) -> Void) = { action in
        switch action {
        case .none: break
        case .sleep:
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["sleepnow"]
            try? process.run()
        case .quit:
            NSApplication.shared.terminate(nil)
        }
    }
    @Published var videoUpscaleEstimate: VideoUpscaleEstimateSummary?
    var videoWorkloadTask: Task<Void, Never>?
    var videoWorkloads: [URL: VideoWorkload] = [:]
    let aiCalibration: AIUpscaleCalibrationStore
    let completionNotifier = CompletionNotifier()
    var completionCounts = CompletionBadge(total: 0)
    let live = LiveProgress()
    @Published var imageResults: [ImageResult] = []
    @Published var showsImageResults = false
    @Published var selectedImageResultID: UUID?
    var wallpaperSetter = WallpaperSetter()
    @Published var selectedCompletedOutput: URL?
    @Published var completedOutputs: [URL] = [] {
        didSet {
            if let selectedCompletedOutput, !completedOutputs.contains(selectedCompletedOutput) {
                self.selectedCompletedOutput = nil
            }
        }
    }
    @Published var failedItems: [BatchProcessingFailure] = []
    /// Messages waiting to be read, oldest first; the first is on screen.
    /// Changed through `alertMessage` and `dismissAlert(_:)`.
    @Published var pendingAlerts: [QueuedAlert] = []
    @Published var modelRecommendation: ModelRecommendationDecision?
    @Published var isAnalyzingRecommendation = false
    @Published var isScanningFiles = false
    @Published var fileScanDetail = ""
    @Published var recommendationWasApplied = false
    @Published var previewComparison: PreviewComparison?
    @Published var enginePreviewComparison: EnginePreviewComparison?
    @Published var isGeneratingPreview = false
    @Published var isEditingImageProtection = false
    @Published var isCancellingPreview = false
    var previewGeneration = 0
    @Published var customModels: [CustomModelRecord] = []
    @Published var isManagingCustomModels = false
    @Published var isImportingCustomModels = false
    @Published var customModelImportProgress = 0.0
    @Published var customModelImportDetail = ""
    var customModelImportTask: Task<Void, Never>?
    @Published var isInstallingGenerativeModels = false
    @Published var isCancellingGenerativeModelInstall = false
    @Published var modelInstallProgress = 0.0
    @Published var modelInstallStage = ""
    @Published var modelInstallDetail = ""
    @Published var interruptedSession: PendingProcessingSession?
    @Published var videoSegmentRecoverySummary: String?
    @Published var takeoverPreflightFailed = false
    @Published var recoveryPersistenceWarning: String?
    @Published var recoveryRecordCleanupWarning: String?
    @Published var recoveryWorkDirectoryWarning: String?
    @Published var continuationSavePending = false

    let processor = MediaProcessor()
    let previewProcessor = MediaProcessor()
    let generativeModelInstaller = GenerativeModelInstaller()
    let generativeModelDestinationURL: URL
    let dialogs: AppDialogPresenting
    var processingTask: Task<Void, Never>?
    var recommendationTask: Task<Void, Never>?
    var fileScanTask: Task<Void, Never>?
    var previewTask: Task<Void, Never>?
    var modelInstallTask: Task<Void, Never>?
    var modelInstallGeneration = 0
    var modelInstallTerminationRequested = false
    var modelInstallRequiresAttention = false
    var recommendationGeneration = 0
    var recommendationSourceRevision: WorkspaceSourceRevision?
    @Published var workspacePreviewPixelSize: CGSize?
    var workspacePreviewInput: URL?
    var workspacePreviewSourceRevision: WorkspaceSourceRevision?
    var unavailableWorkspacePreviewInput: URL?
    var fileScanGeneration = 0
    var previousModelBeforeRecommendation: UpscaleModel?
    var isChangingModelFromRecommendation = false
    var recommendationDismissed = false
    let settingsStore: AppSettingsStore?
    let presetStore: ProcessingPresetStore
    @Published var availablePresets: [ProcessingPreset] = []
    var presetLoadIssue: String?
    var presetLoadIssueReported = false
    @Published var selectedPresetID: UUID?
    @Published var presetIsModified = false
    var presetUndoSnapshot: (mode: TaskMode, options: ProcessingOptions, selectedPresetID: UUID?)?
    var isApplyingPreset = false
    let processingSessionStore: ProcessingSessionStore
    let processInstanceLease: ProcessLifetimeLease
    var activeProcessingSession: PendingProcessingSession?
    var runningQueue: RunningQueue?
    /// Mirrors `runningQueue.activeInputs` for the queue rows.
    @Published var startedInputs: [URL] = []
    var restoredSessionPendingTakeover: PendingProcessingSession?
    var completedOutputPaths = Set<String>()
    /// Shown among the finished files but not part of any batch.
    var sampleOutputs = Set<URL>()
    var processingActivity: NSObjectProtocol?
    var preservesSessionForTermination = false
    var preservesRecoveredOutputsOnNextStart = false
    var softwareEncoderFallbackDecision: Bool?
    var recoverySnapshotNeedsRewrite = false
    var recoveryCleanupPending = false
    /// True while recovery files are cleaned or prepared off the main thread;
    /// Start and the recovery actions wait for it.
    @Published var isCleaningRecoveryArtifacts = false
    var activeProgressMailbox: ProgressUpdateMailbox?
    var isRevertingFrozenConfiguration = false
    var folderDiscoveredInputPaths = Set<String>()
    var pastedImageFiles: [String: URL] = [:]
    var parkedQueues = ParkedMediaQueues()
    var folderRoots: [URL] = []
    var activeRetryPlan: FailedRetryPlan?
    var terminalDiagnosticFailure: String?
    var lastAttemptedDiagnosticInputs: DiagnosticInputSummary?

    init(
        defaults: UserDefaults = .standard,
        dialogs: AppDialogPresenting = AppKitDialogs(),
        processingSessionStore: @autoclosure () -> ProcessingSessionStore = ProcessingSessionStore()
    ) {
        self.dialogs = dialogs
        let processInstanceLease = JiGuangInstanceLease.shared
        self.toolStatus = ToolLocator.discover()
        self.customModels = (try? CustomModelStore().list()) ?? []
        let uiSmokeTestRoot = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        // Native UI tests must never install into the user's real model store.
        generativeModelDestinationURL = uiSmokeTestRoot?
            .appendingPathComponent("Library/Application Support/JiGuang Vision Mac/models/vosr-coreml", isDirectory: true)
            ?? GenerativeModelInstaller.defaultDestinationURL
        let settingsStore = uiSmokeTestRoot == nil ? AppSettingsStore(defaults: defaults) : nil
        let presetDirectory = uiSmokeTestRoot?
            .appendingPathComponent("Library/Application Support/JiGuang Vision Mac", isDirectory: true)
            .appendingPathComponent("presets.json")
        let presetStore = ProcessingPresetStore(fileURL: presetDirectory)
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
        self.presetStore = presetStore
        let presetLoadReport = presetStore.loadReport()
        self.availablePresets = presetLoadReport.presets
        self.presetLoadIssue = presetLoadReport.issue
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
        WorkspaceMediaLoader.locateFFmpeg = { ToolLocator.discover().ffmpeg }
        WorkspaceMediaLoader.shared.onMemoryPressure = {
            Task { await ComparisonImagePipeline.shared.purge() }
        }
        // GUI regression for the alert queue; isolated test launches only.
        if uiSmokeTestRoot != nil, let queued = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_QUEUED_ALERTS"] {
            for message in queued.split(separator: "|") { alertMessage = String(message) }
        }
        switch activeProcessingSessionStore.loadForLaunch() {
        case .noSession:
            break
        case .session(let session):
            interruptedSession = session
            videoSegmentRecoverySummary = readVideoSegmentRecoverySummary(for: session)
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
        if let presetLoadIssue, !presetLoadIssueReported {
            alertMessage = presetLoadIssue
            presetLoadIssueReported = true
        }
        selectMatchingPreset()
    }

    @Published var isWaitingForTermination = false

    /// Shared by the quit path and the updater: no prompt or asynchronous cleanup.
    var canRestartForUpdate: Bool {
        processInstanceLease.isHeld && !isWaitingForTermination && !isProcessing && !isGeneratingPreview
            && !isInstallingGenerativeModels && !isScanningFiles && !isCleaningRecoveryArtifacts
            && !continuationSavePending && !recoveryCleanupPending && completionActionRemainingSeconds == 0
    }

    var canStart: Bool {
        isReadyForProcessing && options.validationIssue(for: mode, inputs: selectedFiles) == nil
    }

    // A retry validates only its actual inputs. The other start gates are shared.
    var isReadyForProcessing: Bool {
        let interruptedSessionIsPrepared = interruptedSession == nil || isTaskConfigurationLocked
        return processInstanceLease.isHeld &&
            !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels && !isScanningFiles &&
            interruptedSessionIsPrepared && !recoveryCleanupPending && !continuationSavePending && !isCleaningRecoveryArtifacts &&
            !selectedFiles.isEmpty && toolStatus.isReady(for: mode, options: options)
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

    var hasPreparedSessionIdentity: Bool {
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
            return "仅重试失败 \(selectedFiles.count) 项"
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

    var isRetryingFailedQueue: Bool {
        retryPlan?.coversQueue == true
    }

    var showsModelRecommendation: Bool {
        !recommendationDismissed && (isAnalyzingRecommendation || modelRecommendation != nil)
    }

    var canGeneratePreview: Bool {
        mode == .imageUpscale && options.imageEngine == .faithful && !selectedFiles.isEmpty && !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels &&
            !isScanningFiles && !isAnalyzingRecommendation && !isLoadingWorkspacePreview && environmentReady
    }

    var canGenerateEnginePreview: Bool {
        mode == .imageUpscale && options.imageOutputSizing == .scale && !selectedFiles.isEmpty && !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels &&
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

    func chooseOutputDirectory() {
        guard allowTaskConfigurationEditing() else { return }
        let directory = dialogs.chooseItems(AppOpenPanel(
            title: "选择输出目录", prompt: "选择", canChooseFiles: false, canChooseDirectories: true, canCreateDirectories: true
        )).first
        if let directory { options.outputDirectory = directory }
    }

    func useDefaultOutputDirectory() {
        guard allowTaskConfigurationEditing() else { return }
        options.outputDirectory = nil
    }

    func restoreDefaultSettings() {
        guard !isProcessing, allowTaskConfigurationEditing() else { return }
        options = ProcessingOptions()
        selectedPresetID = nil
        presetIsModified = false
        presetUndoSnapshot = nil
        settingsStore?.reset()
        saveSettings()
    }

    func saveSettings() {
        // A range from an earlier launch would quietly shorten the video when
        // the same file is opened again.
        var saved = options
        saved.videoRangeSelections = []
        settingsStore?.save(SavedAppSettings(mode: mode, options: saved))
    }
}
