import CoreGraphics
import Foundation
import ImageIO

public enum ImageQualityProfile: String, Sendable {
    case faithful
    case generative
}

public struct ImageQualityMetrics: Sendable, Equatable {
    public let sampleWidth: Int
    public let sampleHeight: Int
    public let inputVisibleFraction: Double
    public let outputVisibleFraction: Double
    public let alphaMeanAbsoluteError: Double
    public let inputLumaMean: Double
    public let outputLumaMean: Double
    public let inputLumaStandardDeviation: Double
    public let outputLumaStandardDeviation: Double
    public let rgbMeanAbsoluteError: Double
    public let lumaCorrelation: Double
    public let gradientCorrelation: Double
    public let inputHalfPeriodicity: Double
    public let outputHalfPeriodicity: Double

    public init(
        sampleWidth: Int,
        sampleHeight: Int,
        inputVisibleFraction: Double,
        outputVisibleFraction: Double,
        alphaMeanAbsoluteError: Double,
        inputLumaMean: Double,
        outputLumaMean: Double,
        inputLumaStandardDeviation: Double,
        outputLumaStandardDeviation: Double,
        rgbMeanAbsoluteError: Double,
        lumaCorrelation: Double,
        gradientCorrelation: Double,
        inputHalfPeriodicity: Double,
        outputHalfPeriodicity: Double
    ) {
        self.sampleWidth = sampleWidth
        self.sampleHeight = sampleHeight
        self.inputVisibleFraction = inputVisibleFraction
        self.outputVisibleFraction = outputVisibleFraction
        self.alphaMeanAbsoluteError = alphaMeanAbsoluteError
        self.inputLumaMean = inputLumaMean
        self.outputLumaMean = outputLumaMean
        self.inputLumaStandardDeviation = inputLumaStandardDeviation
        self.outputLumaStandardDeviation = outputLumaStandardDeviation
        self.rgbMeanAbsoluteError = rgbMeanAbsoluteError
        self.lumaCorrelation = lumaCorrelation
        self.gradientCorrelation = gradientCorrelation
        self.inputHalfPeriodicity = inputHalfPeriodicity
        self.outputHalfPeriodicity = outputHalfPeriodicity
    }

    public var summary: String {
        String(
            format: "结构 %.3f · 边缘 %.3f · RGB 误差 %.1f%% · 周期性 %.3f→%.3f · 可见像素 %.1f%%→%.1f%%",
            lumaCorrelation,
            gradientCorrelation,
            rgbMeanAbsoluteError * 100,
            inputHalfPeriodicity,
            outputHalfPeriodicity,
            inputVisibleFraction * 100,
            outputVisibleFraction * 100
        )
    }
}

public enum ImageQualityAuditError: LocalizedError, Equatable {
    case cannotDecode(String)
    case cannotCreateSample

    public var errorDescription: String? {
        switch self {
        case .cannotDecode(let name): return "无法解码质量审计图片：\(name)"
        case .cannotCreateSample: return "无法建立图片质量审计缩略图"
        }
    }
}

public enum ImageQualityAuditor {
    private static let sampleMaximum = 192

    public static func audit(
        input: URL,
        output: URL,
        profile: ImageQualityProfile
    ) throws -> ImageQualityMetrics {
        // Standalone audits must not pass a decodable preview of a broken
        // file. Staged production callers already perform their own full decode.
        try autoreleasepool {
            let ext = output.pathExtension.lowercased()
            if ext == "png", try StagedPNG.validate(output, checkCancellation: { try Task.checkCancellation() }) { return }
            if ["png", "jpg", "jpeg", "heic"].contains(ext) {
                guard let properties = ImageMetadata.sourceProperties(at: output),
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int else {
                    throw ImageQualityAuditError.cannotDecode(output.lastPathComponent)
                }
                try ImageOutputEncoder.validateEncoded(output, expectedWidth: width, expectedHeight: height, expectsAlpha: false)
            }
        }
        return try auditDecoded(input: input, output: output, profile: profile)
    }

