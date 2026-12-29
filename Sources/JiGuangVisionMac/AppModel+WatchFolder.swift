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
            && !isGeneratingPreview && !hasPreviewComparison && !isEditingImageProtection && !isLoadingWorkspacePreview
            && !isScanningFiles && !isImportingCustomModels && !isManagingCustomModels && !isInstallingGenerativeModels
            && !showsProcessingHistory && pendingAlerts.isEmpty && NSApp?.modalWindow == nil
            && completionAction == .none && pendingCompletionAction == .none && completionActionEnvironmentIsIdle()
    }

    func beginWatchFolderRun(_ file: WatchFolderFile, preset: ProcessingPreset) async {
        selectedFiles = [file.url]
        queuePresetLocks.assign(preset, to: [file.url])
        if !(await beginProcessing(preservingCompletedOutputs: true)) {
            finishWatchFolderRun(startIssue: alertMessage ?? "请检查处理环境与预设。")
        }
    }

    /// The foreground recipe, preset selection and settings store never
    /// change. Only the submitted session owns the watch output directory.
    func finishWatchFolderRun(startIssue: String? = nil) {
        guard let run = watchFolder.run else { return }
        let input = run.file.url
        var failure = startIssue ?? failedItems.first { $0.input == input }?.message
        if interruptedSession != nil || continuationSavePending {
            // Recovery must explicitly load the watch recipe before takeover.
            // A manual Start must never apply the foreground settings to it.
            if interruptedSession != nil {
                restoredSessionPendingTakeover = nil
                // The unprepared recovery card owns this input now. Leaving
                // it in the foreground would park it in the wrong media
                // family when the user explicitly restores a video recipe.
                selectedFiles.removeAll { $0 == input }
            }
            failure = "监视任务已中断，请先在主窗口恢复或忽略任务。"
        } else if failure != nil {
            // Keep any manually appended items and failures in the real queue.
            failedItems.removeAll { $0.input == input }
            selectedFiles.removeAll { $0 == input }
        }
        if let id = run.selectedImage, imageResults.contains(where: { $0.id == id }) {
            selectedImageResultID = id
            showsImageResults = run.showingImages
        }
        watchFolder.finished(failure: failure.map { "“\(input.lastPathComponent)”未完成。\($0)" })
    }

    func chooseWatchFolder(output: Bool) -> URL? {
        dialogs.chooseItems(AppOpenPanel(
            title: output ? "选择监视任务的输出目录" : "选择要监视的文件夹",
            prompt: "选择并授权", canChooseFiles: false, canChooseDirectories: true, canCreateDirectories: output
        )).first
    }
}
