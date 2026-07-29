import Foundation
import JiGuangVisionCore

extension AppModel {
    func generatePreview() {
        guard canGeneratePreview, let input = selectedFiles.first else { return }
        closePreview()
        isGeneratingPreview = true
        previewStage = "准备智能裁切"
        let family = modelRecommendation?.family ?? options.model.contentFamily
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let comparison = try await PreviewComparisonGenerator.generate(
                    input: input,
                    family: family,
                    processor: previewProcessor
                ) { [weak self] detail in
                    Task { @MainActor in self?.previewStage = detail }
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: comparison.workingDirectory)
                    return
                }
                self.previewComparison = comparison
                self.previewStage = "局部对比已完成"
            } catch is CancellationError {
                self.previewStage = "预览已取消"
            } catch ProcessorError.cancelled {
                self.previewStage = "预览已取消"
            } catch {
                self.previewStage = "预览失败"
                self.alertMessage = "局部对比生成失败：\(error.localizedDescription)"
            }
            self.isGeneratingPreview = false
            self.previewTask = nil
        }
    }

    func generateEnginePreview() {
        guard canGenerateEnginePreview, let input = selectedFiles.first else { return }
        closePreview()
        isGeneratingPreview = true
        previewStage = "准备双引擎局部对比"
        let faithfulModel = options.model
        let seed = options.generativeSeed
        let colorAlignment = options.generativeColorAlignment
        previewTask = Task { [weak self] in
            guard let self else { return }
            do {
                let comparison = try await EnginePreviewComparisonGenerator.generate(
                    input: input,
                    faithfulModel: faithfulModel,
                    seed: seed,
                    colorAlignment: colorAlignment,
                    processor: previewProcessor
                ) { [weak self] detail in
                    Task { @MainActor in self?.previewStage = detail }
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: comparison.workingDirectory)
                    return
                }
                self.enginePreviewComparison = comparison
                self.previewStage = "双引擎局部对比已完成"
            } catch is CancellationError {
                self.previewStage = "预览已取消"
            } catch ProcessorError.cancelled {
                self.previewStage = "预览已取消"
            } catch {
                self.previewStage = "预览失败"
                self.alertMessage = "双引擎局部对比生成失败：\(error.localizedDescription)"
            }
            self.isGeneratingPreview = false
            self.previewTask = nil
        }
    }

    func cancelPreview() {
        guard isGeneratingPreview else { return }
        previewProcessor.cancel()
        previewTask?.cancel()
        previewTask = nil
        isGeneratingPreview = false
        previewStage = "预览已取消"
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
        previewComparison = nil
        enginePreviewComparison = nil
    }

}