    static func auditDecoded(input: URL, output: URL, profile: ImageQualityProfile) throws -> ImageQualityMetrics {
        let metrics = try analyze(input: input, output: output)
        if let issue = validationIssue(for: metrics, profile: profile) {
            throw ProcessorError.outputValidationFailed(issue)
        }
        return metrics
    }

    public static func analyze(input: URL, output: URL) throws -> ImageQualityMetrics {
        try autoreleasepool {
            try analyze(inputImage: orientedThumbnail(at: input), outputImage: orientedThumbnail(at: output))
        }
    }

    static func audit(input: URL, rendered: CGImage, profile: ImageQualityProfile) throws -> ImageQualityMetrics {
        let metrics = try analyze(inputImage: orientedThumbnail(at: input), outputImage: rendered)
        if let issue = validationIssue(for: metrics, profile: profile) {
            throw ProcessorError.outputValidationFailed(issue)
        }
        return metrics
    }

    private static func analyze(inputImage: CGImage, outputImage: CGImage) throws -> ImageQualityMetrics {
        // Compare both images in the source's working RGB space. Drawing a P3
        // source and an untagged engine output into separate implicit spaces
        // makes the audit report a false colour shift.
        let comparisonSpace: CGColorSpace
        if let sourceSpace = inputImage.colorSpace, sourceSpace.model == .rgb,
           sourceSpace.isWideGamutRGB {
            comparisonSpace = sourceSpace
        } else {
            comparisonSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }
        let aspect = Double(inputImage.width) / Double(max(1, inputImage.height))
        let sampleWidth: Int
        let sampleHeight: Int
        if aspect >= 1 {
            sampleWidth = sampleMaximum
            sampleHeight = max(16, Int((Double(sampleMaximum) / aspect).rounded()))
        } else {
            sampleHeight = sampleMaximum
            sampleWidth = max(16, Int((Double(sampleMaximum) * aspect).rounded()))
        }
        let inputPixels = try sampledPixels(from: inputImage, width: sampleWidth, height: sampleHeight, colorSpace: comparisonSpace)
        let outputPixels = try sampledPixels(from: outputImage, width: sampleWidth, height: sampleHeight, colorSpace: comparisonSpace)
        let count = sampleWidth * sampleHeight

        var inputLuma = [Double]()
        var outputLuma = [Double]()
        inputLuma.reserveCapacity(count)
        outputLuma.reserveCapacity(count)
        var inputRGB = [Double]()
        var outputRGB = [Double]()
        inputRGB.reserveCapacity(count * 3)
        outputRGB.reserveCapacity(count * 3)
        var inputVisible = 0
        var outputVisible = 0
        var alphaError = 0.0

        for index in 0..<count {
            let offset = index * 4
            let inputAlpha = Double(inputPixels[offset + 3]) / 255
            let outputAlpha = Double(outputPixels[offset + 3]) / 255
            if inputAlpha >= 0.0625 { inputVisible += 1 }
            if outputAlpha >= 0.0625 { outputVisible += 1 }
            alphaError += abs(inputAlpha - outputAlpha)

            let inputRed = compositedComponent(inputPixels[offset], alpha: inputAlpha)
            let inputGreen = compositedComponent(inputPixels[offset + 1], alpha: inputAlpha)
            let inputBlue = compositedComponent(inputPixels[offset + 2], alpha: inputAlpha)
            let outputRed = compositedComponent(outputPixels[offset], alpha: outputAlpha)
            let outputGreen = compositedComponent(outputPixels[offset + 1], alpha: outputAlpha)
            let outputBlue = compositedComponent(outputPixels[offset + 2], alpha: outputAlpha)
            inputRGB.append(inputRed)
            inputRGB.append(inputGreen)
            inputRGB.append(inputBlue)
            outputRGB.append(outputRed)
            outputRGB.append(outputGreen)
            outputRGB.append(outputBlue)
            inputLuma.append(0.2126 * inputRed + 0.7152 * inputGreen + 0.0722 * inputBlue)
            outputLuma.append(0.2126 * outputRed + 0.7152 * outputGreen + 0.0722 * outputBlue)
        }

        let inputStats = moments(inputLuma)
        let outputStats = moments(outputLuma)
        let inputGradients = gradients(inputLuma, width: sampleWidth, height: sampleHeight)
        let outputGradients = gradients(outputLuma, width: sampleWidth, height: sampleHeight)
        return ImageQualityMetrics(
            sampleWidth: sampleWidth,
            sampleHeight: sampleHeight,
            inputVisibleFraction: Double(inputVisible) / Double(count),
            outputVisibleFraction: Double(outputVisible) / Double(count),
            alphaMeanAbsoluteError: alphaError / Double(count),
            inputLumaMean: inputStats.mean,
            outputLumaMean: outputStats.mean,
            inputLumaStandardDeviation: inputStats.standardDeviation,
            outputLumaStandardDeviation: outputStats.standardDeviation,
            rgbMeanAbsoluteError: meanAbsoluteError(inputRGB, outputRGB),
            lumaCorrelation: correlation(
                inputLuma,
                outputLuma,
                lhsMean: inputStats.mean,
                rhsMean: outputStats.mean
            ),
            gradientCorrelation: correlation(inputGradients, outputGradients),
            inputHalfPeriodicity: halfPeriodicity(inputRGB, width: sampleWidth, height: sampleHeight),
            outputHalfPeriodicity: halfPeriodicity(outputRGB, width: sampleWidth, height: sampleHeight)
        )
    }

