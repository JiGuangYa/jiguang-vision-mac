import CoreGraphics
import Foundation

extension MediaProcessor {
    /// Only an exact native-scale output can go directly to its final codec.
    /// All transforms, protection masks and non-native scale jobs retain the
    /// staged pipeline, including its 16-bit TIFF and wide-gamut resize paths.
    package static func directPhotoModel(
        for input: URL, options: ProcessingOptions, tools: ToolchainStatus
    ) -> URL? {
        guard options.imageEngine == .faithful, options.imageOutputSizing == .scale,
              options.imageAIStrength == 1, !options.requiresPhotoFidelityProcessing(for: input),
              options.currentModel.inferenceScale(for: options.scale) == options.scale,
              [.jpeg, .heic, .png].contains(options.imageOutputFormat) else { return nil }
        return tools.coreMLModelURL(for: options, inferenceScale: options.scale)
    }

    func encodeCoreMLPhoto(
        input: URL, prepared: URL, model: URL, workRoot: URL, options: ProcessingOptions,
        features: ImageMetadata.Input, plan: ImageTargetPlan, ffmpeg: URL, progress: @escaping ProgressHandler
    ) async throws -> EncodedImageOutput {
        let stage = "AI 图片超分"
        let audit = "质量闸门"
        let name = model.deletingPathExtension().lastPathComponent
        progress(ProgressUpdate(fraction: 0.1, stage: stage, detail: "Core ML · \(name)", kind: .log))
        let result = try await CoreMLUpscaleRunner.renderPhoto(
            modelURL: model, input: prepared, scale: options.scale, useTTA: options.useTTA,
            checkCancellation: { try self.checkCancellation() }
        ) { fraction in
            progress(ProgressUpdate(fraction: 0.1 + 0.82 * fraction, stage: stage,
                                    detail: String(format: "Core ML · %.1f%%", fraction * 100)))
        }
        try checkCancellation()
        guard result.image.width == plan.finalWidth, result.image.height == plan.finalHeight else {
            throw ProcessorError.outputValidationFailed("超分图片尺寸与目标不符")
        }
        let rate = result.seconds / features.megapixels
        let key = AIUpscaleCostKey(options: options, scale: options.scale, tools: nil)
        progress(ProgressUpdate(fraction: 0.92, stage: stage,
            detail: String(format: "Core ML · 推理 %.2f 秒（%.3f 秒/MP）", result.seconds, rate),
            aiCostSample: AIUpscaleCostSample(key: key, secondsPerInputMegapixel: rate)))
        progress(ProgressUpdate(fraction: 0.93, stage: audit, detail: "检查尺寸、空白、透明、结构失配与重复拼块"))
        let fallback = options.imageOutputFormat == .jpeg && result.image.hasAlpha
        let format: ImageOutputFormat = fallback ? .png : options.imageOutputFormat
        let output = workRoot.appendingPathComponent("output").appendingPathExtension(format.fileExtension)
        if features.hasLocationData && !options.preserveLocation {
            progress(ProgressUpdate(fraction: 0.93, stage: "拍摄信息", detail: "原图包含位置，但未写入位置字段；可开启“包含位置”。", kind: .log, input: input))
        }
        if fallback {
            progress(ProgressUpdate(fraction: 0.93, stage: "图片编码", detail: "含透明像素，JPEG 已改存 PNG", kind: .log, input: input))
        }
        let quality = try autoreleasepool {
            let image = try result.image.cgImage(in: features.workingColorSpace)
            let auditStart = PhotoPerformance.now
            let metrics = try ImageQualityAuditor.audit(input: prepared, rendered: image, profile: .faithful)
            PhotoPerformance.record("audit", since: auditStart)
            try checkCancellation()
            progress(ProgressUpdate(fraction: 0.95, stage: "图片编码", detail: format.title))
            let encoding = PhotoPerformance.now
            try ImageOutputEncoder.write(image, to: output, format: format, quality: options.imageOutputQuality,
                                         capture: features.capture, preserveLocation: options.preserveLocation)
            PhotoPerformance.record("encode", since: encoding)
            return metrics
        }
        try checkCancellation()
        let validation = PhotoPerformance.now
        let expectsAlpha = result.image.hasAlpha
        try validateImageOutputMetadata(output, expectedWidth: plan.finalWidth, expectedHeight: plan.finalHeight)
        if format == .png {
            try await validateImageDecodability(output, ffmpeg: ffmpeg)
        }
        if format != .png || expectsAlpha {
            try ImageOutputEncoder.validateEncoded(output, expectedWidth: plan.finalWidth,
                                                   expectedHeight: plan.finalHeight, expectsAlpha: expectsAlpha)
        }
        PhotoPerformance.record("validate", since: validation)
        try checkCancellation()
        progress(ProgressUpdate(fraction: 0.99, stage: audit, detail: quality.summary, kind: .log))
        return EncodedImageOutput(url: output, format: format, fellBackToPNGForTransparency: fallback,
                                  sourceHasTransparentPixels: options.imageOutputFormat == .png ? nil : expectsAlpha)
    }
}
