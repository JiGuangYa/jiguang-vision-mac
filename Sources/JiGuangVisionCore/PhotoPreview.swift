import CoreGraphics
import Foundation

/// Integer source and destination extents of a temporary comparison. Keep
/// the inference tier selected for the full photograph, including no-AI
/// downscaling, and use absolute output coordinates for the grain sequence.
struct PhotoPreviewWindow: Equatable, Sendable {
    let source: PixelRect
    let output: PixelRect
    let rowWidth: Int
    let skipsInference: Bool

    init(patch: PixelRect, in kept: PixelRect, plan: ImageTargetPlan) throws {
        func edges(_ from: Int, _ count: Int, in length: Int, to final: Int) -> (Int, Int) {
            func project(_ edge: Int) -> Int { (edge * final + length / 2) / length }
            let start = min(final - 1, project(from))
            return (start, max(1, project(from + count) - start))
        }
        let x = edges(patch.x - kept.x, patch.width, in: kept.width, to: plan.finalWidth)
        let y = edges(patch.y - kept.y, patch.height, in: kept.height, to: plan.finalHeight)
        guard x.1 <= 2048, y.1 <= 2048 else {
            throw ProcessorError.invalidMedia("局部预览的输出范围过大，请减小目标尺寸。")
        }
        source = patch
        output = PixelRect(x: x.0, y: y.0, width: x.1, height: y.1)
        rowWidth = plan.finalWidth
        skipsInference = plan.requestedScale == nil
    }
}

/// The visible patch is exported without capture metadata. Both faithful
/// passes work from the same frozen file, retaining the original fingerprint,
/// EXIF orientation, Vision coordinates, bit depth and JPEG block phase.
struct PhotoPreview: Sendable {
    let original: URL
    let inferenceInput: URL
    let kind: String
    let recipe: ProcessingOptions?

    var outputDescription: String {
        guard let recipe else { return "4 倍局部" }
        var description = recipe.imageOutputSizing == .scale
            ? "\(recipe.scale) 倍局部" : recipe.imageOutputSizing.diagnosticSummary
        if recipe.customModelName != nil { description = "比较内置模型 · " + description }
        if let window = recipe.photoAdjustments.preview {
            description += " · 局部输出 \(window.output.width)×\(window.output.height)"
            if recipe.imageAIStrength == 0 || window.skipsInference { description += " · 未使用 AI" }
        }
        return description
    }

    func options(model: UpscaleModel, directory: URL, custom: String? = nil) -> ProcessingOptions {
        var options = recipe ?? ProcessingOptions(scale: 4)
        options.model = model
        options.customModelName = custom
        options.resolvedCurrentModel = nil
        options.outputDirectory = directory
        return options
    }

    func removeSnapshot() throws {
        if inferenceInput != original { try FileManager.default.removeItem(at: inferenceInput) }
    }

