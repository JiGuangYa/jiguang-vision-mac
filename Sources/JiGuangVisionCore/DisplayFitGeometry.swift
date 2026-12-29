import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct DisplayTarget: Codable, Sendable, Hashable {
    public let width: Int
    public let height: Int
    public let name: String
    public let displayUUID: String?

    public init(width: Int, height: Int, name: String, displayUUID: String? = nil) {
        self.width = width; self.height = height; self.name = name; self.displayUUID = displayUUID
    }

    public var isValid: Bool { (1...32768).contains(width) && (1...32768).contains(height) }
    public var pixelSizeText: String { "\(String(width))×\(String(height))" }
    public static let presets = [
        DisplayTarget(width: 3840, height: 2160, name: "4K"),
        DisplayTarget(width: 5120, height: 2880, name: "5K"),
        DisplayTarget(width: 6016, height: 3384, name: "6K"),
    ]
}

public enum DisplayFit: String, Codable, Sendable, CaseIterable { case fill, fit }

public enum ImageOutputSizing: Codable, Sendable, Hashable {
    case scale
    case display(DisplayTarget, DisplayFit)
    case longEdge(Int)
    case shortEdge(Int)
    case width(Int)
    case height(Int)

    public var customPixels: Int? {
        switch self {
        case .longEdge(let value), .shortEdge(let value), .width(let value), .height(let value): return value
        default: return nil
        }
    }

    public var isCustom: Bool { customPixels != nil }

    private enum CodingKeys: String, CodingKey { case kind, target, fit, pixels }
    public init(from decoder: Decoder) throws {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self),
              let kind = try? values.decode(String.self, forKey: .kind) else { self = .scale; return }
        if kind == "display",
           let target = try? values.decode(DisplayTarget.self, forKey: .target), target.isValid,
           let fit = try? values.decode(DisplayFit.self, forKey: .fit) { self = .display(target, fit); return }
        guard let pixels = try? values.decode(Int.self, forKey: .pixels), (1...32768).contains(pixels) else { self = .scale; return }
        switch kind {
        case "longEdge": self = .longEdge(pixels)
        case "shortEdge": self = .shortEdge(pixels)
        case "width": self = .width(pixels)
        case "height": self = .height(pixels)
        default: self = .scale
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .scale: try values.encode("scale", forKey: .kind)
        case .display(let target, let fit):
            try values.encode("display", forKey: .kind)
            try values.encode(target, forKey: .target)
            try values.encode(fit, forKey: .fit)
        case .longEdge(let pixels): try values.encode("longEdge", forKey: .kind); try values.encode(pixels, forKey: .pixels)
        case .shortEdge(let pixels): try values.encode("shortEdge", forKey: .kind); try values.encode(pixels, forKey: .pixels)
        case .width(let pixels): try values.encode("width", forKey: .kind); try values.encode(pixels, forKey: .pixels)
        case .height(let pixels): try values.encode("height", forKey: .kind); try values.encode(pixels, forKey: .pixels)
        }
    }

    public func fileSuffix(scale: Int) -> String {
        switch self {
        case .scale: return "\(scale)x"
        case .display(let target, let fit): return "\(fit == .fit ? "fit" : "")\(target.width)x\(target.height)"
        case .longEdge(let pixels): return "long\(pixels)"
        case .shortEdge(let pixels): return "short\(pixels)"
        case .width(let pixels): return "w\(pixels)"
        case .height(let pixels): return "h\(pixels)"
        }
    }

    public var diagnosticSummary: String {
        switch self {
        case .scale: return "按倍率"
        case .display(let target, let fit):
            return "适配显示器 · \(target.pixelSizeText) · \(fit == .fill ? "填满" : "完整保留")"
        case .longEdge(let pixels): return "长边 · \(pixels) 像素"
        case .shortEdge(let pixels): return "短边 · \(pixels) 像素"
        case .width(let pixels): return "宽度 · \(pixels) 像素"
        case .height(let pixels): return "高度 · \(pixels) 像素"
        }
    }
}

public struct PixelRect: Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }
}

public struct ImageTargetPlan: Sendable, Equatable {
    public let sourceCrop: PixelRect?
    public let requestedScale: Int?
    public let finalWidth: Int
    public let finalHeight: Int
    public let exceedsModel: Bool
    public let normalizedSourceRegion: CGRect
    /// Set only for a size typed in pixels: one edge fixes the other, so a very
    /// long picture can ask for millions of rows. Scale and display targets are
    /// bounded by their own rules.
    public let outputLimitExceeded: Bool

    public static let maximumDimension = 32_768
    public static let maximumOutputPixels: Int64 = 400_000_000
    public static let outputLimitText = "最长边不超过 32768 像素，总像素不超过 4 亿"

    public var pixelSizeText: String { "\(String(finalWidth))×\(String(finalHeight))" }

