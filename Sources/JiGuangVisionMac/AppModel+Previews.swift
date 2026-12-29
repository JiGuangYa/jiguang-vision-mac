import Foundation
import JiGuangVisionCore

extension AppModel {
    func defaultVideoComparison() -> ComparisonVideoRequest {
        let cleanup = options.videoInputHandling
        let left = ComparisonVideoVariant(model: options.model, denoise: cleanup.denoise,
                                          deblock: cleanup.deblock, deband: cleanup.deband)
        var right = left
        right.model = left.model == .fidelity ? .general : .fidelity
        return ComparisonVideoRequest(seconds: browsingVideoTime, scale: max(2, options.scale),
                                      useTTA: options.useTTA, tileSize: options.tileSize, left: left, right: right)
    }

    func generatePreview() {
        launchComparison(video: mode.expectsImages ? nil : defaultVideoComparison())
    }

    func launchComparison(video: ComparisonVideoRequest?) {
        guard canGeneratePreview, let input = browsingURL, mode.expectsImages == (video == nil) else { return }
        let selectedMode = mode
        let execution = queuePresetLocks.recipe(for: input, mode: mode, options: options).options
        if let video {
            do { try video.validate() }
            catch { alertMessage = error.localizedDescription; return }
        }
        closePreview()
        isGeneratingPreview = true
        isCancellingPreview = false
        previewGeneration += 1
        let generation = previewGeneration
        live.previewStage = video == nil ? "准备智能裁切" : "准备提取参考帧"
        let handling = options.videoInputHandling
        let expectedRevision = workspacePreviewInput == input ? workspacePreviewSourceRevision : nil
        let fallbackFamily = execution.model.contentFamily
        previewTask = Task { [weak self] in
            guard let self else { return }
            var unpresentedDirectory: URL?
            defer {
                if let unpresentedDirectory { try? FileManager.default.removeItem(at: unpresentedDirectory) }
                if self.previewGeneration == generation {
                    self.isGeneratingPreview = false
                    self.isCancellingPreview = false
                    self.previewTask = nil
                }
            }
            do {
                let progress: @Sendable (String) -> Void = { [weak self] detail in
                    Task { @MainActor in
                        guard let self, self.previewGeneration == generation, self.isGeneratingPreview,
                              !self.isCancellingPreview else { return }
                        self.live.previewStage = detail
                    }
                }
                let revision: WorkspaceSourceRevision
                let comparison: PreviewComparison
                if let video {
                    guard let current = await WorkspaceSourceRevision.read(input),
                          expectedRevision == nil || expectedRevision == current else { throw WorkspaceMediaError.sourceChanged }
                    revision = current
                    try Task.checkCancellation()
                    comparison = try await PreviewComparisonGenerator.generateVideo(input: input, request: video,
                        processor: previewProcessor, handling: handling, progress: progress)
                } else {
                    let advice = await WorkspaceRecommendationService.shared.analyze(input, expectsImages: true)
                    try Task.checkCancellation()
                    guard let advice, expectedRevision == nil || expectedRevision == advice.sourceRevision else {
                        throw WorkspaceMediaError.sourceChanged
                    }
                    revision = advice.sourceRevision
                    comparison = try await PreviewComparisonGenerator.generate(input: input,
                        family: advice.decision?.family ?? fallbackFamily, processor: previewProcessor,
                        options: execution, progress: progress)
                }
                unpresentedDirectory = comparison.workingDirectory
                try Task.checkCancellation()
                let currentRevision = await WorkspaceSourceRevision.read(input)
                try Task.checkCancellation()
                guard self.previewGeneration == generation, self.browsingURL == input, self.mode == selectedMode else { return }
                guard currentRevision == revision else { throw WorkspaceMediaError.sourceChanged }
                if video == nil && !self.previewRecipeIsCurrent(execution, for: input) { return }
                self.previewComparison = comparison
                unpresentedDirectory = nil
                self.live.previewStage = "局部对比已完成"
            } catch {
                guard self.previewGeneration == generation else { return }
                if Self.isPreviewCancellation(error) || self.isCancellingPreview {
                    self.live.previewStage = "预览已取消"
                    return
                }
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
        let execution = queuePresetLocks.recipe(for: input, mode: mode, options: options).options
        let faithfulModel = execution.model
        let faithfulCustomModelName = execution.customModelName
        let seed = execution.generativeSeed
        let colorAlignment = execution.generativeColorAlignment
        previewTask = Task { [weak self] in
            guard let self else { return }
            var unpresentedDirectory: URL?
            defer {
                if let unpresentedDirectory { try? FileManager.default.removeItem(at: unpresentedDirectory) }
                if self.previewGeneration == generation {
                    self.isGeneratingPreview = false
                    self.isCancellingPreview = false
                    self.previewTask = nil
                }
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
                    processor: previewProcessor, options: execution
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
                guard self.previewGeneration == generation, self.browsingURL == input else { return }
                guard currentRevision == sourceRevision else {
                    throw WorkspaceMediaError.sourceChanged
                }
                guard self.previewRecipeIsCurrent(execution, for: input) else { return }
                self.enginePreviewComparison = comparison
                unpresentedDirectory = nil
                self.live.previewStage = "双引擎局部对比已完成"
            } catch {
                guard self.previewGeneration == generation else { return }
                if Self.isPreviewCancellation(error) || self.isCancellingPreview {
                    self.live.previewStage = "预览已取消"
                    return
                }
                self.live.previewStage = "预览失败"
                self.alertMessage = "双引擎局部对比生成失败：\(error.localizedDescription)"
            }
        }
    }

    private func previewRecipeIsCurrent(_ snapshot: ProcessingOptions, for input: URL) -> Bool {
        let current = queuePresetLocks.recipe(for: input, mode: mode, options: options).options
        guard mode.expectsImages, current.scopedToQueueInputs([input]) == snapshot.scopedToQueueInputs([input]) else {
            live.previewStage = "照片设置已改变，请重新生成局部对比"
            return false
        }
        return true
    }

    private static func isPreviewCancellation(_ error: Error) -> Bool {
        if case ProcessorError.cancelled = error { return true }
        return error is CancellationError || Task.isCancelled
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

    func choosePreviewModel(left: Bool) {
        guard let comparison = previewComparison, allowTaskConfigurationEditing() else { return }
        if let video = comparison.video {
            var selected = (left ? video.left : video.right).applying(to: options)
            selected.scale = video.scale
            selected.useTTA = video.useTTA
            selected.tileSize = video.tileSize
            options = selected
        } else {
            var selected = options
            selected.customModelName = nil
            selected.model = left ? comparison.leftModel : comparison.rightModel
            selected.scale = max(2, selected.scale)
            options = selected
        }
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
