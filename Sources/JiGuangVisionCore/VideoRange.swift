import Foundation

/// The part of a video to process, in seconds from its first picture. A
/// picture belongs to the range when it appears at `start` or later and
/// before `end`; without an end the range runs to the end of the video.
public struct VideoRange: Codable, Sendable, Equatable, Hashable {
    public let start: Double
    public let end: Double?

    public init(start: Double = 0, end: Double? = nil) {
        self.start = start
        self.end = end
    }

    /// `0` to the end is the whole video, the same as having no range.
    public var isWholeVideo: Bool { start == 0 && end == nil }

    public struct ParseError: LocalizedError, Sendable, Equatable {
        public let field: String
        public let value: String
        public var errorDescription: String? {
            "处理范围的\(field)“\(value)”不是有效时间，请写秒数或 时:分:秒，例如 12.5 或 1:02:03"
        }
    }

    /// Longest time a range accepts, about eleven days.
    static let maximumSeconds = 1_000_000.0

    /// Accepts seconds or `[hh:]mm:ss[.fff]`. Minutes may exceed 59 when no
    /// hours are given, so `90:00` is an hour and a half.
    public static func parse(_ text: String, field: String) throws -> Double {
        let failure = ParseError(field: field, value: text)
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 3, let last = parts.last, last.allSatisfy({ "0123456789.".contains($0) }),
              let seconds = Double(last), parts.count == 1 || seconds < 60 else { throw failure }
        var total = 0.0
        for (index, part) in parts.dropLast().enumerated() {
            guard part.allSatisfy({ "0123456789".contains($0) }), let value = Int(part), index == 0 || value < 60 else { throw failure }
            total = (total + Double(value)) * 60
        }
        total += seconds
        guard total <= maximumSeconds else { throw failure }
        return total
    }

    public static func parse(start: String?, end: String?) throws -> VideoRange? {
        guard start != nil || end != nil else { return nil }
        return VideoRange(
            start: try start.map { try parse($0, field: "起点") } ?? 0,
            end: try end.map { try parse($0, field: "终点") }
        )
    }

    public func issue(forDuration duration: Double) -> String? {
        guard start.isFinite, start >= 0, end.map({ $0.isFinite && $0 >= 0 }) ?? true else {
            return "处理范围的起点和终点不能是负数"
        }
        if let end, end <= start { return "处理范围的终点必须晚于起点" }
        guard start < duration else {
            return "处理范围的起点 \(Self.display(start)) 已经超过视频长度 \(Self.display(duration))"
        }
        return nil
    }

    public func displayString() -> String {
        "\(Self.marker(start))–\(end.map(Self.marker) ?? "片尾")"
    }

    /// Preserve typed sub-millisecond marks in filenames and history. Other
    /// player clocks continue to use the compact millisecond representation.
    package static func marker(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds <= maximumSeconds else { return display(seconds) }
        let micros = Int((seconds * 1_000_000).rounded())
        guard !micros.isMultiple(of: 1_000) else { return display(seconds) }
        var fraction = String(format: "%06d", micros % 1_000_000)
        while fraction.last == "0" { fraction.removeLast() }
        return display(Double(micros / 1_000_000)) + "." + fraction
    }

    /// `mm:ss`, with hours and milliseconds only when there are any. The
    /// result can be read back by `parse`.
    public static func display(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let millis = Int((min(seconds, maximumSeconds) * 1000).rounded())
        var text = String(format: "%02d:%02d", millis / 60_000 % 60, millis / 1000 % 60)
        if millis >= 3_600_000 { text = String(format: "%02d:", millis / 3_600_000) + text }
        return millis % 1000 == 0 ? text : text + String(format: ".%03d", millis % 1000)
    }
}

public struct VideoRangeSelection: Codable, Sendable, Equatable, Hashable {
    public let input: URL
    public let range: VideoRange

    // Keep the original single-range coding keys intact. The 128-entry
    // history remains per source, so eviction can never split a selection.
    private let additionalRanges: [VideoRange]?
    public var ranges: [VideoRange] { [range] + (additionalRanges ?? []) }
    public static let maximumCount = 32

    public init(input: URL, range: VideoRange, additionalRanges: [VideoRange] = []) {
        self.input = input.standardizedFileURL
        self.range = range
        self.additionalRanges = additionalRanges.isEmpty ? nil : additionalRanges
    }

    public static func issue(_ ranges: [VideoRange], duration: Double = .infinity) -> String? {
        guard ranges.count <= maximumCount else { return "每个视频最多标记 \(maximumCount) 个区间" }
        for (index, range) in ranges.enumerated() {
            if let reason = range.issue(forDuration: duration) { return "区间 \(index + 1) 的\(reason)" }
            guard range.start <= VideoRange.maximumSeconds, (range.end ?? 0) <= VideoRange.maximumSeconds else {
                return "区间 \(index + 1) 的时间超出可处理范围"
            }
            if index > 0, range.start < (ranges[index - 1].end ?? .infinity) {
                return "请按时间顺序标记处理范围，区间 \(index + 1) 不得与前一区间重叠"
            }
        }
        return nil
    }
}

extension ProcessingOptions {
    /// Ranges are kept per file; the oldest go first when there are more.
    package static let maximumVideoRangeSelections = 128

