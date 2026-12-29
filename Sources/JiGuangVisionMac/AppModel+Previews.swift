import Foundation
import JiGuangVisionCore

extension AppModel {
    func generatePreview() {
        guard canGeneratePreview, let input = browsingURL else { return }
        closePreview()
        isGeneratingPreview = true
        isCancellingPreview = false
        previewGeneration += 1
        let generation = previewGeneration
        live.previewStage = "准备智能裁切"
        let fallbackFamily = options.model.contentFamily
        previewTask = Task { [weak self] in
            guard let self else { return }
            var unpresentedDirectory: URL?
            defer {
                if let unpresentedDirectory { try? FileManager.default.removeItem(at: unpresentedDirectory) }
                self.isGeneratingPreview = false
                self.isCancellingPreview = false
                self.previewTask = nil
            }
            do {
                // Revalidate at launch: a source may have changed in another
                // app since the advisory panel was last rendered.
                let advice = await WorkspaceRecommendationService.shared.analyze(input, expectsImages: true)
                try Task.checkCancellation()
                guard let advice else { throw WorkspaceMediaError.sourceChanged }
                let comparison = try await PreviewComparisonGenerator.generate(
                    input: input,
                    family: advice.decision?.family ?? fallbackFamily,
                    processor: previewProcessor
                ) { detail in
                    Task { @MainActor in
                        guard self.previewGeneration == generation, self.isGeneratingPreview, !self.isCancellingPreview else { return }
                        self.live.previewStage = detail
                    }
                }
                unpresentedDirectory = comparison.workingDirectory
                guard !Task.isCancelled else {
                    self.live.previewStage = "预览已取消"
                    return
                }
                let currentRevision = await WorkspaceSourceRevision.read(input)
                try Task.checkCancellation()
                guard currentRevision == advice.sourceRevision else {
                    throw WorkspaceMediaError.sourceChanged
                }
                self.previewComparison = comparison
                unpresentedDirectory = nil
                self.live.previewStage = "局部对比已完成"
            } catch is CancellationError {
                self.live.previewStage = "预览已取消"
            } catch ProcessorError.cancelled {
                self.live.previewStage = "预览已取消"
            } catch {
                self.live.previewStage = "预览失败"
                self.alertMessage = "局部对比生成失败：\(error.localizedDescription)"
            }
        }
    }

    func generateEnginePreview() {
        guard canGenerateEnginePreview, let input = browsingURL else { return }
        closePreview()
        isGeneratingPreview = true
        isCancellingPreview = false
        previewGeneration += 1
        let generation = previewGeneration
        live.previewStage = "准备双引擎局部对比"
        let faithfulModel = options.model
        let faithfulCustomModelName = options.customModelName
        let seed = options.generativeSeed
        let colorAlignment = options.generativeColorAlignment
        previewTask = Task { [weak self] in
            guard let self else { return }
            var unpresentedDirectory: URL?
            defer {
                if let unpresentedDirectory { try? FileManager.default.removeItem(at: unpresentedDirectory) }
                self.isGeneratingPreview = false
                self.isCancellingPreview = false
                self.previewTask = nil
            }
            do {
                let sourceRevision = await WorkspaceSourceRevision.read(input)
                try Task.checkCancellation()
                guard let sourceRevision else { throw WorkspaceMediaError.sourceChanged }
                let comparison = try await EnginePreviewComparisonGenerator.generate(
                    input: input,
                    faithfulModel: faithfulModel,
                    faithfulCustomModelName: faithfulCustomModelName,
                    seed: seed,
                    colorAlignment: colorAlignment,
                    processor: previewProcessor
                ) { detail in
                    Task { @MainActor in
                        guard self.previewGeneration == generation, self.isGeneratingPreview, !self.isCancellingPreview else { return }
                        self.live.previewStage = detail
                    }
                }
                unpresentedDirectory = comparison.workingDirectory
                guard !Task.isCancelled else {
                    self.live.previewStage = "预览已取消"
                    return
                }
                let currentRevision = await WorkspaceSourceRevision.read(input)
                try Task.checkCancellation()
                guard currentRevision == sourceRevision else {
                    throw WorkspaceMediaError.sourceChanged
                }
                self.enginePreviewComparison = comparison
                unpresentedDirectory = nil
                self.live.previewStage = "双引擎局部对比已完成"
            } catch is CancellationError {
                self.live.previewStage = "预览已取消"
            } catch ProcessorError.cancelled {
                self.live.previewStage = "预览已取消"
            } catch {
                self.live.previewStage = "预览失败"
                self.alertMessage = "双引擎局部对比生成失败：\(error.localizedDescription)"
            }
        }
    }

    func cancelPreview() {
        guard isGeneratingPreview, !isCancellingPreview else { return }
        isCancellingPreview = true
        previewProcessor.cancel()
        previewTask?.cancel()
        // Keep the launch gate closed until the cancelled worker has unwound.
        live.previewStage = "正在取消预览…"
    }

    /// Keep the application alive until the exact inference process and the
    /// owning task have both unwound, including their temporary-file cleanup.
    func prepareForPreviewTermination() async {
        let task = previewTask
        cancelPreview()
        await previewProcessor.cancelAndWait()
        await task?.value
        closePreview()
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
        if previewComparison != nil { previewComparison = nil }
        if enginePreviewComparison != nil { enginePreviewComparison = nil }
    }

}
