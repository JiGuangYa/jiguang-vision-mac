import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

extension AppModel {
    func beginBatchReview() -> BatchReviewRecorder {
        let recorder = BatchReviewRecorder()
        reviewTask?.cancel()
        reviewGeneration = recorder.id
        batchReview = nil
        reviewSelection.removeAll()
        if let plan = activeRetryPlan {
            let deferred = Set(plan.remainingQueue(after: []).files.map(\.standardizedFileURL))
            deferredReviewFailures = failedItems.filter { deferred.contains($0.input.standardizedFileURL) }
        } else {
            deferredReviewFailures = []
        }
        return recorder
    }

    func captureBatchReview(_ snapshot: BatchReviewSnapshot) {
        let worker = Task.detached(priority: .utility) { try snapshot.build() }
        reviewTask = Task { [weak self] in
            let report = await withTaskCancellationHandler {
                try? await worker.value
            } onCancel: { worker.cancel() }
            guard let self, !Task.isCancelled, self.reviewGeneration == snapshot.id else { return }
            self.batchReview = report
            self.reviewTask = nil
        }
    }

    /// RunningQueue journals additions, moves and removals in its retry plan.
    /// Restore only the failure messages omitted from this attempt. Never
    /// replace the edited queue or its per-file recipes with a stale snapshot.
    func finishReviewRetry() {
        guard !deferredReviewFailures.isEmpty else { return }
        let failed = Set(failedItems.map { $0.input.standardizedFileURL })
        failedItems += deferredReviewFailures.filter { !failed.contains($0.input.standardizedFileURL) }
        deferredReviewFailures = []
    }

    nonisolated static func reviewModelTitle(_ options: ProcessingOptions) -> String {
        if options.imageEngine == .generative { return "生成式重绘" }
        if options.imageAIStrength == 0 { return "原图插值" }
        return options.currentModel.title
    }

    func canPrepareReview(_ report: BatchReviewReport) -> Bool {
        batchReview?.id == report.id && mode == report.mode && processInstanceLease.isHeld &&
            !isProcessing && !isWaitingForTermination && !isScanningFiles && !isGeneratingPreview &&
            !isEditingImageProtection && !isInstallingGenerativeModels && !isTaskConfigurationFrozen &&
            interruptedSession == nil && !recoveryCleanupPending && !isCleaningRecoveryArtifacts &&
            !continuationSavePending && activeRetryPlan == nil
    }

    func stageReviewSelection(_ ids: Set<Int>, report: BatchReviewReport) -> Bool {
        guard !preparingReviewRerun, canPrepareReview(report), !ids.isEmpty,
              report.inputs(selected: ids, mode: mode).count == ids.count else { return false }
        cancelCompletionAction()
        reviewSelection = ids
        return true
    }

    /// The global failure list can include older, deferred inputs. The button
    /// inside the sheet belongs only to the batch that the user is reviewing.
    func reviewFailurePlan(_ report: BatchReviewReport) -> FailedRetryPlan? {
        guard canPrepareReview(report), !preparingReviewRerun else { return nil }
        let paths = Set(report.filtered(.failure).map(\.input))
        return FailedRetryPlan(queue: currentQueue, failures: failedItems.filter {
            paths.contains($0.input.standardizedFileURL.path)
        }, mode: mode)
    }

    func retryReviewFailures(_ report: BatchReviewReport) {
        Task { @MainActor [weak self] in
            guard let self, let plan = self.reviewFailurePlan(report) else { return }
            await self.beginProcessing(retry: plan, preservingCompletedOutputs: true)
        }
    }

    /// Keep the editable queue intact while the user changes settings. At
    /// launch only, append missing originals and hand the subset to the same
    /// recovery/validation path as retryFailed. Never replace a paused recipe.
    func startReviewSelection(_ report: BatchReviewReport) {
        guard !preparingReviewRerun, canPrepareReview(report), !reviewSelection.isEmpty else { return }
        let ids = reviewSelection
        let selected = report.inputs(selected: ids, mode: mode)
        guard selected.count == ids.count else { return }
        var seen = Set<URL>()
        let inputs = selected.filter { seen.insert($0).inserted }
        let clips = report.selectedVideoRanges(ids)
        let launchOptions = options
        let queue = currentQueue
        preparingReviewRerun = true
        Task { [weak self] in
            let inaccessible = await Task.detached(priority: .userInitiated) {
                inputs.first { (try? ProcessingSessionStore.readableRegularFileExists(at: $0)) != true }
            }.value
            guard let self else { return }
            defer { self.preparingReviewRerun = false }
            guard self.canPrepareReview(report), self.reviewSelection == ids,
                  self.allowTaskConfigurationEditing(), !Task.isCancelled else { return }
            guard self.options == launchOptions, self.currentQueue == queue else {
                self.alertMessage = "检查素材时参数或队列已变化，请确认设置后重新点击重跑。"
                return
            }
            if let inaccessible {
                self.alertMessage = "原素材已移动或无法读取，请恢复后再重跑。\n\(inaccessible.path)"
                return
            }
            if let issue = self.options.validationIssue(for: self.mode, inputs: inputs) {
                self.alertMessage = "处理参数无效：\(issue)"
                return
            }
            guard self.environmentReady else { self.alertMessage = self.environmentSummary; return }
            let existing = Set(queue.files.map(\.standardizedFileURL))
            let adding = inputs.filter { !existing.contains($0.standardizedFileURL) }
            // "Run with current settings" supersedes the selected files' old
            // locks. Regular retries continue to use their original recipes.
            var locks = queue.locks
            locks.assign(nil, to: inputs)
            let proposed = MediaQueueState(files: queue.files + adding, folderDiscoveredInputPaths: queue.folderDiscoveredInputPaths,
                                           browsingURL: queue.browsingURL, locks: locks)
            guard let plan = report.rerunPlan(selected: ids, queue: proposed, mode: self.mode) else {
                self.alertMessage = "队列已变化，请重新选择要处理的素材。"
                return
            }
            let showedResults = self.showsImageResults
            let selection = self.queueSelection
            // All inputs were checked as regular files. A concurrent replacement
            // by a directory must never turn this selection into a folder scan.
            if !adding.isEmpty { self.selectedFiles = proposed.files }
            self.queuePresetLocks = locks
            if !(await self.beginProcessing(retry: plan, preservingCompletedOutputs: true, reviewRanges: clips)) {
                self.selectedFiles = queue.files
                self.queuePresetLocks = queue.locks
                self.queueSelection = selection
                self.browsingURL = queue.browsingURL
                self.showsImageResults = showedResults
            }
        }
    }

    func reviewDestination(_ format: BatchReviewReport.Format) -> URL? {
        let type: UTType = format == .csv ? .commaSeparatedText : .json
        return dialogs.chooseSaveLocation(AppSavePanel(title: "导出本次处理清单", prompt: "导出",
            allowedContentTypes: [type], suggestedName: "处理清单.\(format.rawValue)"))
    }
}