    public func videoRange(for input: URL) -> VideoRange? {
        videoRangeSelections.last { $0.input.standardizedFileURL == input.standardizedFileURL }?.range
    }

    public func videoRanges(for input: URL) -> [VideoRange] {
        videoRangeSelections.last { $0.input.standardizedFileURL == input.standardizedFileURL }?.ranges ?? []
    }

    public mutating func setVideoRange(_ range: VideoRange?, for input: URL) {
        setVideoRanges(range.map { [$0] } ?? [], for: input)
    }

    public mutating func setVideoRanges(_ ranges: [VideoRange], for input: URL) {
        videoRangeSelections.removeAll { $0.input.standardizedFileURL == input.standardizedFileURL }
        if let first = ranges.first, !first.isWholeVideo || ranges.count > 1 {
            videoRangeSelections.append(VideoRangeSelection(input: input, range: first, additionalRanges: Array(ranges.dropFirst())))
        }
        videoRangeSelections = videoRangeSelections.suffix(Self.maximumVideoRangeSelections)
    }
}

/// The pictures of a range, counted on the frame grid of the whole source.
package struct VideoRangeWindow: Sendable, Equatable {
    package let firstFrame: Int
    package let frameCount: Int
    /// The last chunk then reads to the end of the stream: the frame count
    /// of a source can be an estimate and must not cut its last pictures.
    package let reachesEnd: Bool

    package init(firstFrame: Int, frameCount: Int, reachesEnd: Bool) {
        self.firstFrame = firstFrame
        self.frameCount = frameCount
        self.reachesEnd = reachesEnd
    }

    /// The same chunk counted from the first picture of the source instead
    /// of the first picture of the range.
    package func sourceChunk(for chunk: VideoChunkFrameRange) -> VideoChunkFrameRange {
        VideoChunkFrameRange(
            index: chunk.index,
            firstFrame: firstFrame + chunk.firstFrame,
            frameCount: chunk.frameCount ?? (reachesEnd ? nil : frameCount - chunk.firstFrame)
        )
    }
}

extension VideoRange {
    static func frameCount(in probe: MediaProbe) throws -> Int {
        guard MediaProcessor.videoFrameRateRange.contains(probe.fps),
              let count = Int(exactly: MediaProcessor.videoSourceFrameEstimate(for: probe).rounded()),
              (0...MediaProcessor.videoFrameCountRange.upperBound).contains(count) else {
            throw ProcessorError.invalidMedia("视频帧率或总帧数超出可处理范围")
        }
        return max(1, count)
    }

    /// A millisecond typed from the display should select the original
    /// picture. Finer CLI times must keep their precision, including the
    /// difference between a boundary and a point just after that boundary.
    static func firstFrame(at seconds: Double, fps: Double, total: Int) -> Int {
        let scaled = min(Double(total), max(0, seconds * fps))
        let nearest = scaled.rounded()
        if abs(nearest - scaled) <= max(scaled.ulp, nearest.ulp) * 2 { return Int(nearest) }
        let milliseconds = seconds * 1000
        if fps < 1000, abs(milliseconds - milliseconds.rounded()) <= milliseconds.ulp * 2,
           (nearest / fps * 1000).rounded() == milliseconds.rounded() { return Int(nearest) }
        return Int(scaled.rounded(.up))
    }

    /// `nil` when the range covers every picture, which is then an ordinary
    /// run on the whole file.
    package func window(in probe: MediaProbe) throws -> VideoRangeWindow? {
        if let issue = issue(forDuration: probe.duration) { throw ProcessorError.invalidOptions(issue) }
        let total = try Self.frameCount(in: probe)
        func frame(at seconds: Double) -> Int { Self.firstFrame(at: seconds, fps: probe.fps, total: total) }
        let first = frame(at: start), last = end.map(frame(at:)) ?? total
        guard first < last else {
            throw ProcessorError.invalidOptions("处理范围 \(displayString()) 内没有画面，请把范围设长一些")
        }
        guard first > 0 || last < total else { return nil }
        return VideoRangeWindow(firstFrame: first, frameCount: last - first, reachesEnd: last == total)
    }
}

extension MediaProbe {
    /// What a file with only the pictures of `window` would report. All its
    /// streams start together with the first picture.
    package func cut(
        to window: VideoRangeWindow,
        duration cutDuration: Double? = nil,
        subtitleTracks: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        chapterCount: Int = 0
    ) -> MediaProbe {
        let length = cutDuration ?? (window.reachesEnd
            ? max(1 / fps, duration - Double(window.firstFrame) / fps)
            : Double(window.frameCount) / fps)
        return MediaProbe(
            width: width, height: height, fps: fps, duration: length,
            frameCount: window.frameCount, audioStreamCount: audioStreamCount,
            frameCountIsReported: frameCountIsReported || !window.reachesEnd,
            audioStreamDurations: Array(repeating: length, count: audioStreamCount),
            audioStreamStartTimes: Array(repeating: 0, count: audioStreamCount),
            audioStreamCodecs: Array(repeating: MediaProcessor.rangeAudioCodec, count: audioStreamCount),
            subtitleTracks: subtitleTracks, attachments: attachments, chapterCount: chapterCount,
            videoHasClosedCaptions: videoHasClosedCaptions, source: source
        )
    }
}
