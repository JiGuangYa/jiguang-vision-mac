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
        isAnalyzingRecommendation = false
        recommendationDismissed = true
    }

    func invalidateModelRecommendation() {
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

    func refreshModelRecommendation() {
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
