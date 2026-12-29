import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

@MainActor
final class AppModel: ObservableObject {
    @Published var mode: TaskMode {
        didSet {
            guard mode != oldValue, !isRevertingFrozenConfiguration else { return }
            if isTaskConfigurationFrozen || isProcessing {
                isRevertingFrozenConfiguration = true
                mode = oldValue
                isRevertingFrozenConfiguration = false
                alertMessage = "已暂停任务的处理方式已锁定。请直接继续，或先放弃剩余任务。"
                return
            }
            cachedOptionsValid = nil
            cancelFileScan(resetStatus: true)
            swapSelectedQueue(from: oldValue, to: mode)
            closePreview()
            saveSettings()
            markPresetModifiedIfNeeded()
            if oldValue.expectsImages != mode.expectsImages || oldValue.performsUpscale != mode.performsUpscale {
                refreshModelRecommendation()
            }
            refreshUpscaleEstimates()
        }
    }
    @Published var selectedFiles: [URL] = [] {
        didSet {
            guard selectedFiles != oldValue else { return }
            cachedOptionsValid = nil
            if showsImageResults {
                let previousPaths = Set(oldValue)
                if selectedFiles.contains(where: { !previousPaths.contains($0) }) { showsImageResults = false }
            }
            // A family change restores its own cursor and schedules one refresh.
            guard !isSwappingQueues else { return }
            reconcileBrowsingSelection(previousFiles: oldValue)
            reconcileQueueSelection()
            refreshUpscaleEstimates()
        }
    }
    @Published var browsingURL: URL? {
        didSet {
            guard browsingURL != oldValue else { return }
            if isLoadingWorkspacePreview { isLoadingWorkspacePreview = false }
            browsingVideoTime = 0
            if browsingVideoDuration != nil { browsingVideoDuration = nil }
            if workspacePreviewPixelSize != nil { workspacePreviewPixelSize = nil }
            workspacePreviewInput = nil
            if workspacePreviewSourceRevision != nil { workspacePreviewSourceRevision = nil }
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
            guard options != oldValue, !isRevertingFrozenConfiguration else { return }
            cachedOptionsValid = nil
            let modelChanged = oldValue.model != options.model || oldValue.customModelName != options.customModelName
            if modelChanged && !isChangingModelFromRecommendation {
                if recommendationWasApplied { recommendationWasApplied = false }
                previousModelBeforeRecommendation = nil
            }
            if oldValue.imageEngine != options.imageEngine {
                closePreview()
                refreshModelRecommendation()
            }
            if oldValue.outputDirectory != options.outputDirectory,
               oldValue.outputDirectory?.standardizedFileURL != options.outputDirectory?.standardizedFileURL {
                applyChangedOutputDirectoryBoundary()
            }
            let costChanged = modelChanged || oldValue.scale != options.scale || oldValue.useTTA != options.useTTA
            if mode.expectsImages {
                // Strength only changes the final blend, unless it reaches zero.
                if costChanged || oldValue.imageEngine != options.imageEngine || oldValue.imageOutputSizing != options.imageOutputSizing
                    || oldValue.photoAdjustments != options.photoAdjustments
                    || (oldValue.imageAIStrength > 0) != (options.imageAIStrength > 0) {
                    refreshImageUpscaleEstimate()
                }
            } else if costChanged || oldValue.videoRangeSelections != options.videoRangeSelections
                        || oldValue.videoInputHandling.geometry != options.videoInputHandling.geometry {
                if oldValue.videoInputHandling.geometry != options.videoInputHandling.geometry { closePreview() }
                refreshVideoUpscaleEstimate()
            }
            saveSettings()
            markPresetModifiedIfNeeded()
        }
    }
    @Published var toolStatus: ToolchainStatus
    private var toolRefreshTask: Task<Void, Never>?
    @Published var isProcessing = false {
        didSet {
            guard oldValue != isProcessing else { return }
            if isProcessing {
                // Do not seed a retry or a newly edited recipe with a stale whole-queue estimate.
                let estimate = initialProcessingEstimateSeconds
                videoWorkloadTask?.cancel()
                imageWorkloadTask?.cancel()
                if runningQueue != nil { invalidateModelRecommendation() }
                live.beginTiming(estimatedSeconds: estimate)
            } else {
                live.endTiming()
                // A finished run may have recorded this Mac's speed.
                refreshUpscaleEstimates()
            }
        }
    }
    @Published var isPaused = false {
        didSet {
            if oldValue != isPaused { live.setPaused(isPaused) }
        }
    }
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
    @Published var imageUpscaleEstimate: ImageUpscaleEstimateSummary?
    var imageWorkloadTask: Task<Void, Never>?
    let aiCalibration: AIUpscaleCalibrationStore
    var imageQueueTimeEstimate: QueueTimeEstimate?
    var videoQueueTimeEstimate: QueueTimeEstimate?
    let localPerformance = LocalPerformance()
    @Published var interpolationEstimateSeconds: Double?
    let completionNotifier = CompletionNotifier()
    var completionCounts = CompletionBadge(total: 0)
    let live = LiveProgress()
    @Published var imageResults: [ImageResult] = []
    @Published var batchReview: BatchReviewReport?
    @Published var reviewSelection: Set<Int> = []
    @Published var preparingReviewRerun = false
    var reviewGeneration: UUID?
    var reviewTask: Task<Void, Never>?
    var deferredReviewFailures: [BatchProcessingFailure] = []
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
    @Published var activeVideoSegmentSummary: String?
    @Published var invalidVideoRangeInput: URL?
    var pendingVideoRangeEdit: (input: URL, original: [VideoRange], updated: [VideoRange])?
    var videoRecoveryCheck: Task<Void, Never>?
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
    @Published var workspacePreviewSourceRevision: WorkspaceSourceRevision?
    var unavailableWorkspacePreviewInput: URL?
    var fileScanGeneration = 0
    var previousModelBeforeRecommendation: UpscaleModel?
    var isChangingModelFromRecommendation = false
    @Published var recommendationDismissed = false
    let settingsStore: AppSettingsStore?
    private let settingsQueue = DispatchQueue(label: "JiGuang.SaveSettings", qos: .utility)
    private var pendingSettingsSave: Task<Void, Never>?
    private var cachedOptionsValid: Bool?
    var isSwappingQueues = false
    @Published var showsMenuBarProgress = false {
        didSet { if showsMenuBarProgress != oldValue { saveSettings() } }
    }
    @Published var energySaving = false {
        didSet { if energySaving != oldValue { saveSettings() } }
    }
    let watchFolder: WatchFolderService
    let queueStatusItem = QueueStatusItem()
    var activeQueuePolicy: QueueExecutionPolicy = .standard
    @Published var queueSelection = Set<URL>()
    @Published var queuePresetLocks = QueuePresetLocks() {
        didSet {
            cachedOptionsValid = nil
            // A whole-queue estimate uses a single recipe. Withdraw it when
            // the first override is added and recompute after the last clears.
            if !isSwappingQueues && oldValue.isEmpty != queuePresetLocks.isEmpty { refreshUpscaleEstimates() }
        }
    }
    var parkedFailures: [BatchProcessingFailure] = []
    let historyStore: ProcessingHistoryStore
    var historyRecoveryTask: Task<Void, Never>?
    @Published var isFinishingQueue = false
    @Published var showsProcessingHistory = false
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
    /// Samples own a player and never enter the batch or its recovery journal.
    @Published var sampleSeconds = 5
    lazy var sampleComparison = VideoSampleComparison()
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
        let support = uiSmokeTestRoot?.appendingPathComponent("Library/Application Support", isDirectory: true)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        self.historyStore = ProcessingHistoryStore(fileURL: support.appendingPathComponent("JiGuang Vision Mac/history.json"))
        self.watchFolder = WatchFolderService(directory: support.appendingPathComponent("JiGuang Vision Mac", isDirectory: true))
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
            showsMenuBarProgress = saved.showsMenuBarProgress
            energySaving = saved.energySaving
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
            Task {
                await ComparisonImagePipeline.shared.purge()
                await WorkspaceImageMetadata.shared.purge()
                await WorkspaceVideoMetadata.shared.purge()
            }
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
            refreshVideoRecoverySummary(for: session)
            if !session.pendingHistory.isEmpty {
                historyRecoveryTask = Task(priority: .utility) { [weak self, historyStore, ffprobe = toolStatus.ffprobe] in
                    defer { self?.historyRecoveryTask = nil }
                    do { try await historyStore.recover(session.pendingHistory, ffprobe: ffprobe) }
                    catch { self?.alertMessage = "未能补全上次的任务历史，已完成的文件和恢复记录仍然保留。" }
                }
            }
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
        localPerformance.start(observing: self)
    }

    @Published var isWaitingForTermination = false

    /// Shared by the quit path and the updater: no prompt or asynchronous cleanup.
    var canRestartForUpdate: Bool {
        processInstanceLease.isHeld && !isWaitingForTermination && !isProcessing && !isGeneratingPreview
            && !isInstallingGenerativeModels && !isScanningFiles && !isCleaningRecoveryArtifacts
            && !continuationSavePending && !recoveryCleanupPending && completionActionRemainingSeconds == 0
    }

    var canStart: Bool {
        guard isReadyForProcessing else { return false }
        if let cachedOptionsValid { return cachedOptionsValid }
        // The button, its accessibility hint and the video sample share this
        // result. The actual start still validates the precise batch afresh.
        let valid = queuePreflightIssue(inputs: selectedFiles) == nil
        cachedOptionsValid = valid
        return valid
    }

    // A retry validates only its actual inputs. The other start gates are shared.
    var isReadyForProcessing: Bool {
        let interruptedSessionIsPrepared = interruptedSession == nil || isTaskConfigurationLocked
        return processInstanceLease.isHeld &&
            !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels && !isScanningFiles &&
            interruptedSessionIsPrepared && !recoveryCleanupPending && !continuationSavePending && !isCleaningRecoveryArtifacts &&
            !selectedFiles.isEmpty && !isWaitingForTermination && !showsProcessingHistory
    }

    var isTaskConfigurationLocked: Bool {
        guard hasPreparedSessionIdentity, let interruptedSession else { return false }
        let watched = currentWatchClaim?.configuration
        return interruptedSession.matchesPreparedResume(
            mode: watched?.preset.mode ?? mode,
            options: watched?.options ?? queueOptionsWithRoots,
            remainingInputs: selectedFiles,
            presetLocks: queuePresetLocks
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
        let execution = browsingURL.flatMap { queuePresetLocks[$0]?.applying(to: options) } ?? options
        let ready = mode.expectsImages
            ? execution.imageEngine == .faithful && toolStatus.isReady(for: mode, options: execution)
            : mode.performsUpscale && toolStatus.videoUpscaleReady
        return ready && browsingURL != nil && !selectedFiles.isEmpty && !isWaitingForTermination && !isProcessing && !isGeneratingPreview &&
            !isEditingImageProtection && !isInstallingGenerativeModels && !isScanningFiles &&
            !isAnalyzingRecommendation && !isLoadingWorkspacePreview && !isTaskConfigurationFrozen
    }

    var canGenerateEnginePreview: Bool {
        let execution = browsingURL.flatMap { queuePresetLocks[$0]?.applying(to: options) } ?? options
        return mode == .imageUpscale && execution.imageOutputSizing == .scale && browsingURL != nil &&
            !isTaskConfigurationFrozen && !isWaitingForTermination && !selectedFiles.isEmpty &&
            !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isInstallingGenerativeModels &&
            !isScanningFiles && !isLoadingWorkspacePreview && toolStatus.imageReady && toolStatus.generativeImageReady
    }

    var hasPreviewComparison: Bool { previewComparison != nil || enginePreviewComparison != nil }

    func refreshTools() {
        toolRefreshTask?.cancel()
        toolRefreshTask = Task { [weak self] in
            let discovered = await Task.detached(priority: .utility) { ToolLocator.discover() }.value
            guard let self, !Task.isCancelled else { return }
            self.toolRefreshTask = nil
            if self.toolStatus != discovered {
                self.cachedOptionsValid = nil
                self.toolStatus = discovered
            }
            self.refreshUpscaleEstimates()
        }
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
        flushPendingSettingsSave(reset: true)
    }

    private var settingsSnapshot: SavedAppSettings {
        // A range from an earlier launch would quietly shorten the video when
        // the same file is opened again.
        var saved = options
        saved.videoRangeSelections = []
        return SavedAppSettings(mode: mode, options: saved, showsMenuBarProgress: showsMenuBarProgress,
                                energySaving: energySaving)
    }

    func saveSettings() {
        guard let settingsStore else { return }
        pendingSettingsSave?.cancel()
        pendingSettingsSave = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(275)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            let snapshot = self.settingsSnapshot
            self.pendingSettingsSave = nil
            self.settingsQueue.async { settingsStore.save(snapshot) }
        }
    }

    func flushPendingSettingsSave(reset: Bool = false) {
        guard let settingsStore else { return }
        let snapshot = reset || pendingSettingsSave != nil ? settingsSnapshot : nil
        pendingSettingsSave?.cancel()
        pendingSettingsSave = nil
        // Drain any older, already-enqueued write before committing the latest
        // snapshot, including when the debounce just expired during quit.
        settingsQueue.sync {
            if reset { settingsStore.reset() }
            if let snapshot { settingsStore.save(snapshot) }
        }
    }
}