    public static func validationIssue(
        for metrics: ImageQualityMetrics,
        profile: ImageQualityProfile
    ) -> String? {
        if metrics.inputVisibleFraction >= 0.08,
           metrics.outputVisibleFraction < max(0.02, metrics.inputVisibleFraction * 0.35) {
            return String(format: "输出几乎完全透明（可见像素 %.1f%%）", metrics.outputVisibleFraction * 100)
        }
        if metrics.inputVisibleFraction >= 0.2, metrics.alphaMeanAbsoluteError > 0.48 {
            return String(format: "输出透明区域与原图严重不一致（差异 %.1f%%）", metrics.alphaMeanAbsoluteError * 100)
        }
        if metrics.inputLumaStandardDeviation >= 0.025,
           metrics.outputLumaStandardDeviation < 0.006 {
            return "输出接近纯色或空白，原图结构没有保留下来"
        }
        let meanShift = abs(metrics.inputLumaMean - metrics.outputLumaMean)
        if meanShift > 0.38, metrics.lumaCorrelation < 0.45 {
            return String(format: "输出出现异常整体明暗偏移（%.1f%%）", meanShift * 100)
        }

        let periodicityIncrease = metrics.outputHalfPeriodicity - metrics.inputHalfPeriodicity
        if metrics.outputHalfPeriodicity > 0.88, periodicityIncrease > 0.24 {
            return String(
                format: "检测到疑似重复网格或周期性拼块（周期性增加 %.1f%%）", periodicityIncrease * 100
            )
        }

        switch profile {
        case .faithful:
            if metrics.lumaCorrelation < 0.34, metrics.rgbMeanAbsoluteError > 0.18 {
                return String(
                    format: "忠实超分与原图结构不一致（相关度 %.2f、颜色误差 %.1f%%）",
                    metrics.lumaCorrelation,
                    metrics.rgbMeanAbsoluteError * 100
                )
            }
            if metrics.gradientCorrelation < 0.08,
               metrics.lumaCorrelation < 0.52,
               metrics.rgbMeanAbsoluteError > 0.17 {
                return String(
                    format: "忠实超分边缘结构异常（边缘相关度 %.2f）",
                    metrics.gradientCorrelation
                )
            }
        case .generative:
            if metrics.lumaCorrelation < 0.06, metrics.rgbMeanAbsoluteError > 0.36 {
                return String(
                    format: "生成式结果与原图主体完全失配（相关度 %.2f、颜色误差 %.1f%%）",
                    metrics.lumaCorrelation,
                    metrics.rgbMeanAbsoluteError * 100
                )
            }
        }
        return nil
    }

