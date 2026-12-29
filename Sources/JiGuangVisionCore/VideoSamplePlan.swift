import Foundation

extension MediaProcessor {
    /// Metadata probing runs before process() resets the previous run's
    /// cancellation flag. A freshly requested sample must be able to inspect
    /// variable-duration media immediately after cancelling another sample.
    package func probeForVideoSample(_ input: URL) async throws -> MediaProbe {
        resetCancellation()
        try checkCancellation()
        return try await probe(input)
    }
}

/// Source-relative times for both processing and comparison. A preview at
/// the tail gets a full sample if possible, or the whole short video.
public struct VideoSamplePlan: Sendable, Equatable {
    public static let durations = [3, 5, 10]
    public let range: VideoRange
    public let sourceStart: Double
    public let sourceDuration: Double
    public let containerSeek: Double
    public let slowMotion: Int
    public let outputFPS: Double
    package let geometry: VideoGeometryPlan?
    package let originalProbe: MediaProbe?
    package let deinterlace: VideoInputHandling.Deinterlace

    public init(probe: MediaProbe, cursor: Double, seconds: Int, mode: TaskMode, options: ProcessingOptions,
                geometry: VideoGeometryPlan? = nil) throws {
        self.geometry = geometry
        originalProbe = geometry == nil ? nil : probe
        deinterlace = options.videoInputHandling.deinterlace
        guard Self.durations.contains(seconds), !mode.expectsImages, cursor.isFinite,
              probe.duration.isFinite, probe.duration > 0, probe.fps.isFinite, probe.fps > 0 else {
            throw ProcessorError.invalidOptions("请选择视频和 3、5 或 10 秒试做时长")
        }
        // Pick the nearest whole number of pictures once. Rounding the
        // start and end independently can drop a frame at the NTSC tail or
        // stretch the comparison to a container's longer audio duration.
        let total = try VideoRange.frameCount(in: probe)
        let count = min(total, max(1, Int((probe.fps * Double(seconds)).rounded())))
        let first = min(total - count, VideoRange.firstFrame(at: max(0, cursor), fps: probe.fps, total: total))
        sourceStart = Double(first) / probe.fps
        sourceDuration = Double(count) / probe.fps
        range = VideoRange(start: sourceStart, end: Double(first + count) / probe.fps)
        _ = try range.window(in: probe)
        containerSeek = max(0, (probe.source.timeline?.timestamps.first ?? probe.videoStartTime) - probe.containerStartTime + sourceStart)
        slowMotion = mode.performsInterpolation ? options.interpolationSettings.slowMotionFactor : 1
        outputFPS = mode.performsInterpolation && slowMotion == 1
            ? options.interpolationSettings.effectiveTargetFPS(sourceFPS: probe.fps, interpolationFactor: options.interpolationFactor)
            : probe.fps
        guard outputFPS.isFinite, outputFPS > 0, sourceStart <= VideoRange.maximumSeconds else {
            throw ProcessorError.invalidOptions("试做范围或帧率超出可处理范围")
        }
    }

    public var sourceRange: VideoRange { VideoRange(start: sourceStart, end: sourceStart + sourceDuration) }
}
