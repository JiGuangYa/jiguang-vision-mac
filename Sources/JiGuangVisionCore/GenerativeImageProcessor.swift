import CoreGraphics
import CoreImage
import CoreML
import Foundation
import ImageIO
import UniformTypeIdentifiers

public final class GenerativeImageProcessor: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (ProgressUpdate) -> Void
    public typealias CancellationCheck = @Sendable () throws -> Void

    private static let tileSize = 512
    private static let tileOverlap = 64
    private static let latentSize = 64
    private static let dinoSize = 448
    private static let scalingFactor: Float = 0.18215
    // The blending canvas stores four Float planes before the final RGBA image is
    // materialized. Keep enough headroom for the four resident Core ML models on
    // a 16 GB unified-memory Mac instead of letting an oversized image page out.
    private static let maximumWorkingPixels = 40_000_000

    private let modelLock = NSLock()
    private var cachedModels: LoadedModels?
    private var cachedModelRoot: URL?

    public init() {}

    public func process(
        input: URL,
        output: URL,
        modelDirectory: URL,
        seed: Int,
        colorAlignment: GenerativeColorAlignment,
        imageColorSpace: ImageColorSpace = .source,
        progress: @escaping ProgressHandler,
        checkCancellation: @escaping CancellationCheck
    ) async throws {
        try await Task.detached(priority: .userInitiated) { [self] in
            try processSynchronously(
                input: input,
                output: output,
                modelDirectory: modelDirectory,
                seed: seed,
                colorAlignment: colorAlignment,
                imageColorSpace: imageColorSpace,
                progress: progress,
                checkCancellation: checkCancellation
            )
        }.value
    }

    private func processSynchronously(
        input: URL,
        output: URL,
        modelDirectory: URL,
        seed: Int,
        colorAlignment: GenerativeColorAlignment,
        imageColorSpace: ImageColorSpace,
        progress: @escaping ProgressHandler,
        checkCancellation: @escaping CancellationCheck
    ) throws {
        try checkCancellation()
        // Reject an oversized input from its header, before decoding it or
        // loading the models.
        guard let pixelSize = Self.pixelSize(at: input) else {
            throw ProcessorError.invalidMedia("无法解码图片：\(input.lastPathComponent)")
        }
        guard Self.workingCanvas(sourceWidth: pixelSize.width, sourceHeight: pixelSize.height) != nil else {
            throw ProcessorError.invalidMedia(Self.oversizedCanvasMessage)
        }
        progress(ProgressUpdate(
            fraction: 0.01,
            stage: "加载生成式模型",
            detail: "首次载入约需 20–30 秒，后续任务会复用内存中的模型"
        ))
        let models = try loadedModels(at: modelDirectory)
        try checkCancellation()

        guard let source = Self.loadOrientedImage(at: input) else {
            throw ProcessorError.invalidMedia("无法解码图片：\(input.lastPathComponent)")
        }
        guard let canvas = Self.workingCanvas(sourceWidth: source.width, sourceHeight: source.height) else {
            throw ProcessorError.invalidMedia(Self.oversizedCanvasMessage)
        }
        let colorSpace = Self.workingColorSpace(for: source, preference: imageColorSpace)
        // Core Image renders straight into the working space, so resampled
        // tiles keep wide-gamut colours.
        let ciContext = CIContext(options: [.cacheIntermediates: false, .outputColorSpace: colorSpace])
        let targetWidth = source.width * 4
        let targetHeight = source.height * 4
        let workingWidth = canvas.width
        let workingHeight = canvas.height
        let workingPixels = workingWidth * workingHeight
        guard let upscaled = Self.scaledImage(source, scale: canvas.scale, context: ciContext) else {
            throw ProcessorError.invalidMedia("无法创建生成式工作画布")
        }

        let horizontal = Self.tilePositions(length: workingWidth)
        let vertical = Self.tilePositions(length: workingHeight)
        let tileCount = horizontal.count * vertical.count
        progress(ProgressUpdate(
            fraction: 0.04,
            stage: "准备生成式重绘",
            detail: "VOSR 0.5B · INT8 Core ML · \(tileCount) 个 512×512 分块"
        ))

        var accumulated = [Float](repeating: 0, count: workingPixels * 3)
        var accumulatedWeights = [Float](repeating: 0, count: workingPixels)
        var tileIndex = 0

        for y in vertical {
            for x in horizontal {
                try checkCancellation()
                tileIndex += 1
                let fraction = 0.05 + 0.88 * Double(tileIndex - 1) / Double(max(tileCount, 1))
                progress(ProgressUpdate(
                    fraction: fraction,
                    stage: "生成式重绘",
                    detail: "分块 \(tileIndex)/\(tileCount) · 全局 seed \(seed)"
                ))
                guard let tile = upscaled.cropping(to: CGRect(x: x, y: y, width: 512, height: 512)) else {
                    throw ProcessorError.invalidMedia("无法读取生成式分块 \(tileIndex)")
                }
                let inputRGBA = try Self.rgbaBytes(from: tile, width: 512, height: 512, colorSpace: colorSpace)
                let generated = try autoreleasepool {
                    try inferTile(
                        tile: tile,
                        inputRGBA: inputRGBA,
                        models: models,
                        seed: seed,
                        originX: x,
                        originY: y,
                        colorSpace: colorSpace,
                        ciContext: ciContext,
                        colorAlignment: colorAlignment,
                        checkCancellation: checkCancellation
                    )
                }
                Self.blend(
                    tile: generated,
                    originX: x,
                    originY: y,
                    canvasWidth: workingWidth,
                    canvasHeight: workingHeight,
                    accumulated: &accumulated,
                    weights: &accumulatedWeights
                )
            }
        }

        try checkCancellation()
        progress(ProgressUpdate(fraction: 0.94, stage: "融合生成分块", detail: "羽化接缝并写入 PNG"))
        guard var generatedImage = Self.makeImage(
            accumulated: accumulated,
            weights: accumulatedWeights,
            width: workingWidth,
            height: workingHeight,
            colorSpace: colorSpace
        ) else {
            throw ProcessorError.invalidMedia("无法合成生成式输出")
        }
        accumulated.removeAll(keepingCapacity: false)
        accumulatedWeights.removeAll(keepingCapacity: false)

        if workingWidth != targetWidth || workingHeight != targetHeight {
            guard let resized = Self.resizeImage(generatedImage, width: targetWidth, height: targetHeight, context: ciContext) else {
                throw ProcessorError.invalidMedia("无法生成目标 4x 尺寸")
            }
            generatedImage = resized
        }
        try Self.writePNG(generatedImage, to: output)
        progress(ProgressUpdate(fraction: 0.98, stage: "校验生成式输出", detail: "检查 4x 尺寸与文件完整性"))
        guard let verification = CGImageSourceCreateWithURL(output as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(verification, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width == targetWidth, height == targetHeight else {
            try? FileManager.default.removeItem(at: output)
            throw ProcessorError.outputValidationFailed("生成式图片尺寸不是预期的 \(targetWidth)×\(targetHeight)")
        }
    }

    private func loadedModels(at root: URL) throws -> LoadedModels {
        modelLock.lock()
        defer { modelLock.unlock() }
        if let cachedModels, cachedModelRoot?.standardizedFileURL == root.standardizedFileURL {
            return cachedModels
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let models = try LoadedModels(
            encoder: Self.loadModel(named: "VOSRSD2Encoder", root: root, configuration: configuration),
            vision: Self.loadModel(named: "VOSRDINOv2BLayer8", root: root, configuration: configuration),
            transformer: Self.loadModel(named: "VOSRDiT05BOneStep", root: root, configuration: configuration),
            decoder: Self.loadModel(named: "VOSRLightDecoderExport", root: root, configuration: configuration)
        )
        cachedModels = models
        cachedModelRoot = root
        return models
    }

    private static func loadModel(named name: String, root: URL, configuration: MLModelConfiguration) throws -> MLModel {
        let compiled = root.appendingPathComponent("\(name).mlmodelc", isDirectory: true)
        if FileManager.default.fileExists(atPath: compiled.path) {
            return try MLModel(contentsOf: compiled, configuration: configuration)
        }
        let package = root.appendingPathComponent("\(name).mlpackage", isDirectory: true)
        guard FileManager.default.fileExists(atPath: package.path) else {
            throw ProcessorError.missingTools("生成式模型不完整：缺少 \(name)")
        }
        let temporaryCompiled = try MLModel.compileModel(at: package)
        return try MLModel(contentsOf: temporaryCompiled, configuration: configuration)
    }

    private func inferTile(
        tile: CGImage,
        inputRGBA: [UInt8],
        models: LoadedModels,
        seed: Int,
        originX: Int,
        originY: Int,
        colorSpace: CGColorSpace,
        ciContext: CIContext,
        colorAlignment: GenerativeColorAlignment,
        checkCancellation: @escaping CancellationCheck
    ) throws -> [Float] {
        let vaeInput = try Self.imageArray(rgba: inputRGBA, size: 512, normalization: .vae)
        let vaeNoise = try Self.spatialNoiseArray(
            dataType: .float32,
            seed: seed,
            stream: 0,
            originX: originX / 8,
            originY: originY / 8
        )
        let latent = try Self.predict(
            model: models.encoder,
            inputs: ["image": vaeInput, "noise": vaeNoise],
            output: "mul_2"
        )
        try checkCancellation()

        guard let dinoImage = Self.resizeImage(tile, width: 448, height: 448, context: ciContext) else {
            throw ProcessorError.invalidMedia("无法准备 DINOv2 输入")
        }
        let dinoRGBA = try Self.rgbaBytes(from: dinoImage, width: 448, height: 448, colorSpace: colorSpace)
        let dinoInput = try Self.imageArray(rgba: dinoRGBA, size: 448, normalization: .dino)
        let features = try Self.predict(model: models.vision, inputs: ["x": dinoInput], output: "slice_2")
        try checkCancellation()

        let latentHalf = try Self.convert(latent, to: .float16)
        let featureHalf = try Self.convert(features, to: .float16)
        let diffusionNoise = try Self.spatialNoiseArray(
            dataType: .float16,
            seed: seed,
            stream: 1,
            originX: originX / 8,
            originY: originY / 8
        )
        let generatedLatent = try Self.predict(
            model: models.transformer,
            inputs: [
                "lq_latent": latentHalf,
                "noise": diffusionNoise,
                "vision_features": featureHalf,
            ],
            output: "sub_1"
        )
        try checkCancellation()

        let decoderInput = try Self.convert(generatedLatent, to: .float32, scale: 1 / Self.scalingFactor)
        let decoded = try Self.predict(model: models.decoder, inputs: ["z": decoderInput], output: "conv2d_33")
        var rgb = try Self.normalizedRGBValues(from: decoded)
        if colorAlignment == .adaptive {
            Self.applyAdaptiveColorAlignment(target: &rgb, sourceRGBA: inputRGBA)
        }
        return rgb
    }

    private static func predict(model: MLModel, inputs: [String: MLMultiArray], output: String) throws -> MLMultiArray {
        let values = inputs.mapValues { MLFeatureValue(multiArray: $0) }
        let provider = try MLDictionaryFeatureProvider(dictionary: values)
        let prediction = try model.prediction(from: provider)
        guard let array = prediction.featureValue(for: output)?.multiArrayValue else {
            throw ProcessorError.invalidMedia("Core ML 输出缺少 \(output)")
        }
        return array
    }

    private enum ImageNormalization {
        case vae
        case dino
    }

    private static func imageArray(rgba: [UInt8], size: Int, normalization: ImageNormalization) throws -> MLMultiArray {
        let plane = size * size
        let array = try MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: .float32)
        let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
        let mean: [Float] = [0.485, 0.456, 0.406]
        let standardDeviation: [Float] = [0.229, 0.224, 0.225]
        for pixel in 0..<plane {
            for channel in 0..<3 {
                let value = Float(rgba[pixel * 4 + channel]) / 255
                switch normalization {
                case .vae:
                    pointer[channel * plane + pixel] = value * 2 - 1
                case .dino:
                    pointer[channel * plane + pixel] = (value - mean[channel]) / standardDeviation[channel]
                }
            }
        }
        return array
    }

    private static func spatialNoiseArray(
        dataType: MLMultiArrayDataType,
        seed: Int,
        stream: Int,
        originX: Int,
        originY: Int
    ) throws -> MLMultiArray {
        let count = 4 * latentSize * latentSize
        let array = try MLMultiArray(shape: [1, 4, 64, 64], dataType: dataType)
        switch dataType {
        case .float16:
            let pointer = array.dataPointer.bindMemory(to: Float16.self, capacity: count)
            for channel in 0..<4 {
                for y in 0..<latentSize {
                    for x in 0..<latentSize {
                        let index = channel * latentSize * latentSize + y * latentSize + x
                        pointer[index] = Float16(spatialGaussian(
                            seed: seed, stream: stream, channel: channel,
                            x: originX + x, y: originY + y
                        ))
                    }
                }
            }
        case .float32:
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            for channel in 0..<4 {
                for y in 0..<latentSize {
                    for x in 0..<latentSize {
                        let index = channel * latentSize * latentSize + y * latentSize + x
                        pointer[index] = Float(Float16(spatialGaussian(
                            seed: seed, stream: stream, channel: channel,
                            x: originX + x, y: originY + y
                        )))
                    }
                }
            }
        default:
            throw ProcessorError.invalidMedia("生成式噪声类型不受支持")
        }
        return array
    }

    private static func spatialGaussian(seed: Int, stream: Int, channel: Int, x: Int, y: Int) -> Float {
        var key = UInt64(bitPattern: Int64(seed)) &+ 0x9E3779B97F4A7C15
        key ^= UInt64(stream &+ 1) &* 0xD1B54A32D192ED03
        key ^= UInt64(channel &+ 1) &* 0x94D049BB133111EB
        key ^= UInt64(x &+ 1) &* 0xBF58476D1CE4E5B9
        key ^= UInt64(y &+ 1) &* 0x632BE59BD9B4E019
        let first = splitMix64(key)
        let second = splitMix64(first)
        let denominator = 9_007_199_254_740_992.0
        let u1 = max((Double(first >> 11) + 0.5) / denominator, Double.leastNonzeroMagnitude)
        let u2 = (Double(second >> 11) + 0.5) / denominator
        return Float(sqrt(-2 * log(u1)) * cos(2 * Double.pi * u2))
    }

    private static func splitMix64(_ value: UInt64) -> UInt64 {
        var z = value &+ 0x9E3779B97F4A7C15
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    private static func convert(
        _ source: MLMultiArray,
        to dataType: MLMultiArrayDataType,
        scale: Float = 1
    ) throws -> MLMultiArray {
        let values = try CoreMLTensor.floatValues(of: source)
        let output = try MLMultiArray(shape: source.shape, dataType: dataType)
        switch dataType {
        case .float16:
            let destination = output.dataPointer.bindMemory(to: Float16.self, capacity: values.count)
            for index in values.indices { destination[index] = Float16(values[index] * scale) }
        case .float32:
            let destination = output.dataPointer.bindMemory(to: Float.self, capacity: values.count)
            for index in values.indices { destination[index] = values[index] * scale }
        default:
            throw ProcessorError.invalidMedia("Core ML 张量转换类型不受支持")
        }
        return output
    }

    /// The decoder's 3×512×512 output as interleaved RGB in 0...1. A tile
    /// of another size or with non-finite values fails the image instead of
    /// being blended in as a flat or black patch.
    private static func normalizedRGBValues(from array: MLMultiArray) throws -> [Float] {
        let plane = 512 * 512
        let shape = array.shape.map(\.intValue)
        guard shape.count >= 3, Array(shape.suffix(3)) == [3, 512, 512], shape.dropLast(3).allSatisfy({ $0 == 1 }) else {
            throw ProcessorError.invalidMedia("生成式解码器输出尺寸不是 3×512×512：\(shape)")
        }
        let values = try CoreMLTensor.floatValues(of: array)
        guard values.allSatisfy(\.isFinite) else {
            throw ProcessorError.invalidMedia("生成式解码器输出包含无效数值")
        }
        var interleaved = [Float](repeating: 0, count: plane * 3)
        for pixel in 0..<plane {
            interleaved[pixel * 3] = normalizedDecodedValue(values[pixel])
            interleaved[pixel * 3 + 1] = normalizedDecodedValue(values[plane + pixel])
            interleaved[pixel * 3 + 2] = normalizedDecodedValue(values[plane * 2 + pixel])
        }
        return interleaved
    }

    @inline(__always)
    private static func normalizedDecodedValue(_ value: Float) -> Float {
        min(1, max(0, value * 0.5 + 0.5))
    }

    private static func applyAdaptiveColorAlignment(target: inout [Float], sourceRGBA: [UInt8]) {
        let pixels = 512 * 512
        var targetMean = [Float](repeating: 0, count: 3)
        var sourceMean = [Float](repeating: 0, count: 3)
        for pixel in 0..<pixels {
            for channel in 0..<3 {
                targetMean[channel] += target[pixel * 3 + channel]
                sourceMean[channel] += Float(sourceRGBA[pixel * 4 + channel]) / 255
            }
        }
        for channel in 0..<3 {
            targetMean[channel] /= Float(pixels)
            sourceMean[channel] /= Float(pixels)
        }
        var targetVariance = [Float](repeating: 0, count: 3)
        var sourceVariance = [Float](repeating: 0, count: 3)
        for pixel in 0..<pixels {
            for channel in 0..<3 {
                let targetDelta = target[pixel * 3 + channel] - targetMean[channel]
                let sourceDelta = Float(sourceRGBA[pixel * 4 + channel]) / 255 - sourceMean[channel]
                targetVariance[channel] += targetDelta * targetDelta
                sourceVariance[channel] += sourceDelta * sourceDelta
            }
        }
        let denominator = Float(max(1, pixels - 1))
        let targetDeviation = targetVariance.map { sqrt($0 / denominator) + 1e-5 }
        let sourceDeviation = sourceVariance.map { sqrt($0 / denominator) + 1e-5 }
        for pixel in 0..<pixels {
            for channel in 0..<3 {
                let value = (target[pixel * 3 + channel] - targetMean[channel]) /
                    targetDeviation[channel] * sourceDeviation[channel] + sourceMean[channel]
                target[pixel * 3 + channel] = min(1, max(0, value))
            }
        }
    }

    private static func blend(
        tile: [Float],
        originX: Int,
        originY: Int,
        canvasWidth: Int,
        canvasHeight: Int,
        accumulated: inout [Float],
        weights: inout [Float]
    ) {
        let horizontalWeights = (0..<tileSize).map {
            blendWeight(local: $0, origin: originX, length: canvasWidth)
        }
        for localY in 0..<512 {
            let canvasY = originY + localY
            let yWeight = blendWeight(local: localY, origin: originY, length: canvasHeight)
            for localX in 0..<512 {
                let canvasX = originX + localX
                let weight = yWeight * horizontalWeights[localX]
                let canvasPixel = canvasY * canvasWidth + canvasX
                let tilePixel = localY * 512 + localX
                weights[canvasPixel] += weight
                accumulated[canvasPixel * 3] += tile[tilePixel * 3] * weight
                accumulated[canvasPixel * 3 + 1] += tile[tilePixel * 3 + 1] * weight
                accumulated[canvasPixel * 3 + 2] += tile[tilePixel * 3 + 2] * weight
            }
        }
    }

    private static func blendWeight(local: Int, origin: Int, length: Int) -> Float {
        var weight: Float = 1
        if origin > 0 && local < tileOverlap {
            let phase = Float(local + 1) / Float(tileOverlap + 1)
            weight *= 0.5 - 0.5 * cos(.pi * phase)
        }
        if origin + tileSize < length && local >= tileSize - tileOverlap {
            let phase = Float(tileSize - local) / Float(tileOverlap + 1)
            weight *= 0.5 - 0.5 * cos(.pi * phase)
        }
        return max(weight, 1e-4)
    }

    public static func tilePositions(length: Int) -> [Int] {
        guard length > tileSize else { return [0] }
        let step = tileSize - tileOverlap
        var positions = Array(Swift.stride(from: 0, through: length - tileSize, by: step))
        if positions.last != length - tileSize { positions.append(length - tileSize) }
        return positions
    }

    private static func makeImage(
        accumulated: [Float],
        weights: [Float],
        width: Int,
        height: Int,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        guard width > 0,
              height > 0,
              width <= Int.max / height else { return nil }
        let pixelCount = width * height
        guard pixelCount <= Int.max / 4,
              pixelCount <= Int.max / 3,
              accumulated.count >= pixelCount * 3,
              weights.count >= pixelCount else { return nil }

        let byteCount = pixelCount * 4
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<UInt8>.alignment
        )
        let rgba = storage.bindMemory(to: UInt8.self, capacity: byteCount)
        rgba.initialize(repeating: 255, count: byteCount)
        for pixel in 0..<pixelCount {
            let weight = max(weights[pixel], 1e-6)
            for channel in 0..<3 {
                let value = min(1, max(0, accumulated[pixel * 3 + channel] / weight))
                rgba[pixel * 4 + channel] = UInt8((value * 255).rounded())
            }
        }

        let data = Data(
            bytesNoCopy: storage,
            count: byteCount,
            deallocator: .custom { pointer, _ in pointer.deallocate() }
        )
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// The RGB space tiles are generated in: the source's own, so Display P3
    /// and other wide-gamut colours are not clipped to sRGB. Grayscale, CMYK,
    /// indexed and HDR (extended-range or PQ/HLG) sources use sRGB or
    /// Display P3, which 8-bit tiles can represent.
    public static func workingColorSpace(for image: CGImage) -> CGColorSpace {
        workingColorSpace(for: image, preference: .source)
    }

    public static func workingColorSpace(for image: CGImage, preference: ImageColorSpace) -> CGColorSpace {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard preference == .source else { return srgb }
        guard let space = image.colorSpace, space.model == .rgb else { return srgb }
        if CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space) {
            return CGColorSpace(name: CGColorSpace.displayP3) ?? srgb
        }
        return space.supportsOutput ? space : srgb
    }

    /// Premultiplied 8-bit RGBA of `image` drawn at the given size in `colorSpace`.
    public static func rgbaBytes(from image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ProcessorError.invalidMedia("无法创建图片像素缓冲区")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    private static let oversizedCanvasMessage = "生成式工作画布过大（最多约 4000 万像素）；请先裁切图片"

    /// The canvas tiles are generated on: at least 4x, and at least 512
    /// pixels on the short side. Nil when it would exceed the working limit.
    public static func workingCanvas(sourceWidth: Int, sourceHeight: Int) -> (scale: Int, width: Int, height: Int)? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        let scale = max(4, Int(ceil(512.0 / Double(min(sourceWidth, sourceHeight)))))
        let (width, widthOverflow) = sourceWidth.multipliedReportingOverflow(by: scale)
        let (height, heightOverflow) = sourceHeight.multipliedReportingOverflow(by: scale)
        guard !widthOverflow, !heightOverflow else { return nil }
        let (pixels, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow, pixels <= maximumWorkingPixels else { return nil }
        return (scale, width, height)
    }

    /// Stored pixel size from the image header, without decoding pixels.
    private static func pixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    private static func loadOrientedImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(width, height),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func scaledImage(_ image: CGImage, scale: Int, context: CIContext) -> CGImage? {
        let source = CIImage(cgImage: image)
        let transformed = source.transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
        return context.createCGImage(transformed, from: transformed.extent.integral)
    }

    private static func resizeImage(_ image: CGImage, width: Int, height: Int, context: CIContext) -> CGImage? {
        let source = CIImage(cgImage: image)
        let transform = CGAffineTransform(
            scaleX: CGFloat(width) / source.extent.width,
            y: CGFloat(height) / source.extent.height
        )
        let transformed = source.transformed(by: transform)
        return context.createCGImage(transformed, from: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private static func writePNG(_ image: CGImage, to output: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            output as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw ProcessorError.invalidMedia("无法创建 PNG 输出")
        }
        // The encoder adds the shooting information the user wants to keep.
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ProcessorError.invalidMedia("PNG 写入失败")
        }
    }
}

private struct LoadedModels: @unchecked Sendable {
    let encoder: MLModel
    let vision: MLModel
    let transformer: MLModel
    let decoder: MLModel
}
