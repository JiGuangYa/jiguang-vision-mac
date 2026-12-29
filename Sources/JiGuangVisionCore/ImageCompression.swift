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
    public var qualityPercent: Int?
    public var lossless: Bool
    public var tiff: TIFFCompression

    public init(qualityPercent: Int? = nil, lossless: Bool = false, tiff: TIFFCompression = .lzw) {
        self.qualityPercent = qualityPercent
        self.lossless = lossless
        self.tiff = tiff
    }

    public func percent(_ preset: ImageOutputQuality) -> Int { qualityPercent ?? preset.percent }

    func fractionalQuality(_ preset: ImageOutputQuality) -> Double {
        qualityPercent.map { Double($0) / 100 } ?? preset.compressionQuality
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
}

public extension ProcessingOptions {
    /// A format chosen in the inspector or overriding a preset should not
    /// inherit options that cannot be used by the new encoder.
    mutating func selectImageOutputFormat(_ format: ImageOutputFormat) {
        imageOutputFormat = format
        if !format.supportsLosslessOption { imageCompression.lossless = false }
        if !format.isLossy { imageCompression.qualityPercent = nil }
        if format != .tiff { imageCompression.tiff = .lzw }
    }
}
