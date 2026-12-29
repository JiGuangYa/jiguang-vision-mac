import AppKit
import Foundation
import ImageIO
import Vision

public struct PreviewComparison: Identifiable, Sendable {
    public let id = UUID()
    public let inputName: String
    public let cropKind: String
    public let originalURL: URL
    public let leftURL: URL
    public let rightURL: URL
    public let leftModel: UpscaleModel
    public let rightModel: UpscaleModel
    public let workingDirectory: URL
    public let video: ComparisonVideoRequest?
    public var leftTitle: String { video?.left.title ?? leftModel.title }
    public var rightTitle: String { video?.right.title ?? rightModel.title }

    public init(
        inputName: String,
        cropKind: String,
        originalURL: URL,
        leftURL: URL,
        rightURL: URL,
        leftModel: UpscaleModel,
        rightModel: UpscaleModel,
        workingDirectory: URL,
        video: ComparisonVideoRequest? = nil
    ) {
        self.inputName = inputName
        self.cropKind = cropKind
        self.originalURL = originalURL
        self.leftURL = leftURL
        self.rightURL = rightURL
        self.leftModel = leftModel
        self.rightModel = rightModel
        self.workingDirectory = workingDirectory
        self.video = video
    }
}

public struct EnginePreviewComparison: Identifiable, Sendable {
    public let id = UUID()
    public let inputName: String
    public let cropKind: String
    public let originalURL: URL
    public let faithfulURL: URL
    public let generativeURL: URL
    public let faithfulModel: UpscaleModel
    public let faithfulModelTitle: String
    public let seed: Int
    public let colorAlignment: GenerativeColorAlignment
    public let workingDirectory: URL

    public init(
        inputName: String,
        cropKind: String,
        originalURL: URL,
        faithfulURL: URL,
        generativeURL: URL,
        faithfulModel: UpscaleModel,
        faithfulModelTitle: String? = nil,
        seed: Int,
        colorAlignment: GenerativeColorAlignment,
        workingDirectory: URL
    ) {
        self.inputName = inputName
        self.cropKind = cropKind
        self.originalURL = originalURL
        self.faithfulURL = faithfulURL
        self.generativeURL = generativeURL
        self.faithfulModel = faithfulModel
        self.faithfulModelTitle = faithfulModelTitle ?? faithfulModel.title
        self.seed = seed
        self.colorAlignment = colorAlignment
        self.workingDirectory = workingDirectory
    }
}