    static func make(input: URL, directory: URL, processor: MediaProcessor, options: ProcessingOptions?,
                     limit: Int = 320, engineComparison: Bool = false) async throws -> Self {
        // Preparation now uses this processor before process() resets it.
        // A cancelled previous preview must not poison the next snapshot.
        processor.resetCancellation()
        try Task.checkCancellation()
        guard var options, options.imageEngine == .faithful else {
            let crop = try await SmartPreviewCropper.prepare(from: input, in: directory, targetSize: limit)
            return Self(original: crop.url, inferenceInput: crop.url, kind: crop.kind, recipe: nil)
        }
        options = options.scopedToQueueInputs([input])
        if engineComparison { options.scale = 4 }
        else { options.scale = max(2, options.scale) }
        if let issue = options.validationIssue(for: .imageUpscale, inputs: [input]) {
            throw ProcessorError.invalidOptions(issue)
        }
        options.imageOutputFormat = options.imageOutputFormat == .tiff ? .tiff : .png
        options.imageCompression = ImageCompression()
        options.outputNaming = OutputNaming(nameTemplate: "preview-{model}")
        options.preserveMetadata = false
        options.preserveLocation = false
        if !options.requiresPhotoFidelityProcessing(for: input), options.imageOutputSizing == .scale,
           options.imageOutputFormat == .png, options.imageColorSpace == .source {
            let crop = try await SmartPreviewCropper.prepare(from: input, in: directory, targetSize: limit)
            return Self(original: crop.url, inferenceInput: crop.url, kind: crop.kind, recipe: options)
        }
        // Pixel-sized and high-depth previews also need the original even
        // when no colour or detail adjustments were selected.
        let snapshot = try processor.frozenFidelitySource(input, in: directory, options: options, forPreview: true)
        try Task.checkCancellation()
        if let animation = try AnimatedImage.read(snapshot), animation.frameCount > 1 {
            throw ProcessorError.invalidMedia("照片局部调整仅支持静态图片，请先选择一张照片。")
        }
        let selection = options.imageProtectionSelections.first { $0.input.standardizedFileURL == input.standardizedFileURL }
        let url = directory.appendingPathComponent("preview-source.png")
        let area = try autoreleasepool {
            let image = try PhotoFidelityProcessor.orientedImage(at: snapshot)
            try Task.checkCancellation()
            let plan = try options.photoAdjustments.plan(for: image, options: options)
            let kept = plan.sourceCrop ?? PixelRect(x: 0, y: 0, width: image.width, height: image.height)
            let chosen = selection?.rectangles.compactMap {
                $0.clipped(to: kept, width: image.width, height: image.height)
            }.first
            let bounded = max(1, min(limit, 2048 * kept.width / plan.finalWidth, 2048 * kept.height / plan.finalHeight))
            let patch = try patch(in: kept, image: image, selection: chosen, crop: options.photoAdjustments.crop, limit: bounded)
            let window = try PhotoPreviewWindow(patch: patch, in: kept, plan: plan)
            let pixels = try options.photoAdjustments.cropped(image, to: patch)
            try ImageOutputEncoder.write(pixels, to: url, format: .png, quality: .standard, capture: nil, preserveLocation: false)
            let kind = chosen == nil ? "画面局部" : "手动保护区局部"
            return (window, "\(kind) · 左上 \(patch.x),\(patch.y) · \(patch.width)×\(patch.height)")
        }
        try Task.checkCancellation()
        options.imageProtectionSelections = selection.map {
            [ImageProtectionSelection(input: snapshot, sourceSHA256: $0.sourceSHA256, rectangles: $0.rectangles)]
        } ?? []
        options.photoAdjustments.preview = area.0
        return Self(original: url, inferenceInput: snapshot, kind: area.1, recipe: options)
    }

    private static func patch(in kept: PixelRect, image: CGImage, selection: ImageProtectionRectangle?,
                              crop: PhotoCrop, limit: Int) throws -> PixelRect {
        let width = min(limit, kept.width), height = min(limit, kept.height)
        var point = CGPoint(x: kept.rect.midX, y: kept.rect.midY)
        if let selection {
            point.x = kept.rect.minX + (selection.x + selection.width / 2) * kept.rect.width
            point.y = kept.rect.minY + (selection.y + selection.height / 2) * kept.rect.height
        } else if crop.isActive && crop.position == .focus {
            point.x = crop.x * Double(image.width)
            point.y = crop.y * Double(image.height)
        } else if !crop.isActive && (kept.width > limit || kept.height > limit) {
            // Saliency/face detection only needs a bounded proxy. Never use
            // its quantized pixels for the actual local model input.
            let factor = min(1, 1024 / max(kept.rect.width, kept.rect.height))
            let w = max(1, Int(kept.rect.width * factor)), h = max(1, Int(kept.rect.height * factor))
            if let source = image.cropping(to: kept.rect),
               let proxy = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                proxy.draw(source, in: CGRect(x: 0, y: 0, width: w, height: h))
                if let small = proxy.makeImage() {
                    let focus = SmartPreviewCropper.focusRegion(in: small).rect
                    point.x = kept.rect.minX + focus.midX * kept.rect.width
                    point.y = kept.rect.minY + (1 - focus.midY) * kept.rect.height
                }
            }
        }
        try Task.checkCancellation()
        return PixelRect(x: min(kept.x + kept.width - width, max(kept.x, Int(point.x - CGFloat(width) / 2))),
                         y: min(kept.y + kept.height - height, max(kept.y, Int(point.y - CGFloat(height) / 2))),
                         width: width, height: height)
    }
}