    public static func orientation(at url: URL) -> Int {
        if CameraRAW.isCandidate(url) { return (try? CameraRAW.Negative(url).orientation) ?? 1 }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return 1
        }
        return (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    }

    public static func orientedPixelSize(at url: URL) throws -> (width: Int, height: Int) {
        if CameraRAW.isCandidate(url) { return try CameraRAW.Negative(url).orientedSize }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw ImageQualityAuditError.cannotDecode(url.lastPathComponent)
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return orientedPixelSize(
            width: width.intValue,
            height: height.intValue,
            orientation: orientation
        )
    }

    public static func orientedPixelSize(
        width: Int,
        height: Int,
        orientation: Int
    ) -> (width: Int, height: Int) {
        [5, 6, 7, 8].contains(orientation) ? (height, width) : (width, height)
    }

    public static func hasNonSRGBColorProfile(at url: URL) -> Bool {
        ImageMetadata.colorInfo(at: url).nonSRGB
    }

    public static func writeOrientationNormalizedPNG(
        from sourceURL: URL, to destinationURL: URL,
        colorSpace: CGColorSpace? = nil
    ) throws {
        if CameraRAW.isCandidate(sourceURL) {
            return try CameraRAW.writePNG(from: sourceURL, to: destinationURL, colorSpace: colorSpace)
        }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let rawWidth = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let rawHeight = properties[kCGImagePropertyPixelHeight] as? NSNumber else {
            throw ImageQualityAuditError.cannotDecode(sourceURL.lastPathComponent)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(rawWidth.intValue, rawHeight.intValue),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let destination = CGImageDestinationCreateWithURL(
                destinationURL as CFURL,
                "public.png" as CFString,
                1,
                nil
              ) else {
            throw ImageQualityAuditError.cannotCreateSample
        }
        let workingSpace = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let workingSpace,
              let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: workingSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { throw ImageQualityAuditError.cannotCreateSample }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let normalized = context.makeImage() else { throw ImageQualityAuditError.cannotCreateSample }
        var outputProperties = properties
        ImageMetadata.removeOrientationValues(&outputProperties)
        // Intermediate normalized pixels are never the metadata source for the
        // final encoder. Drop location here so it cannot be reintroduced by a
        // codec that merges metadata from the staged PNG.
        ImageMetadata.removeLocationValues(&outputProperties)
        outputProperties.removeValue(forKey: kCGImagePropertyProfileName)
        outputProperties[kCGImagePropertyOrientation] = 1
        outputProperties[kCGImagePropertyPixelWidth] = image.width
        outputProperties[kCGImagePropertyPixelHeight] = image.height
        CGImageDestinationAddImage(destination, normalized, outputProperties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageQualityAuditError.cannotCreateSample
        }
    }

    private static func orientedThumbnail(at url: URL) throws -> CGImage {
        if CameraRAW.isCandidate(url) {
            return try CameraRAW.render(at: url, maximumPixelDimension: sampleMaximum).image
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ImageQualityAuditError.cannotDecode(url.lastPathComponent)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: sampleMaximum,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw ImageQualityAuditError.cannotDecode(url.lastPathComponent)
        }
        return image
    }

    private static func sampledPixels(from image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace? = nil) throws -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let colorSpace,
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw ImageQualityAuditError.cannotCreateSample }
            context.interpolationQuality = .high
            let drawable = image.bitsPerComponent == 8
                ? ImageMetadata.retaggedImage(image, as: colorSpace)
                : (image.copy(colorSpace: colorSpace) ?? image)
            context.draw(drawable, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return pixels
    }

