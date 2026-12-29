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

    static func reviewModelTitle(_ options: ProcessingOptions) -> String {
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

    /// Keep the editable queue intact while the user changes settings. At
    /// launch only, append missing originals and hand the subset to the same
    /// recovery/validation path as retryFailed. Never replace a paused recipe.
    func startReviewSelection(_ report: BatchReviewReport) {
        guard !preparingReviewRerun, canPrepareReview(report), !reviewSelection.isEmpty else { return }
        let ids = reviewSelection
        let inputs = report.inputs(selected: ids, mode: mode)
        guard inputs.count == ids.count else { return }
        preparingReviewRerun = true
        Task { [weak self] in
            let inaccessible = await Task.detached(priority: .userInitiated) {
                inputs.first { (try? ProcessingSessionStore.readableRegularFileExists(at: $0)) != true }
            }.value
            guard let self else { return }
            defer { self.preparingReviewRerun = false }
            guard self.canPrepareReview(report), self.reviewSelection == ids,
                  self.allowTaskConfigurationEditing(), !Task.isCancelled else { return }
            if let inaccessible {
                self.alertMessage = "原素材已移动或无法读取，请恢复后再重跑。\n\(inaccessible.path)"
                return
            }
            if let issue = self.options.validationIssue(for: self.mode, inputs: inputs) {
                self.alertMessage = "处理参数无效：\(issue)"
                return
            }
            guard self.environmentReady else { self.alertMessage = self.environmentSummary; return }
            let existing = Set(self.selectedFiles.map(\.standardizedFileURL))
            let adding = inputs.filter { !existing.contains($0.standardizedFileURL) }
            if !adding.isEmpty { self.addURLs(adding) }
            guard let plan = report.rerunPlan(selected: ids, queue: self.currentQueue, mode: self.mode) else {
                self.alertMessage = "队列已变化，请重新选择要处理的素材。"
                return
            }
            _ = await self.beginProcessing(retry: plan, preservingCompletedOutputs: true)
        }
    }

    func reviewDestination(_ format: BatchReviewReport.Format) -> URL? {
        let type: UTType = format == .csv ? .commaSeparatedText : .json
        return dialogs.chooseSaveLocation(AppSavePanel(title: "导出本次处理清单", prompt: "导出",
            allowedContentTypes: [type], suggestedName: "处理清单.\(format.rawValue)"))
    }
}