    /// Callers validate source dimensions and the saved target before planning.
    public static func plan(sourceWidth: Int, sourceHeight: Int, sizing: ImageOutputSizing, scale: Int,
                            crop: PhotoCrop = PhotoCrop()) -> Self {
        precondition(sourceWidth > 0 && sourceHeight > 0)
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        if crop.isActive {
            guard let retained = crop.region(width: sourceWidth, height: sourceHeight) else {
                return Self(sourceCrop: nil, requestedScale: nil, finalWidth: 0, finalHeight: 0,
                            exceedsModel: false, normalizedSourceRegion: whole, outputLimitExceeded: true)
            }
            let target = plan(sourceWidth: retained.width, sourceHeight: retained.height, sizing: sizing, scale: scale)
            return Self(sourceCrop: retained, requestedScale: target.requestedScale,
                        finalWidth: target.finalWidth, finalHeight: target.finalHeight, exceedsModel: target.exceedsModel,
                        normalizedSourceRegion: retained.normalized(width: sourceWidth, height: sourceHeight),
                        outputLimitExceeded: target.outputLimitExceeded)
        }
        switch sizing {
        case .scale:
            let width = Self.safelyMultiplied(sourceWidth, scale)
            let height = Self.safelyMultiplied(sourceHeight, scale)
            return Self(sourceCrop: nil, requestedScale: scale, finalWidth: width, finalHeight: height,
                        exceedsModel: false, normalizedSourceRegion: whole,
                        outputLimitExceeded: false)
        case .longEdge(let target), .shortEdge(let target), .width(let target), .height(let target):
            precondition((1...32768).contains(target))
            let sourceW = Double(sourceWidth), sourceH = Double(sourceHeight)
            let final: (Int, Int)
            switch sizing {
            case .longEdge: let factor = Double(target) / max(sourceW, sourceH); final = Self.roundedSize(width: sourceW * factor, height: sourceH * factor, longEdge: target)
            case .shortEdge: let factor = Double(target) / min(sourceW, sourceH); final = Self.roundedSize(width: sourceW * factor, height: sourceH * factor, shortEdge: target)
            case .width: let height = max(1, Int((sourceH * Double(target) / sourceW).rounded())); final = (target, height)
            case .height: let width = max(1, Int((sourceW * Double(target) / sourceH).rounded())); final = (width, target)
            default: final = (sourceWidth, sourceHeight)
            }
            let factor = max(Double(final.0) / sourceW, Double(final.1) / sourceH)
            let tier: Int? = factor <= 1 ? nil : (factor <= 2 ? 2 : 4)
            return Self(sourceCrop: nil, requestedScale: tier, finalWidth: final.0, finalHeight: final.1,
                        exceedsModel: factor > 4, normalizedSourceRegion: whole,
                        outputLimitExceeded: Self.exceedsOutputLimit(width: final.0, height: final.1))
        case .display(let target, let fit):
            precondition(target.isValid)
            let width = Double(sourceWidth), height = Double(sourceHeight)
            let horizontal = Double(target.width) / width, vertical = Double(target.height) / height
            let factor = fit == .fill ? max(horizontal, vertical) : min(horizontal, vertical)
            let tier: Int? = factor <= 1 ? nil : (factor <= 2 ? 2 : 4)
            if fit == .fit {
                return Self(sourceCrop: nil, requestedScale: tier,
                            finalWidth: min(target.width, max(1, Int((width * factor).rounded()))),
                            finalHeight: min(target.height, max(1, Int((height * factor).rounded()))),
                            exceedsModel: factor > 4, normalizedSourceRegion: whole,
                            outputLimitExceeded: false)
            }
            let cropWidth = min(sourceWidth, max(1, Int((Double(target.width) / factor).rounded())))
            let cropHeight = min(sourceHeight, max(1, Int((Double(target.height) / factor).rounded())))
            let crop = PixelRect(x: (sourceWidth - cropWidth) / 2, y: (sourceHeight - cropHeight) / 2,
                                 width: cropWidth, height: cropHeight)
            let keepsAll = cropWidth == sourceWidth && cropHeight == sourceHeight
            return Self(sourceCrop: keepsAll ? nil : crop, requestedScale: tier,
                        finalWidth: target.width, finalHeight: target.height, exceedsModel: factor > 4,
                        normalizedSourceRegion: CGRect(x: Double(crop.x) / width, y: Double(crop.y) / height,
                                                       width: Double(cropWidth) / width, height: Double(cropHeight) / height),
                        outputLimitExceeded: false)
        }
    }

    private static func safelyMultiplied(_ value: Int, _ factor: Int) -> Int {
        let (result, overflow) = value.multipliedReportingOverflow(by: factor)
        return overflow ? Int.max : result
    }

    private static func exceedsOutputLimit(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0, width <= maximumDimension, height <= maximumDimension else { return true }
        let (pixels, overflow) = Int64(width).multipliedReportingOverflow(by: Int64(height))
        return overflow || pixels > maximumOutputPixels
    }

    private static func roundedSize(width: Double, height: Double, longEdge: Int? = nil, shortEdge: Int? = nil) -> (Int, Int) {
        var w = max(1, Int(width.rounded())), h = max(1, Int(height.rounded()))
        if let longEdge {
            if w >= h { w = longEdge } else { h = longEdge }
        }
        if let shortEdge {
            if w <= h { w = shortEdge } else { h = shortEdge }
        }
        return (w, h)
    }

    /// Input must already have its EXIF orientation and colour space normalized.
    package func writeCroppedPNG(from input: URL, to output: URL) throws {
        guard let crop = sourceCrop,
              let source = CGImageSourceCreateWithURL(input as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let cropped = image.cropping(to: CGRect(x: crop.x, y: crop.y, width: crop.width, height: crop.height)),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法裁切图片保留区域")
        }
        CGImageDestinationAddImage(destination, cropped, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("无法写入裁切图片") }
    }
}
