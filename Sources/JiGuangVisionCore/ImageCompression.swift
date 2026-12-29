import Foundation

public enum TIFFCompression: String, CaseIterable, Codable, Sendable {
    case lzw, zip, none

    public var title: String {
        switch self {
        case .lzw: "LZW"
        case .zip: "ZIP"
        case .none: "无压缩"
        }
    }

    package var tag: Int {
        switch self {
        case .lzw: 5
        case .zip: 8
        case .none: 1
        }
    }
}

/// Still-image overrides. The saved three-level quality remains authoritative
/// for animations, and for stills until the user actually moves the slider.
public struct ImageCompression: Codable, Equatable, Sendable {
    public static let qualityRange = 60...100
    public static let webPMaximumDimension = 16_383
    public var qualityPercent: Int?
    public var lossless: Bool
    public var tiff: TIFFCompression

    public init(qualityPercent: Int? = nil, lossless: Bool = false, tiff: TIFFCompression = .lzw) {
        self.qualityPercent = qualityPercent
        self.lossless = lossless
        self.tiff = tiff
    }

    public func percent(_ preset: ImageOutputQuality) -> Int { qualityPercent ?? preset.percent }

    package func fractionalQuality(_ preset: ImageOutputQuality, format: ImageOutputFormat) -> Double {
        // ImageIO rejects AVIF at exactly 1.0 for both RGB and RGBA. Stay
        // in its highest lossy quantizer band without requesting that mode.
        if format == .avif, qualityPercent == 100 { return 0.999 }
        return qualityPercent.map { Double($0) / 100 } ?? preset.compressionQuality
    }

    /// Preserve distances 2, 1 and 0.3 at 80, 90 and 97. Only an explicit
    /// lossless request can select JPEG XL's reversible distance zero.
    package func jpegXLDistance(_ preset: ImageOutputQuality) -> Double {
        lossless ? 0 : max(0.05, (100 - Double(percent(preset))) / 10)
    }

    public func validationIssue(for format: ImageOutputFormat) -> String? {
        if let qualityPercent {
            guard Self.qualityRange.contains(qualityPercent) else { return "图片质量必须是 60–100 的整数" }
            guard format.isLossy else { return "数值质量仅适用于 JPEG、WebP、HEIC、AVIF 和 JPEG XL 静态图片" }
        }
        if lossless && !format.supportsLosslessOption {
            return "只有静态 WebP 和 JPEG XL 可以额外选择无损模式，PNG 和 TIFF 始终无损"
        }
        if format != .tiff && tiff != .lzw { return "TIFF 压缩方式仅适用于 TIFF 静态图片" }
        return nil
    }

    func dimensionIssue(for format: ImageOutputFormat, width: Int, height: Int) -> String? {
        guard width > 0, height > 0 else { return "无法确定成品的像素尺寸" }
        if format == .webp, max(width, height) > Self.webPMaximumDimension {
            return "WebP 每边最多 16383 像素，请减小输出尺寸或改选 PNG"
        }
        if format == .tiff, tiff == .none, width > Int(UInt32.max) / 6 / height {
            return "未压缩的 16 位 TIFF 超出 4 GB 文件限制，请减小输出尺寸或选择压缩方式"
        }
        return nil
    }
}

public extension ProcessingOptions {
    var imageCompressionIssue: String? {
        if let issue = imageCompression.validationIssue(for: imageOutputFormat) { return issue }
        guard imageOutputFormat == .webp else { return nil }
        // Avoid running inference for a target already known to exceed the
        // codec limit. Aspect fit and native scales need the final dimensions.
        let requiredEdge: Int
        if case .display(let target, .fill) = imageOutputSizing {
            requiredEdge = max(target.width, target.height)
        } else {
            requiredEdge = imageOutputSizing.customPixels ?? 0
        }
        return requiredEdge > 0 ? imageCompression.dimensionIssue(for: .webp, width: requiredEdge, height: 1) : nil
    }

    /// A format chosen in the inspector or overriding a preset should not
    /// inherit options that cannot be used by the new encoder.
    mutating func selectImageOutputFormat(_ format: ImageOutputFormat) {
        imageOutputFormat = format
        if !format.supportsLosslessOption { imageCompression.lossless = false }
        if !format.isLossy { imageCompression.qualityPercent = nil }
        if format != .tiff { imageCompression.tiff = .lzw }
    }
}

extension MediaProcessor {
    /// The queue budgets four bytes per final pixel. Check the remaining
    /// space again at the encoder, after any staged rasters are on disk.
    /// LZW can expand an incompressible stream to 12 bits per input byte.
    func checkImageEncodingSpace(
        in directory: URL, width: Int, height: Int, options: ProcessingOptions, retagJPEGXL: Bool
    ) throws {
        let format = options.imageOutputFormat
        if let issue = options.imageCompression.dimensionIssue(for: format, width: width, height: height) {
            throw ProcessorError.invalidOptions(issue)
        }
        let count: Int64
        switch format {
        case .tiff: count = options.imageCompression.tiff == .lzw ? 13 : 9
        case .webp: count = 10 // VP8L can use up to 39 bits per pixel. Two RIFF files coexist.
        case .jpegXL: count = retagJPEGXL ? 10 : 5
        default: return
        }
        let (pixels, overflow) = Int64(width).multipliedReportingOverflow(by: Int64(height))
        let margin: Int64 = 16 << 20
        guard !overflow, pixels <= (Int64.max - margin) / count else {
            throw ProcessorError.invalidOptions("成品像素过多，请减小输出尺寸")
        }
        let required = pixels * count + margin
        let available = availableSpace(at: directory)
        if required > available {
            throw ProcessorError.insufficientSpace(requiredGB: Double(required) / 1e9, availableGB: Double(available) / 1e9)
        }
    }
}
