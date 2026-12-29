import Foundation

/// A per-picture estimate, never used as the disk-space preflight. It needs
/// only the oriented dimensions already read by the workspace. The intervals
/// span relatively smooth photos through detailed textures, with headroom
/// for an alpha plane and a small metadata packet. Noise, unusually flat
/// artwork and large profiles can fall outside the typical range.
public struct ImageOutputSizeEstimate: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let bytes: ClosedRange<Int64>
    public let basis: String

    public init?(sourceWidth: Int, sourceHeight: Int, options: ProcessingOptions) {
        let format = options.imageOutputFormat
        let compression = options.imageCompression
        guard (1...Int(Int32.max)).contains(sourceWidth), (1...Int(Int32.max)).contains(sourceHeight),
              compression.validationIssue(for: format) == nil else { return nil }
        let generative = options.imageEngine == .generative
        let sizing = generative ? .scale : options.imageOutputSizing
        if let value = sizing.customPixels, !(1...32768).contains(value) { return nil }
        if case .display(let target, _) = sizing, !target.isValid { return nil }
        let scale = generative ? 4 : options.scale
        guard (1...4).contains(scale) else { return nil }
        let plan = ImageTargetPlan.plan(sourceWidth: sourceWidth, sourceHeight: sourceHeight, sizing: sizing,
                                        scale: scale, crop: generative ? PhotoCrop() : options.photoAdjustments.crop)
        guard !plan.outputLimitExceeded, plan.finalWidth > 0, plan.finalHeight > 0,
              compression.dimensionIssue(for: format, width: plan.finalWidth, height: plan.finalHeight) == nil else { return nil }
        width = plan.finalWidth
        height = plan.finalHeight
        let perPixel: ClosedRange<Double>
        switch format {
        case .tiff:
            basis = "16 位 TIFF · \(compression.tiff.title)"
            switch compression.tiff {
            case .none: perPixel = 6...8 // RGB16 to RGBA16
            case .lzw: perPixel = 2...10
            case .zip: perPixel = 1.5...8.1
            }
        case .png:
            basis = "PNG 无损"
            perPixel = 0.6...4.1
        case .webp where compression.lossless, .jpegXL where compression.lossless:
            basis = format == .webp ? "WebP 无损" : "JPEG XL 无损"
            perPixel = format == .webp ? 0.45...3.7 : 0.35...3.5
        default:
            let percent = compression.percent(options.imageOutputQuality)
            basis = "\(format.title) · 质量 \(percent)%"
            // The final few points discard much less detail, so allow for
            // non-linear growth rather than multiplying bytes by quality.
            let t = Double(percent - 60) / 40
            let factor: Double = switch format {
            case .jpeg: 1
            case .webp: 0.76
            case .heic: 0.85
            case .avif: 0.62
            default: 0.8
            }
            perPixel = (factor * (0.05 + 0.18 * t * t))...(factor * (0.52 + 1.85 * pow(t, 4)))
        }
        let pixels = Double(width) * Double(height)
        let lower = pixels * perPixel.lowerBound + 1_000
        let upper = pixels * perPixel.upperBound + (options.preserveMetadata ? 32_000 : 8_000)
        guard upper < Double(Int64.max) else { return nil }
        bytes = Int64(lower.rounded(.down))...Int64(upper.rounded(.up))
    }

    public var rangeText: String {
        func describe(_ value: Int64) -> String {
            let unit: (Double, String) = switch value {
            case 1_000_000_000...: (1e9, "GB")
            case 1_000_000...: (1e6, "MB")
            default: (1e3, "KB")
            }
            return String(format: "%.1f %@", Double(value) / unit.0, unit.1)
        }
        return "\(describe(bytes.lowerBound))–\(describe(bytes.upperBound))"
    }
}
