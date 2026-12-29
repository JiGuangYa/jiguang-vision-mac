import CoreGraphics
import Foundation

/// The visible patch is exported without capture metadata. Both faithful
/// passes work from the same frozen file, retaining the original fingerprint,
/// EXIF orientation, Vision coordinates, bit depth and JPEG block phase.
struct PhotoPreview: Sendable {
    let original: URL
    let inferenceInput: URL
    let kind: String
    let recipe: ProcessingOptions?

    func options(model: UpscaleModel, directory: URL, custom: String? = nil) -> ProcessingOptions {
        var options = recipe ?? ProcessingOptions(scale: 4)
        options.model = model
        options.customModelName = custom
        options.resolvedCurrentModel = nil
        options.outputDirectory = directory
        return options
    }

    func removeSnapshot() {
        if recipe != nil { try? FileManager.default.removeItem(at: inferenceInput) }
    }

    static func make(input: URL, directory: URL, processor: MediaProcessor, options: ProcessingOptions?,
                     limit: Int = 320, engineComparison: Bool = false) async throws -> Self {
        // Preparation now uses this processor before process() resets it.
        // A cancelled previous preview must not poison the next snapshot.
        processor.resetCancellation()
        try Task.checkCancellation()
        guard var options, options.requiresPhotoFidelityProcessing(for: input) else {
            let crop = try SmartPreviewCropper.makeCrop(from: input, in: directory, targetSize: limit)
            return Self(original: crop.url, inferenceInput: crop.url, kind: crop.kind, recipe: nil)
        }
        if let issue = options.validationIssue(for: .imageUpscale, inputs: [input]) {
            throw ProcessorError.invalidOptions(issue)
        }
        let snapshot = try processor.frozenFidelitySource(input, in: directory, options: options)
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
            let patch = try patch(in: kept, image: image, selection: chosen, crop: options.photoAdjustments.crop, limit: limit)
            let pixels = try options.photoAdjustments.cropped(image, to: patch)
            try ImageOutputEncoder.write(pixels, to: url, format: .png, quality: .standard, capture: nil, preserveLocation: false)
            let region = patch.normalized(width: image.width, height: image.height)
            let crop = PhotoCrop(ratio: .free, position: .focus, x: region.midX, y: region.midY,
                                 width: region.width, height: region.height)
            guard crop.region(width: image.width, height: image.height) == patch else {
                throw ProcessorError.invalidMedia("局部区域未能对齐原图像素，请重新选择。")
            }
            let kind = chosen == nil ? "画面局部" : "手动保护区局部"
            return (crop, "\(kind) · 左上 \(patch.x),\(patch.y) · \(patch.width)×\(patch.height)")
        }
        try Task.checkCancellation()
        options.imageProtectionSelections = selection.map {
            [ImageProtectionSelection(input: snapshot, sourceSHA256: $0.sourceSHA256, rectangles: $0.rectangles)]
        } ?? []
        options.photoAdjustments.crop = area.0
        options.imageOutputSizing = .scale
        if engineComparison { options.scale = 4 }
        else { options.scale = max(2, options.scale) }
        options.imageOutputFormat = options.imageOutputFormat == .tiff ? .tiff : .png
        // Snapshot names are private implementation details. Never present
        // the UUID of a full-size source as the name of a local comparison.
        options.outputNaming = OutputNaming(nameTemplate: "preview-{model}")
        options.preserveMetadata = false
        options.preserveLocation = false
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