    @inline(__always)
    private static func compositedComponent(_ value: UInt8, alpha: Double) -> Double {
        let background = 0.5
        guard alpha > 0.0001 else { return background }
        let premultiplied = Double(value) / 255
        let unpremultiplied = min(1, max(0, premultiplied / alpha))
        return unpremultiplied * alpha + background * (1 - alpha)
    }

    private static func moments(_ values: [Double]) -> (mean: Double, standardDeviation: Double) {
        guard !values.isEmpty else { return (0, 0) }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
        return (mean, sqrt(max(0, variance)))
    }

    private static func meanAbsoluteError(_ lhs: [Double], _ rhs: [Double]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 1 }
        return zip(lhs, rhs).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(lhs.count)
    }

    private static func correlation(_ lhs: [Double], _ rhs: [Double]) -> Double {
        guard lhs.count == rhs.count, lhs.count >= 2 else { return 0 }
        let lhsMean = lhs.reduce(0, +) / Double(lhs.count)
        let rhsMean = rhs.reduce(0, +) / Double(rhs.count)
        return correlation(lhs, rhs, lhsMean: lhsMean, rhsMean: rhsMean)
    }

    private static func correlation(
        _ lhs: [Double],
        _ rhs: [Double],
        lhsMean: Double,
        rhsMean: Double
    ) -> Double {
        guard lhs.count == rhs.count, lhs.count >= 2 else { return 0 }
        var covariance = 0.0
        var lhsVariance = 0.0
        var rhsVariance = 0.0
        for (left, right) in zip(lhs, rhs) {
            let centeredLeft = left - lhsMean
            let centeredRight = right - rhsMean
            covariance += centeredLeft * centeredRight
            lhsVariance += centeredLeft * centeredLeft
            rhsVariance += centeredRight * centeredRight
        }
        let denominator = sqrt(lhsVariance * rhsVariance)
        if denominator < 1e-12 {
            return meanAbsoluteError(lhs, rhs) < 0.01 ? 1 : 0
        }
        return max(-1, min(1, covariance / denominator))
    }

    private static func gradients(_ values: [Double], width: Int, height: Int) -> [Double] {
        guard width >= 2, height >= 2 else { return [] }
        var result: [Double] = []
        result.reserveCapacity((width - 1) * (height - 1))
        for y in 0..<(height - 1) {
            for x in 0..<(width - 1) {
                let index = y * width + x
                let horizontal = values[index + 1] - values[index]
                let vertical = values[index + width] - values[index]
                result.append(sqrt(horizontal * horizontal + vertical * vertical))
            }
        }
        return result
    }

    private static func halfPeriodicity(_ rgb: [Double], width: Int, height: Int) -> Double {
        guard width >= 4, height >= 4 else { return 0 }
        let halfWidth = width / 2
        let halfHeight = height / 2
        var horizontalError = 0.0
        var horizontalCount = 0
        for y in 0..<height {
            for x in 0..<halfWidth where x + halfWidth < width {
                let left = (y * width + x) * 3
                let right = (y * width + x + halfWidth) * 3
                for channel in 0..<3 {
                    horizontalError += abs(rgb[left + channel] - rgb[right + channel])
                    horizontalCount += 1
                }
            }
        }
        var verticalError = 0.0
        var verticalCount = 0
        for y in 0..<halfHeight where y + halfHeight < height {
            for x in 0..<width {
                let top = (y * width + x) * 3
                let bottom = ((y + halfHeight) * width + x) * 3
                for channel in 0..<3 {
                    verticalError += abs(rgb[top + channel] - rgb[bottom + channel])
                    verticalCount += 1
                }
            }
        }
        let horizontalSimilarity = 1 - horizontalError / Double(max(1, horizontalCount))
        let verticalSimilarity = 1 - verticalError / Double(max(1, verticalCount))
        return (horizontalSimilarity + verticalSimilarity) / 2
    }
}
