import Foundation

/// One meter per URLSession task. Start at the first actual byte count so
/// neither connection setup nor previously saved bytes inflate the estimate.
package struct UpdateDownloadMeter: Sendable {
    private var baseline: (bytes: Int64, time: ContinuousClock.Instant)?
    private var lastSample: (bytes: Int64, time: ContinuousClock.Instant)?
    private var rate: Double?
    static let staleInterval: Duration = .seconds(4)

    package init() {}

    package mutating func sample(
        bytes: Int64, expected: Int64, manifestLength: Int64, now: ContinuousClock.Instant
    ) -> UpdateDownloadProgress {
        let count = max(0, bytes)
        defer { lastSample = (count, now) }
        if let baseline, let lastSample, count >= lastSample.bytes,
           now >= lastSample.time, lastSample.time.duration(to: now) < Self.staleInterval {
            let elapsed = baseline.time.duration(to: now)
            if elapsed >= .milliseconds(500) {
                let instantaneous = Double(count - baseline.bytes) / (elapsed / .seconds(1))
                rate = instantaneous > 0 ? rate.map { $0 * 0.65 + instantaneous * 0.35 } ?? instantaneous : nil
                self.baseline = (count, now)
            }
        } else {
            baseline = (count, now)
            rate = nil
        }

        var progress = UpdateDownloadProgress(bytesWritten: count, expectedBytes: expected, manifestLength: manifestLength)
        if let rate, rate.isFinite, rate > 0, count < (progress.totalBytes ?? .max) {
            progress.measurement = .init(bytesPerSecond: rate, time: now)
        }
        return progress
    }
}

extension UpdateDownloadProgress {
    struct Measurement: Sendable, Equatable {
        let bytesPerSecond: Double
        let time: ContinuousClock.Instant
    }

    package var remainingSeconds: Int? {
        guard let measurement, let totalBytes, bytesWritten >= 0, bytesWritten < totalBytes else { return nil }
        return Int(exactly: (Double(totalBytes - bytesWritten) / measurement.bytesPerSecond).rounded(.up))
    }

    package func transferText(at now: ContinuousClock.Instant) -> String? {
        guard let measurement, measurement.time <= now,
              measurement.time.duration(to: now) < UpdateDownloadMeter.staleInterval else { return nil }
        let megabytes = measurement.bytesPerSecond / 1_000_000
        let speed = megabytes < 0.01 ? "低于 0.01 MB/s" : String(format: "%.2f MB/s", megabytes)
        guard let seconds = remainingSeconds else { return speed }
        let duration: String
        switch seconds {
        case 0..<60: duration = "\(seconds) 秒"
        case 60..<3600: duration = "\((seconds + 59) / 60) 分钟"
        case 3600..<86_400: duration = "\((seconds + 3599) / 3600) 小时"
        default: duration = "1 天以上"
        }
        return "\(speed) · 预计还需 \(duration)"
    }
}
