import Foundation

/// Pure estimate of encoded video size used for the preflight disk warning.
public enum VideoOutputEstimate {
    public static func bitsPerSecond(codec: VideoCodec, width: Int, height: Int, fps: Double) -> Double {
        guard width > 0, height > 0, fps.isFinite, fps > 0 else { return 0 }
        let scale = Double(width) * Double(height) * fps / (3840.0 * 2160.0 * 60.0)
        switch codec {
        case .prores422HQ: return 700_000_000 * scale
        case .prores422: return 500_000_000 * scale
        case .hevc10: return 35_000_000 * scale
        case .hevc: return 25_000_000 * scale
        case .h264: return 45_000_000 * scale
        case .automatic: return 25_000_000 * scale
        }
    }

    public static func bytes(codec: VideoCodec, width: Int, height: Int, fps: Double, duration: Double) -> Int64? {
        let value = bitsPerSecond(codec: codec, width: width, height: height, fps: fps) * max(0, duration) / 8
        guard value.isFinite, value >= 0, value <= Double(Int64.max) else { return nil }
        return Int64(value.rounded(.up))
    }

    public static func gigabytes(codec: VideoCodec, width: Int, height: Int, fps: Double, duration: Double) -> Double? {
        bytes(codec: codec, width: width, height: height, fps: fps, duration: duration).map { Double($0) / 1_000_000_000 }
    }
}
