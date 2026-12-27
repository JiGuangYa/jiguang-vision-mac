import Foundation

/// SMPTE timecode conversion used when the frame rate changes during video
/// processing. The drop-frame separator is retained for 29.97/59.94 sources.
public struct VideoTimecode: Equatable, Sendable {
    public let hours: Int
    public let minutes: Int
    public let seconds: Int
    public let frames: Int
    public let dropFrame: Bool

    public init?(string: String) {
        let parts = string.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: { $0 == ":" || $0 == ";" })
        guard parts.count == 4, let h = Int(parts[0]), let m = Int(parts[1]), let s = Int(parts[2]),
              let f = Int(parts[3]), h >= 0, (0..<60).contains(m), (0..<60).contains(s), f >= 0 else { return nil }
        hours = h; minutes = m; seconds = s; frames = f
        dropFrame = string.contains(";")
    }

    public init(hours: Int, minutes: Int, seconds: Int, frames: Int, dropFrame: Bool = false) {
        self.hours = max(0, hours); self.minutes = max(0, minutes % 60); self.seconds = max(0, seconds % 60)
        self.frames = max(0, frames); self.dropFrame = dropFrame
    }

    public func string() -> String {
        String(format: "%02d:%02d:%02d%@%02d", hours % 24, minutes, seconds, dropFrame ? ";" : ":", frames)
    }

    /// Converts a source timecode to the output frame rate and adds a frame
    /// offset measured at the source rate. Returns nil for unsupported rates.
    public func converted(sourceFPS: Double, targetFPS: Double, frameOffset: Int = 0) -> String? {
        guard let sourceNominal = Self.nominalRate(sourceFPS), let targetNominal = Self.nominalRate(targetFPS),
              sourceFPS.isFinite, targetFPS.isFinite, sourceFPS > 0, targetFPS > 0 else { return nil }
        guard frames < sourceNominal else { return nil }
        let sourceDrop = dropFrame && Self.supportsDropFrame(sourceFPS)
        let (sourceFrame, overflow) = Self.frameNumber(self, nominal: sourceNominal, dropFrame: sourceDrop)
            .addingReportingOverflow(frameOffset)
        guard !overflow, sourceFrame >= 0 else { return nil }
        let targetValue = (Double(sourceFrame) * targetFPS / sourceFPS).rounded()
        guard targetValue.isFinite, targetValue <= Double(Int.max) else { return nil }
        let targetFrame = Int(targetValue)
        return Self.timecode(frame: targetFrame, nominal: targetNominal, dropFrame: sourceDrop).string()
    }

    public static func convert(_ string: String, sourceFPS: Double, targetFPS: Double, frameOffset: Int = 0) -> String? {
        VideoTimecode(string: string)?.converted(sourceFPS: sourceFPS, targetFPS: targetFPS, frameOffset: frameOffset)
    }

    private static func nominalRate(_ fps: Double) -> Int? {
        guard fps.isFinite, fps > 0, fps < 1000 else { return nil }
        return Int(fps.rounded())
    }

    private static func supportsDropFrame(_ fps: Double) -> Bool {
        abs(fps - 30000.0 / 1001.0) < 0.01 || abs(fps - 60000.0 / 1001.0) < 0.01
    }

    private static func dropCount(nominal: Int) -> Int {
        nominal == 60 ? 4 : 2
    }

    private static func frameNumber(_ tc: VideoTimecode, nominal: Int, dropFrame: Bool) -> Int {
        let totalMinutes = tc.hours * 60 + tc.minutes
        var value = (tc.hours * 3600 + tc.minutes * 60 + tc.seconds) * nominal + tc.frames
        if dropFrame { value -= dropCount(nominal: nominal) * (totalMinutes - totalMinutes / 10) }
        return value
    }

    private static func timecode(frame: Int, nominal: Int, dropFrame: Bool) -> VideoTimecode {
        let framesPerDay = nominal * 86400 - (dropFrame ? dropCount(nominal: nominal) * 6 * 24 : 0)
        var remaining = ((frame % framesPerDay) + framesPerDay) % framesPerDay
        var minute = 0
        let drop = dropFrame ? dropCount(nominal: nominal) : 0
        while minute < 24 * 60 {
            let count = dropFrame && minute % 10 != 0 ? nominal * 60 - drop : nominal * 60
            if remaining < count { break }
            remaining -= count
            minute += 1
        }
        if dropFrame && minute % 10 != 0 { remaining += drop }
        let h = minute / 60, m = minute % 60, s = remaining / nominal, f = remaining % nominal
        return VideoTimecode(hours: h, minutes: m, seconds: s, frames: f, dropFrame: dropFrame)
    }
}