public enum PreviewComparisonGenerator {
    public static func generate(
        input: URL,
        family: VisualContentFamily,
        processor: MediaProcessor,
        parentDirectory: URL? = nil,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> PreviewComparison {
        let parent = parentDirectory ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("jgv-preview-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            progress("寻找人脸或画面主体")
            let crop = try await SmartPreviewCropper.prepare(from: input, in: root)

            let models: (UpscaleModel, UpscaleModel) = family == .illustration
                ? (.general, .animeDetailed)
                : (.general, .fidelity)
            let leftDirectory = root.appendingPathComponent("left", isDirectory: true)
            let rightDirectory = root.appendingPathComponent("right", isDirectory: true)
            try FileManager.default.createDirectory(at: leftDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: rightDirectory, withIntermediateDirectories: true)

            progress("生成左侧：\(models.0.title)")
            let left = try await CameraRAW.withModelInput(crop.url, fromCamera: CameraRAW.isCandidate(input)) {
                try await processor.process(
                    inputs: [crop.url],
                    mode: .imageUpscale,
                    options: previewOptions(model: models.0, outputDirectory: leftDirectory)
                ) { _ in }
            }
            guard let leftURL = left.first else { throw PreviewError.noOutput }

            progress("生成右侧：\(models.1.title)")
            let right = try await CameraRAW.withModelInput(crop.url, fromCamera: CameraRAW.isCandidate(input)) {
                try await processor.process(
                    inputs: [crop.url],
                    mode: .imageUpscale,
                    options: previewOptions(model: models.1, outputDirectory: rightDirectory)
                ) { _ in }
            }
            guard let rightURL = right.first else { throw PreviewError.noOutput }

            progress("局部对比已完成")
            return PreviewComparison(
                inputName: input.lastPathComponent,
                cropKind: crop.kind,
                originalURL: crop.url,
                leftURL: leftURL,
                rightURL: rightURL,
                leftModel: models.0,
                rightModel: models.1,
                workingDirectory: root
            )
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private static func previewOptions(model: UpscaleModel, outputDirectory: URL) -> ProcessingOptions {
        ProcessingOptions(
            scale: 4,
            model: model,
            tileSize: 0,
            outputDirectory: outputDirectory,
            useTTA: false
        )
    }
}

public enum EnginePreviewComparisonGenerator {
    public static let cropSize = 128

    public static func generate(
        input: URL,
        faithfulModel: UpscaleModel,
        faithfulCustomModelName: String? = nil,
        seed: Int,
        colorAlignment: GenerativeColorAlignment,
        processor: MediaProcessor,
        parentDirectory: URL? = nil,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> EnginePreviewComparison {
        let parent = parentDirectory ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("jgv-engine-preview-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            progress("寻找人脸或画面主体")
            let crop = try await SmartPreviewCropper.prepare(from: input, in: root, targetSize: cropSize)

            let faithfulDirectory = root.appendingPathComponent("faithful", isDirectory: true)
            let generativeDirectory = root.appendingPathComponent("generative", isDirectory: true)
            try FileManager.default.createDirectory(at: faithfulDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: generativeDirectory, withIntermediateDirectories: true)

            let faithfulTitle = faithfulCustomModelName.map { "\($0)（自定义模型）" } ?? faithfulModel.title
            progress("生成忠实超分：\(faithfulTitle)")
            let faithful = try await CameraRAW.withModelInput(crop.url, fromCamera: CameraRAW.isCandidate(input)) {
                try await processor.process(
                    inputs: [crop.url],
                    mode: .imageUpscale,
                    options: ProcessingOptions(
                        imageEngine: .faithful,
                        scale: 4,
                        model: faithfulModel,
                        customModelName: faithfulCustomModelName,
                        tileSize: 0,
                        outputDirectory: faithfulDirectory,
                        useTTA: false
                    )
                ) { _ in }
            }
            guard let faithfulURL = faithful.first else { throw PreviewError.noOutput }

            progress("生成式重绘：种子 \(seed)")
            let generative = try await processor.process(
                inputs: [crop.url],
                mode: .imageUpscale,
                options: ProcessingOptions(
                    imageEngine: .generative,
                    scale: 4,
                    outputDirectory: generativeDirectory,
                    generativeSeed: seed,
                    generativeColorAlignment: colorAlignment
                )
            ) { update in
                guard update.kind == .stage, !update.detail.isEmpty else { return }
                progress("生成式重绘：\(update.detail)")
            }
            guard let generativeURL = generative.first else { throw PreviewError.noOutput }

            progress("双引擎局部对比已完成")
            return EnginePreviewComparison(
                inputName: input.lastPathComponent,
                cropKind: crop.kind,
                originalURL: crop.url,
                faithfulURL: faithfulURL,
                generativeURL: generativeURL,
                faithfulModel: faithfulModel,
                faithfulModelTitle: faithfulTitle,
                seed: seed,
                colorAlignment: colorAlignment,
                workingDirectory: root
            )
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }
}

public enum SmartPreviewCropper {
    fileprivate static func prepare(from input: URL, in directory: URL, targetSize: Int = 320) async throws -> (url: URL, kind: String) {
        let worker = Task.detached(priority: .userInitiated) {
            try makeCrop(from: input, in: directory, targetSize: targetSize)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private static func previewImage(at input: URL) throws -> CGImage {
        if CameraRAW.isCandidate(input) {
            return try CameraRAW.render(at: input, maximumPixelDimension: 2048).image
        }
        guard let source = CGImageSourceCreateWithURL(input as CFURL, nil) else {
            throw PreviewError.cannotReadImage
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2048,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw PreviewError.cannotReadImage
        }
        return cgImage
    }

    public static func makeCrop(
        from input: URL,
        in directory: URL,
        targetSize: Int = 320
    ) throws -> (url: URL, kind: String) {
        guard (64...512).contains(targetSize) else { throw PreviewError.invalidCropSize }
        let cgImage = try previewImage(at: input)
        try Task.checkCancellation()
        let focus = focusRegion(in: cgImage)
        try Task.checkCancellation()
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        // Vision coordinates are normalized independently on each axis. A square
        // there is not a pixel square in a landscape or portrait image.
        let sourceRect = squareRegion(
            around: NSRect(x: focus.rect.minX * image.size.width,
                           y: focus.rect.minY * image.size.height,
                           width: focus.rect.width * image.size.width,
                           height: focus.rect.height * image.size.height),
            imageSize: image.size,
            margin: focus.margin
        )
        if CameraRAW.isCandidate(input) {
            let output = directory.appendingPathComponent("preview-source.png")
            try CameraRAW.writeCrop(cgImage, sourceRect: sourceRect, side: targetSize, to: output)
            return (output, focus.kind)
        }
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetSize,
            pixelsHigh: targetSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { throw PreviewError.cannotCreateCrop }

        NSGraphicsContext.saveGraphicsState()
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            NSGraphicsContext.restoreGraphicsState()
            throw PreviewError.cannotCreateCrop
        }
        NSGraphicsContext.current = context
        NSColor.black.setFill()
        NSRect(x: 0, y: 0, width: targetSize, height: targetSize).fill()
        image.draw(
            in: NSRect(x: 0, y: 0, width: targetSize, height: targetSize),
            from: sourceRect,
            operation: .copy,
            fraction: 1
        )
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw PreviewError.cannotCreateCrop
        }
        let output = directory.appendingPathComponent("preview-source.png")
        try data.write(to: output, options: .atomic)
        return (output, focus.kind)
    }

    private static func focusRegion(in image: CGImage) -> (rect: CGRect, margin: CGFloat, kind: String) {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let faceRequest = VNDetectFaceRectanglesRequest()
        if (try? handler.perform([faceRequest])) != nil,
           let face = faceRequest.results?.max(by: { area($0.boundingBox) < area($1.boundingBox) }) {
            return (face.boundingBox, 2.0, "人脸区域")
        }

        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        if (try? handler.perform([saliencyRequest])) != nil,
           let object = saliencyRequest.results?.first?.salientObjects?.max(by: { area($0.boundingBox) < area($1.boundingBox) }) {
            return (object.boundingBox, 1.45, "显著主体区域")
        }
        return (CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6), 1, "画面中心区域")
    }

    private static func squareRegion(around rect: CGRect, imageSize: CGSize, margin: CGFloat) -> CGRect {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let shortestSide = min(imageSize.width, imageSize.height)
        let side = min(shortestSide, max(shortestSide * 0.24, max(rect.width, rect.height) * margin))
        let originX = min(max(0, center.x - side / 2), imageSize.width - side)
        let originY = min(max(0, center.y - side / 2), imageSize.height - side)
        return CGRect(x: originX, y: originY, width: side, height: side)
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }
}

private enum PreviewError: LocalizedError {
    case cannotReadImage
    case cannotCreateCrop
    case invalidCropSize
    case noOutput

    var errorDescription: String? {
        switch self {
        case .cannotReadImage: return "无法读取预览图片"
        case .cannotCreateCrop: return "无法生成预览裁切区域"
        case .invalidCropSize: return "预览裁切尺寸必须在 64–512 像素之间"
        case .noOutput: return "预览模型没有生成输出"
        }
    }
}
