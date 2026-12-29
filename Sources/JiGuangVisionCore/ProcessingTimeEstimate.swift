import Foundation

/// A partial preview can be useful in the inspector, but it is never a prior
/// for a running job. Bind each complete estimate to its exact queue and recipe.
package struct QueueTimeEstimate: Sendable {
    package static let limit = 500
    private let inputs: [URL]
    private let mode: TaskMode
    private let options: ProcessingOptions
    private let tools: ToolchainStatus
    private let total: Double

    package init?(
        inputs: [URL], options: ProcessingOptions, tools: ToolchainStatus, image: ImageUpscaleEstimateSummary?
    ) {
        guard !inputs.isEmpty, let image, image.imageCount == inputs.count,
              image.seconds.isFinite, image.seconds > 0 else { return nil }
        self.inputs = inputs.map(\.standardizedFileURL)
        mode = .imageUpscale
        self.options = options
        self.tools = tools
        total = image.seconds
    }

    package init?(
        inputs: [URL], mode: TaskMode, options: ProcessingOptions, tools: ToolchainStatus,
        workloads: [VideoWorkload], upscale: VideoUpscaleEstimateSummary?, interpolation: Double?
    ) {
        guard !mode.expectsImages, (1...Self.limit).contains(inputs.count), inputs.count == workloads.count,
              workloads.allSatisfy({ $0.frameCount > 0 && $0.width > 0 && $0.height > 0 }),
              !mode.performsUpscale || upscale?.videoCount == inputs.count,
              !mode.performsInterpolation || (interpolation ?? 0) > 0 else { return nil }
        for (index, input) in inputs.enumerated() where options.videoRange(for: input) != nil {
            guard workloads[index].duration > 0 else { return nil }
        }
        let seconds = (mode.performsUpscale ? upscale?.seconds ?? 0 : 0)
            + (mode.performsInterpolation ? interpolation ?? 0 : 0)
        guard seconds.isFinite, seconds > 0 else { return nil }
        self.inputs = inputs.map(\.standardizedFileURL)
        self.mode = mode
        self.options = options
        self.tools = tools
        total = seconds
    }

    package func seconds(
        selected: [URL], queued: [URL]?, mode: TaskMode, options: ProcessingOptions, tools: ToolchainStatus,
        computing: Bool, retrying: Bool
    ) -> Double? {
        guard !computing, !retrying, let queued, mode == self.mode, options == self.options,
              tools == self.tools, selected.count == inputs.count, queued.count == inputs.count,
              selected.map(\.standardizedFileURL) == inputs, queued.map(\.standardizedFileURL) == inputs
        else { return nil }
        return total
    }
}

/// All timestamps come from the same monotonic clock. No wall-clock reads or
/// timers are needed to replay a run, including multiple intervals on pause.
public struct ProcessingTimeEstimate: Sendable {
    public struct Snapshot: Sendable, Equatable {
        public let elapsed: TimeInterval
        public let remaining: TimeInterval?
    }

    private let start: TimeInterval
    private let initialEstimate: TimeInterval?
    private var pausedAt: TimeInterval?
    private var pausedDuration: TimeInterval = 0
    private var estimatedTotal: TimeInterval?
    private var lastSample: TimeInterval = 0

    public init(start: TimeInterval, estimatedSeconds: TimeInterval? = nil) {
        self.start = start
        initialEstimate = estimatedSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public mutating func setPaused(_ paused: Bool, at now: TimeInterval) {
        if paused {
            if pausedAt == nil { pausedAt = now }
        } else if let pausedAt {
            pausedDuration += max(0, now - pausedAt)
            self.pausedAt = nil
        }
    }

    public func elapsed(at now: TimeInterval) -> TimeInterval {
        max(0, (pausedAt ?? now) - start - pausedDuration)
    }

    public mutating func sample(progress: Double, at now: TimeInterval) -> Snapshot {
        let elapsed = elapsed(at: now)
        guard elapsed >= 3, progress.isFinite, progress >= 0.02, progress < 1 else {
            return Snapshot(elapsed: elapsed, remaining: nil)
        }
        // Take the final active sample even if Pause beat the next timer tick.
        // During the pause elapsed is constant, so it cannot advance the filter.
        if elapsed > lastSample {
            // Preparation can move the bar well before the first slow tile.
            // Fade out the queue estimate as the observed rate becomes useful.
            let observed = elapsed / progress
            let priorWeight = max(0, 1 - max(progress, elapsed / (initialEstimate ?? elapsed)))
            let total = observed + ((initialEstimate ?? observed) - observed) * priorWeight
            let weight = 1 - exp(-(elapsed - lastSample) / 5)
            estimatedTotal = estimatedTotal.map { $0 + weight * (total - $0) } ?? total
            lastSample = elapsed
        }
        return Snapshot(elapsed: elapsed, remaining: estimatedTotal.map { max(1, $0 - elapsed) })
    }
}
