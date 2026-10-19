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

    private enum CodingKeys: String, CodingKey { case kind, target, fit }
    public init(from decoder: Decoder) throws {
        guard let values = try? decoder.container(keyedBy: CodingKeys.self),
              (try? values.decode(String.self, forKey: .kind)) == "display",
              let target = try? values.decode(DisplayTarget.self, forKey: .target), target.isValid,
              let fit = try? values.decode(DisplayFit.self, forKey: .fit) else {
            self = .scale
            return
        }
        self = .display(target, fit)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .scale: try values.encode("scale", forKey: .kind)
        case .display(let target, let fit):
            try values.encode("display", forKey: .kind)
            try values.encode(target, forKey: .target)
            try values.encode(fit, forKey: .fit)
        }
    }

    public func fileSuffix(scale: Int) -> String {
        switch self {
        case .scale: return "\(scale)x"
        case .display(let target, let fit): return "\(fit == .fit ? "fit" : "")\(target.width)x\(target.height)"
        }
    }

    public var diagnosticSummary: String {
        switch self {
        case .scale: return "按倍率"
        case .display(let target, let fit):
            return "适配显示器 · \(target.pixelSizeText) · \(fit == .fill ? "填满" : "完整保留")"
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

    public var pixelSizeText: String { "\(String(finalWidth))×\(String(finalHeight))" }

    /// Callers validate source dimensions and the saved target before planning.
    public static func plan(sourceWidth: Int, sourceHeight: Int, sizing: ImageOutputSizing, scale: Int) -> Self {
        precondition(sourceWidth > 0 && sourceHeight > 0)
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        switch sizing {
        case .scale:
            return Self(sourceCrop: nil, requestedScale: scale, finalWidth: sourceWidth * scale,
                        finalHeight: sourceHeight * scale, exceedsModel: false, normalizedSourceRegion: whole)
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
                            exceedsModel: factor > 4, normalizedSourceRegion: whole)
            }
            let cropWidth = min(sourceWidth, max(1, Int((Double(target.width) / factor).rounded())))
            let cropHeight = min(sourceHeight, max(1, Int((Double(target.height) / factor).rounded())))
            let crop = PixelRect(x: (sourceWidth - cropWidth) / 2, y: (sourceHeight - cropHeight) / 2,
                                 width: cropWidth, height: cropHeight)
            let keepsAll = cropWidth == sourceWidth && cropHeight == sourceHeight
            return Self(sourceCrop: keepsAll ? nil : crop, requestedScale: tier,
                        finalWidth: target.width, finalHeight: target.height, exceedsModel: factor > 4,
                        normalizedSourceRegion: CGRect(x: Double(crop.x) / width, y: Double(crop.y) / height,
                                                       width: Double(cropWidth) / width, height: Double(cropHeight) / height))
        }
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
