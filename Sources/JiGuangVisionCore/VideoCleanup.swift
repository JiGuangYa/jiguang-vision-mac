import Foundation

/// Filters applied after deinterlacing and frame-rate conversion, before the
/// frame is handed to an AI model.  The default is deliberately off so old
/// jobs produce the same extraction arguments and pixels.
public enum VideoDenoiseLevel: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case light
    case medium
    case strong

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off: "关闭"
        case .light: "轻"
        case .medium: "中"
        case .strong: "强"
        }
    }
}

/// The small, deterministic filter-chain builder is kept separate from the
/// process code so its parameters can be checked without launching FFmpeg.
public enum VideoCleanupFilter {
    /// Returns the hqdn3d/nlmeans parameters for a displayed frame height.
    /// Larger pictures need a proportionally wider spatial neighbourhood while
    /// keeping temporal filtering bounded so motion is not smeared.
    public static func denoiseFilter(height: Int, level: VideoDenoiseLevel) -> String? {
        guard level != .off else { return nil }
        let normalizedHeight = max(1, height)
        let factor = min(2.0, max(1.0, Double(normalizedHeight) / 720.0))
        switch level {
        case .off: return nil
        case .light:
            // The temporal values are intentionally modest.  Extraction is
            // pre-rolled across chunk boundaries, so this is stable when a
            // long video is processed in more than one directory.
            let spatial = format(factor * 3)
            let chroma = format(factor * 2)
            let temporal = format(factor * 4)
            return "hqdn3d=luma_spatial=\(spatial):chroma_spatial=\(chroma):luma_tmp=\(temporal):chroma_tmp=\(format(factor * 3))"
        case .medium:
            return "nlmeans=s=\(format(6 * factor)):p=7:r=15"
        case .strong:
            return "nlmeans=s=\(format(10 * factor)):p=7:r=15"
        }
    }

    /// Builds only the optional part of an extraction chain.  The caller adds
    /// `format=yuv420p10le` before this and the existing colour conversion
    /// after it, which keeps filtering in 10-bit precision.
    public static func filter(height: Int, denoise: VideoDenoiseLevel, deblock: Bool, deband: Bool) -> String? {
        var filters: [String] = []
        if let denoise = denoiseFilter(height: height, level: denoise) { filters.append(denoise) }
        if deblock { filters.append("deblock=filter=weak:block=8") }
        if deband { filters.append("deband=1thr=0.02:2thr=0.02:3thr=0.02:4thr=0.02:range=16") }
        return filters.isEmpty ? nil : filters.joined(separator: ",")
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.3g", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
