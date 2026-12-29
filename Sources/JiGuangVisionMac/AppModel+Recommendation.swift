import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

// The model recommendation for the browsed input.
extension AppModel {
    func applyModelRecommendation() {
        guard !isAnalyzingRecommendation, !isLoadingWorkspacePreview, allowTaskConfigurationEditing(),
              let recommendation = modelRecommendation,
              options.customModelName == nil,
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
        if !recommendationDismissed { recommendationDismissed = true }
        if isAnalyzingRecommendation { isAnalyzingRecommendation = false }
    }

    func invalidateModelRecommendation(analyzing: Bool = false) {
        recommendationTask?.cancel()
        recommendationTask = nil
        recommendationGeneration += 1
        recommendationSourceRevision = nil
        if modelRecommendation != nil { modelRecommendation = nil }
        if isAnalyzingRecommendation != analyzing { isAnalyzingRecommendation = analyzing }
        if recommendationDismissed { recommendationDismissed = false }
        if recommendationWasApplied { recommendationWasApplied = false }
        previousModelBeforeRecommendation = nil
    }

    func refreshModelRecommendation() {
        guard !isTaskConfigurationFrozen, !isProcessing, mode.performsUpscale,
              !usesGenerativeImageEngine, !selectedFiles.isEmpty,
              let input = browsingURL ?? selectedFiles.first else {
            invalidateModelRecommendation()
            return
        }

        invalidateModelRecommendation(analyzing: true)
        let generation = recommendationGeneration
        let expectsImages = mode.expectsImages
        recommendationTask = Task { [weak self] in
            // Skip transient selections before starting a non-cancellable Vision analysis.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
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
                if self.modelRecommendation != result?.decision { self.modelRecommendation = result?.decision }
            }
            if self.isAnalyzingRecommendation { self.isAnalyzingRecommendation = false }
            self.recommendationTask = nil
        }
    }
}
