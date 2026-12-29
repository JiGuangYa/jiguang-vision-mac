import AppKit
import JiGuangVisionCore

extension AppModel {
    /// Recheck on the main actor after discovery and again after persisting
    /// the claim. Even a parked queue belongs to the user.
    var canAdmitWatchedFile: Bool {
        processInstanceLease.isHeld && !isWaitingForTermination && !preservesSessionForTermination
            && !isProcessing && !isPaused && !isFinishingQueue && processingTask == nil
            && selectedFiles.isEmpty && parkedQueues.files.isEmpty && failedItems.isEmpty && parkedFailures.isEmpty
            && activeRetryPlan == nil && activeProcessingSession == nil && runningQueue == nil
            && interruptedSession == nil && restoredSessionPendingTakeover == nil && historyRecoveryTask == nil
            && !isCleaningRecoveryArtifacts && !continuationSavePending && !recoveryCleanupPending
            && !isGeneratingPreview && !isCancellingPreview && !hasPreviewComparison && !isEditingImageProtection
            && !preparingReviewRerun && reviewSelection.isEmpty && sampleComparison.window == nil && !localPerformance.running
            && !isLoadingWorkspacePreview && !isScanningFiles && !isImportingCustomModels
            && !isManagingCustomModels && !isInstallingGenerativeModels && !showsProcessingHistory
            && pendingAlerts.isEmpty && NSApp?.modalWindow == nil && !watchWindowBusy
            && completionAction == .none && pendingCompletionAction == .none && completionActionEnvironmentIsIdle()
    }

    private var watchWindowBusy: Bool {
        guard let window = queueStatusItem.mainWindow else { return false }
        return window.attachedSheet != nil || (window.isKeyWindow && QueueWindowCommands.Bridge.isEditingText(in: window))
    }

    /// A watch session can never adopt an extra input. A file added by the
    /// user must have its own foreground recipe and output boundary.
    func allowManualQueueChanges() -> Bool {
        guard currentWatchClaim == nil else {
            alertMessage = watchFolder.run == nil
                ? "已载入监视任务的恢复记录。请先继续处理或放弃剩余任务，再调整手动队列。"
                : "正在处理监视文件夹的素材。为保留手动预设和输出目录，请等待完成或取消监视任务后再调整队列。"
            return false
        }
        return true
    }

    var currentWatchClaim: WatchFolderClaim? {
        if let run = watchFolder.run { return run }
        guard hasPreparedSessionIdentity else { return nil }
        return watchFolder.owner(of: interruptedSession)
    }

    /// A recovery card can be visible while a manual queue is being edited.
    /// Never swap that queue into the other family or overwrite its settings.
    func allowWatchRecovery(_ session: PendingProcessingSession) -> Bool {
        guard !watchFolder.isLoading || !watchFolder.store.mayContainClaims else {
            alertMessage = "正在核对本地恢复记录，请稍后再试。"
            return false
        }
        guard let owner = watchFolder.owner(of: session) else { return true }
        guard !isScanningFiles, !isGeneratingPreview, !hasPreviewComparison, !isEditingImageProtection,
              (selectedFiles.isEmpty || (hasPreparedSessionIdentity && selectedFiles == [owner.file.url])),
              parkedQueues.files.isEmpty, failedItems.isEmpty, parkedFailures.isEmpty else {
            alertMessage = "请先移出手动队列中的素材并关闭预览，再恢复监视任务。也可以忽略这份恢复记录，保留手动队列。"
            return false
        }
        guard owner.matches(session) || owner.matchesCompleted(session) else {
            alertMessage = "监视任务与恢复记录不一致，请先核实成品，忽略恢复记录后在监视设置中重新检查。"
            return false
        }
        return true
    }

    func setRecoveryInputs(_ inputs: [URL], session: PendingProcessingSession) {
        let keepResults = watchFolder.owner(of: session) != nil && showsImageResults
        selectedFiles = inputs
        if keepResults { showsImageResults = true }
    }

    func beginWatchFolderRun(_ claim: WatchFolderClaim) async {
        let keepResults = showsImageResults
        selectedFiles = [claim.file.url]
        if keepResults { showsImageResults = true }
        queuePresetLocks.assign(claim.configuration.preset, to: [claim.file.url])
        if !(await beginProcessing(preservingCompletedOutputs: true)) {
            finishWatchFolderRun(startIssue: alertMessage ?? "请检查处理环境与预设。")
        }
    }

    /// Only the submitted session owns the watch recipe and destination.
    /// Keep a user's live result selection, including changes made mid-run.
    func finishWatchFolderRun(startIssue: String? = nil) {
        guard let run = watchFolder.run else { return }
        let input = run.file.url
        let interrupted = interruptedSession != nil || continuationSavePending
        var failure = startIssue ?? failedItems.first { $0.input == input }?.message
        if interrupted {
            restoredSessionPendingTakeover = nil
            failure = "监视任务已中断，请先在主窗口恢复或忽略任务。"
        }
        failedItems.removeAll { $0.input == input }
        selectedFiles.removeAll { $0 == input }
        watchFolder.finished(failure: failure.map { "“\(input.lastPathComponent)”未完成。\($0)" },
                             interrupted: interrupted)
    }

    func chooseWatchFolder(output: Bool) -> URL? {
        dialogs.chooseItems(AppOpenPanel(
            title: output ? "选择监视任务的输出目录" : "选择要监视的文件夹",
            prompt: "选择并授权", canChooseFiles: false, canChooseDirectories: true, canCreateDirectories: output
        )).first
    }
}

extension WatchFolderClaim {
    nonisolated func verifyForProcessing() throws {
        guard (try? file.stillReady(in: configuration)) == true else {
            throw WatchFolderIssue("监视素材或目录已经改变或暂时不可读。请核实原文件和成品，再在监视设置中重新检查。")
        }
    }
}
