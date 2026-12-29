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
              !options.photoAdjustments.isActive,
              options.imageAIStrength == 1, !options.requiresPhotoFidelityProcessing(for: input),
              options.currentModel.inferenceScale(for: options.scale) == options.scale,
              [.jpeg, .heic, .png].contains(options.imageOutputFormat) else { return nil }
        return tools.coreMLModelURL(for: options, inferenceScale: options.scale)
    }

    func encodeCoreMLPhoto(
        input: URL, prepared: URL, model: URL, workRoot: URL, options: ProcessingOptions,
        features: ImageMetadata.Input, plan: ImageTargetPlan, ffmpeg: URL, progress: @escaping ProgressHandler
    ) async throws -> EncodedImageOutput {
        let (encoded, quality, pngValidation) = try await writePhoto(input: input, prepared: prepared, model: model,
            workRoot: workRoot, options: options, features: features, plan: plan, progress: progress)
        // End the render frame (and its CGDataProvider) before a lossy decoder
        // or transparency check allocates another full-resolution raster.
        try checkCancellation()
        let validation = PhotoPerformance.now
        PhotoPerformance.record("beforeValidation", seconds: 0)
        try validateImageOutputMetadata(encoded.url, expectedWidth: plan.finalWidth, expectedHeight: plan.finalHeight)
        if encoded.format == .png && pngValidation == nil {
            try await validateImageDecodability(encoded.url, ffmpeg: ffmpeg)
        }
        if pngValidation == nil {
            try ImageOutputEncoder.validateEncoded(encoded.url, expectedWidth: plan.finalWidth,
                expectedHeight: plan.finalHeight, expectsAlpha: encoded.sourceHasTransparentPixels == true,
                checkedPNG: encoded.format == .png)
        }
        PhotoPerformance.record("validate", seconds: (pngValidation ?? 0) + PhotoPerformance.now - validation)
        try checkCancellation()
        progress(ProgressUpdate(fraction: 0.99, stage: "质量闸门", detail: quality.summary, kind: .log))
        return encoded
    }

    private func writePhoto(
        input: URL, prepared: URL, model: URL, workRoot: URL, options: ProcessingOptions,
        features: ImageMetadata.Input, plan: ImageTargetPlan, progress: @escaping ProgressHandler
    ) async throws -> (EncodedImageOutput, ImageQualityMetrics, TimeInterval?) {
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
        async let quality = auditPhoto(prepared, frame: result.image, space: features.workingColorSpace)
        // Await the same structured child before starting the encode clock
        // when CPU overlap is disabled, including on pre-15.4 systems.
        if !QueueExecutionPolicy.current.allowsOverlap { _ = try await quality }
        progress(ProgressUpdate(fraction: 0.95, stage: "图片编码", detail: format.title))
        try checkCancellation()
        let encoding = PhotoPerformance.now
        let segmented = try autoreleasepool {
            let image = try result.image.cgImage(in: features.workingColorSpace)
            if try format == .png && PhotoPNG.writeIfSupported(
                result.image, image: image, to: output, features: features,
                preserveLocation: options.preserveLocation, check: { try self.checkCancellation() }
            ) {
                return true
            }
            try ImageOutputEncoder.write(image, to: output, format: format, quality: options.imageOutputQuality,
                                         capture: features.capture, preserveLocation: options.preserveLocation,
                                         compression: options.imageCompression)
            return false
        }
        let encodedAt = PhotoPerformance.now
        let (metrics, audited) = try await quality
        // Charge the exact interval intersection to encoding once. Parallel
        // time is a diagnostic, never a second contribution to the total.
        let overlap = max(0, min(encodedAt, audited.upperBound) - max(encoding, audited.lowerBound))
        PhotoPerformance.record("encode", seconds: encodedAt - encoding)
        PhotoPerformance.record("audit", seconds: audited.upperBound - audited.lowerBound - overlap)
        PhotoPerformance.record("auditParallel", seconds: overlap)
        var validation: TimeInterval?
        if segmented {
            try checkCancellation()
            let start = PhotoPerformance.now
            guard try autoreleasepool(invoking: {
                try StagedPNG.validate(output, matching: result.image, checkCancellation: checkCancellation)
            }) else { throw ProcessorError.outputValidationFailed("无法验证无损 PNG 的完整像素") }
            validation = PhotoPerformance.now - start
            PhotoPerformance.record("verifiedRGB", seconds: 0)
        }
        let encoded = EncodedImageOutput(url: output, format: format, fellBackToPNGForTransparency: fallback,
                                         sourceHasTransparentPixels: result.image.hasAlpha)
        return (encoded, metrics, validation)
    }

    private func auditPhoto(
        _ input: URL, frame: CoreMLUpscaleImage, space: CGColorSpace
    ) async throws -> (ImageQualityMetrics, Range<TimeInterval>) {
        try checkCancellation()
        let start = PhotoPerformance.now
        QueueExecutionPolicy.observe?(.audit, 1)
        let metrics = try autoreleasepool {
            try ImageQualityAuditor.audit(input: input, rendered: frame.cgImage(in: space), profile: .faithful)
        }
        return (metrics, start..<PhotoPerformance.now)
    }
}
