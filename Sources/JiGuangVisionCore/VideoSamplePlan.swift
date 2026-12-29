import Foundation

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

    public init(probe: MediaProbe, cursor: Double, seconds: Int, mode: TaskMode, options: ProcessingOptions) throws {
        guard Self.durations.contains(seconds), !mode.expectsImages, cursor.isFinite,
              probe.duration.isFinite, probe.duration > 0, probe.fps.isFinite, probe.fps > 0 else {
            throw ProcessorError.invalidOptions("请选择视频和 3、5 或 10 秒试做时长")
        }
        let start = min(max(0, cursor), max(0, probe.duration - Double(seconds)))
        range = VideoRange(start: start, end: min(probe.duration, start + Double(seconds)))
        let window = try range.window(in: probe)
        sourceStart = Double(window?.firstFrame ?? 0) / probe.fps
        sourceDuration = window.map { probe.cut(to: $0, subtitleTracks: [], attachments: []).duration } ?? probe.duration
        containerSeek = max(0, (probe.source.timeline?.timestamps.first ?? probe.videoStartTime) - probe.containerStartTime + sourceStart)
        slowMotion = mode.performsInterpolation ? options.interpolationSettings.slowMotionFactor : 1
        outputFPS = mode.performsInterpolation && slowMotion == 1
            ? options.interpolationSettings.effectiveTargetFPS(sourceFPS: probe.fps, interpolationFactor: options.interpolationFactor)
            : probe.fps
    }

    public var sourceRange: VideoRange { VideoRange(start: sourceStart, end: sourceStart + sourceDuration) }
}
