import Foundation

public struct FFmpegProgressSample: Sendable, Equatable {
    public let fraction: Double
    public let frame: Int?
    public let elapsedSeconds: Double?
    public let isFinished: Bool

    public init(fraction: Double, frame: Int?, elapsedSeconds: Double?, isFinished: Bool) {
        self.fraction = min(1, max(0, fraction))
        self.frame = frame
        self.elapsedSeconds = elapsedSeconds
        self.isFinished = isFinished
    }
}

public enum FFmpegProgressEvent: Sendable, Equatable {
    case progress(FFmpegProgressSample)
    case log(String)
}

/// Incrementally parses `ffmpeg -progress pipe:1` output. ProcessRunner may
/// deliver arbitrary byte chunks, so lines are buffered until complete rather
/// than assuming each callback ends on a newline.
public final class FFmpegProgressParser: @unchecked Sendable {
    private static let progressKeys: Set<String> = [
        "bitrate", "drop_frames", "dup_frames", "fps", "frame",
        "out_time", "out_time_ms", "out_time_us", "speed",
        "stream_0_0_q", "total_size",
    ]

    private let lock = NSLock()
    private let expectedDuration: Double?
    private let expectedFrameCount: Int?
    private let minimumStep: Double
    private var pendingText = ""
    private var currentFrame: Int?
    private var currentElapsedSeconds: Double?
    private var lastEmittedFraction: Double?

    public init(
        expectedDuration: Double? = nil,
        expectedFrameCount: Int? = nil,
        minimumStep: Double = 0.01
    ) {
        self.expectedDuration = expectedDuration.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        self.expectedFrameCount = expectedFrameCount.flatMap { $0 > 0 ? $0 : nil }
        self.minimumStep = max(0.001, minimumStep)
    }

    public func consume(_ text: String) -> [FFmpegProgressEvent] {
        lock.lock()
        defer { lock.unlock() }

        pendingText.append(text)
        var pieces = pendingText.split(separator: "\n", omittingEmptySubsequences: false)
        if pendingText.last == "\n" {
            pendingText = ""
            if pieces.last?.isEmpty == true { pieces.removeLast() }
        } else {
            pendingText = pieces.isEmpty ? pendingText : String(pieces.removeLast())
        }

        var events: [FFmpegProgressEvent] = []
        for piece in pieces {
            let line = piece.last == "\r" ? String(piece.dropLast()) : String(piece)
            if let event = consumeCompleteLine(line) { events.append(event) }
        }
        if pendingText.utf8.count > 65_536 {
            events.append(.log(pendingText))
            pendingText = ""
        }
        return events
    }

    private func consumeCompleteLine(_ line: String) -> FFmpegProgressEvent? {
        guard !line.isEmpty else { return nil }
        guard let separator = line.firstIndex(of: "=") else { return .log(line) }
        let key = String(line[..<separator])
        let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)

        switch key {
        case "frame":
            currentFrame = Int(value)
        case "out_time_us", "out_time_ms":
            if let microseconds = Double(value), microseconds.isFinite {
                currentElapsedSeconds = max(0, microseconds / 1_000_000)
            }
        case "out_time":
            if let seconds = Self.parseClock(value) { currentElapsedSeconds = seconds }
        case "progress":
            let finished = value == "end"
            defer {
                currentFrame = nil
                currentElapsedSeconds = nil
            }
            guard let fraction = progressFraction(finished: finished) else { return nil }
            return .progress(FFmpegProgressSample(
                fraction: fraction,
                frame: currentFrame,
                elapsedSeconds: currentElapsedSeconds,
                isFinished: finished
            ))
        default:
            let isStreamQuality = key.hasPrefix("stream_") && key.hasSuffix("_q")
            if !Self.progressKeys.contains(key), !isStreamQuality { return .log(line) }
        }
        return nil
    }

    private func progressFraction(finished: Bool) -> Double? {
        let rawFraction: Double?
        if finished {
            rawFraction = 1
        } else if let expectedFrameCount, let currentFrame {
            rawFraction = Double(currentFrame) / Double(expectedFrameCount)
        } else if let expectedDuration, let currentElapsedSeconds {
            rawFraction = currentElapsedSeconds / expectedDuration
        } else {
            rawFraction = nil
        }
        guard let rawFraction, rawFraction.isFinite else { return nil }
        let fraction = min(1, max(lastEmittedFraction ?? 0, rawFraction))
        if let lastEmittedFraction {
            guard lastEmittedFraction < 1 else { return nil }
            guard finished || fraction - lastEmittedFraction >= minimumStep else { return nil }
        }
        lastEmittedFraction = fraction
        return fraction
    }

    private static func parseClock(_ value: String) -> Double? {
        let components = value.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 3,
              let hours = Double(components[0]),
              let minutes = Double(components[1]),
              let seconds = Double(components[2]) else { return nil }
        let total = hours * 3_600 + minutes * 60 + seconds
        return total.isFinite ? max(0, total) : nil
    }
}
