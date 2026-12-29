import CoreGraphics
import Foundation
import ImageIO

/// Turns tool percentages into a monotonic stream with a minimum step, so
/// repeated or regressing values do not refresh the interface.
public struct PercentProgressCoalescer: Sendable {
    public let minimumStep: Double
    public private(set) var lastEmittedPercent: Double?

    public init(minimumStep: Double = 1) {
        self.minimumStep = max(0.01, minimumStep)
    }

    public mutating func consume(reportedPercent: Double) -> Double? {
        guard reportedPercent.isFinite else { return nil }
        var effectivePercent = min(100, max(0, reportedPercent))
        if let lastEmittedPercent {
            effectivePercent = max(lastEmittedPercent, effectivePercent)
            guard lastEmittedPercent < 100 else { return nil }
            guard effectivePercent >= 100 || effectivePercent - lastEmittedPercent >= minimumStep else {
                return nil
            }
        }
        lastEmittedPercent = effectivePercent
        return effectivePercent
    }
}

/// Real-ESRGAN prints one percentage line per tile, restarting near 0% for
/// every image and never reaching 100%, and with `-v` one
/// "<input> -> <output> done" line after saving each image. Its GPU workers
/// interleave tile lines from different images, so finished images are
/// counted only from save lines; the latest percentage refines progress
/// within the image in flight.
public struct RealESRGANProgressTracker: Sendable {
    public let expectedItemCount: Int
    public private(set) var completedItemCount = 0
    var inFlightPercent = 0.0

    public init(expectedItemCount: Int) {
        self.expectedItemCount = max(1, expectedItemCount)
    }

    /// Returns overall progress (0–100) after a save or percentage line, and
    /// nil for any other output.
    public mutating func consume(line: String) -> Double? {
        if line.hasSuffix(" done"), line.contains(" -> ") {
            completedItemCount = min(expectedItemCount, completedItemCount + 1)
            inFlightPercent = 0
        } else if let percent = MediaProcessor.lastPercent(in: line) {
            inFlightPercent = min(100, max(0, percent))
        } else {
            return nil
        }
        let inFlightItems = completedItemCount < expectedItemCount ? inFlightPercent / 100 : 0
        return (Double(completedItemCount) + inFlightItems) / Double(expectedItemCount) * 100
    }
}

private final class LockedPercentProgressCoalescer: @unchecked Sendable {
    let lock = NSLock()
    var coalescer = PercentProgressCoalescer()

    func consume(reportedPercent: Double) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return coalescer.consume(reportedPercent: reportedPercent)
    }
}

/// Turns Real-ESRGAN output into interface updates. Percentages are merged
/// in 1 % steps, but every finished image is reported as well, so the frame
/// count keeps moving when one image takes several seconds on the GPU.
public struct RealESRGANProgressReporter: Sendable {
    public enum Update: Sendable, Equatable {
        case progress(percent: Double, completed: Int)
        case unchanged
        case other
    }

    var tracker: RealESRGANProgressTracker
    var coalescer = PercentProgressCoalescer()
    var reportedCompletedCount = 0
    var firstCompletionAt: Date?
    var latestCompletionAt: Date?

    public init(expectedItemCount: Int) {
        tracker = RealESRGANProgressTracker(expectedItemCount: expectedItemCount)
    }

    /// Average time per image measured from the first finished image, so the
    /// model load before it does not count; nil until two images are done.
    public var secondsPerItem: Double? {
        let completed = tracker.completedItemCount
        guard completed >= 2, let first = firstCompletionAt, let latest = latestCompletionAt else { return nil }
        let seconds = latest.timeIntervalSince(first) / Double(completed - 1)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    public mutating func consume(line: String, now: Date = Date()) -> Update {
        let completedBefore = tracker.completedItemCount
        guard let overall = tracker.consume(line: line) else { return .other }
        let completed = tracker.completedItemCount
        if completed > completedBefore {
            if firstCompletionAt == nil { firstCompletionAt = now }
            latestCompletionAt = now
        }
        if let percent = coalescer.consume(reportedPercent: overall) {
            reportedCompletedCount = completed
            return .progress(percent: percent, completed: completed)
        }
        if completed > reportedCompletedCount, let lastPercent = coalescer.lastEmittedPercent {
            // At a save line the overall value is completed / expected, which
            // is never below anything reported earlier, so the bar still only
            // moves forward.
            reportedCompletedCount = completed
            return .progress(percent: max(lastPercent, overall), completed: completed)
        }
        return .unchanged
    }
}

private final class LockedRealESRGANProgress: @unchecked Sendable {
    let lock = NSLock()
    var reporter: RealESRGANProgressReporter

    init(expectedItemCount: Int) {
        reporter = RealESRGANProgressReporter(expectedItemCount: expectedItemCount)
    }

    func consume(line: String) -> (update: RealESRGANProgressReporter.Update, secondsPerItem: Double?) {
        lock.lock()
        defer { lock.unlock() }
        let update = reporter.consume(line: line)
        return (update, reporter.secondsPerItem)
    }
}

// External tool arguments, and turning their output into progress and diagnostics.
extension MediaProcessor {
    package func realESRGANArguments(
        input: URL,
        output: URL,
        models: URL,
        options: ProcessingOptions,
        inferenceScale: Int,
        outputIsDirectory: Bool = false,
        profile: EnginePerformanceProfile = .current
    ) -> [String] {
        var arguments = [
            "-i", input.path,
            "-o", output.path,
            "-s", String(inferenceScale),
            "-n", options.currentModel.engineModelName(forInferenceScale: inferenceScale),
            "-m", models.path,
            "-t", String(options.tileSize),
            "-j", profile.realESRGANJobs(outputIsDirectory: outputIsDirectory),
            "-g", "0",
            "-f", "png",
            // One "<input> -> <output> done" line per saved image is the only
            // reliable per-frame signal; percentages are per tile.
            "-v",
        ]
        if options.useTTA { arguments.append("-x") }
        return arguments
    }

    /// The upstream executable can return exit code 0 even when its model
    /// graph did not load. Treat these diagnostics as a hard failure so a
    /// fallback resize is never mistaken for valid AI output.
    public static func realESRGANDiagnosticIssue(in output: String) -> String? {
        let normalized = output.lowercased()
        let fatalMarkers = [
            "parse magic failed",
            "network graph not ready",
            "load_model",
            "modelbin",
            "read float16_weights failed",
            "failed to load",
            "find_blob_index_by_name data failed",
            "find_blob_index_by_name output failed",
        ]
        guard fatalMarkers.contains(where: normalized.contains) else { return nil }
        return "Real-ESRGAN 模型加载失败；请重新运行环境准备或重新安装应用，确认模型文件已完整下载"
    }

    func percentForwarder(
        start: Double,
        end: Double,
        stage: String,
        progress: @escaping ProgressHandler
    ) -> @Sendable (String) -> Void {
        let coalescer = LockedPercentProgressCoalescer()
        return { text in
            let lines = text.split(whereSeparator: { $0.isNewline })
            for lineSlice in lines {
                let line = String(lineSlice)
                if line.contains("dlopen failed dlopen(libvulkan.1.dylib") { continue }
                if let reportedPercent = Self.lastPercent(in: line) {
                    guard let percent = coalescer.consume(reportedPercent: reportedPercent) else { continue }
                    let fraction = start + (end - start) * percent / 100
                    progress(ProgressUpdate(fraction: fraction, stage: stage, detail: line))
                } else if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    progress(ProgressUpdate(fraction: start, stage: stage, detail: line, kind: .log))
                }
            }
            if lines.isEmpty && !text.isEmpty {
                progress(ProgressUpdate(fraction: start, stage: stage, detail: text, kind: .log))
            }
        }
    }

    /// Directory runs pass the number of images so the detail can show
    /// finished frames. Video chunks also pass the cost key and frame size so
    /// the measured speed can calibrate time estimates.
    func realESRGANProgressForwarder(
        start: Double,
        end: Double,
        stage: String,
        expectedItemCount: Int? = nil,
        costKey: AIUpscaleCostKey? = nil,
        inputMegapixels: Double? = nil,
        progress: @escaping ProgressHandler
    ) -> @Sendable (String) -> Void {
        let tracker = LockedRealESRGANProgress(expectedItemCount: expectedItemCount ?? 1)
        return { text in
            for lineSlice in text.split(whereSeparator: { $0.isNewline }) {
                let line = String(lineSlice)
                if line.contains("dlopen failed dlopen(libvulkan.1.dylib") { continue }
                let outcome = tracker.consume(line: line)
                switch outcome.update {
                case .progress(let percent, let completed):
                    let detail = expectedItemCount.map {
                        String(format: "%.1f%% · 已处理 %d/%d 帧", percent, completed, $0)
                            + (outcome.secondsPerItem.map(Self.frameRateDescription) ?? "")
                    } ?? String(format: "%.1f%%", percent)
                    var sample: AIUpscaleCostSample?
                    if let costKey, let inputMegapixels, inputMegapixels > 0, let seconds = outcome.secondsPerItem {
                        sample = AIUpscaleCostSample(key: costKey, secondsPerInputMegapixel: seconds / inputMegapixels)
                    }
                    progress(ProgressUpdate(
                        fraction: start + (end - start) * percent / 100,
                        stage: stage,
                        detail: detail,
                        aiCostSample: sample
                    ))
                case .unchanged:
                    continue
                case .other:
                    if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        progress(ProgressUpdate(fraction: start, stage: stage, detail: line, kind: .log))
                    }
                }
            }
        }
    }

    func logForwarder(stage: String, progress: @escaping ProgressHandler) -> @Sendable (String) -> Void {
        { text in
            for line in text.split(whereSeparator: { $0.isNewline }) where !line.isEmpty {
                progress(ProgressUpdate(fraction: 0, stage: stage, detail: String(line), kind: .log))
            }
        }
    }

    func ffmpegProgressForwarder(
        start: Double,
        end: Double,
        stage: String,
        expectedDuration: Double? = nil,
        expectedFrameCount: Int? = nil,
        progress: @escaping ProgressHandler
    ) -> @Sendable (String) -> Void {
        let parser = FFmpegProgressParser(
            expectedDuration: expectedDuration,
            expectedFrameCount: expectedFrameCount
        )
        return { text in
            for event in parser.consume(text) {
                switch event {
                case .progress(let sample):
                    let fraction = start + (end - start) * sample.fraction
                    let percent = sample.fraction * 100
                    let detail: String
                    if let expectedFrameCount, let frame = sample.frame {
                        detail = String(
                            format: "已处理 %d/%d 帧 · %.0f%%",
                            min(frame, expectedFrameCount),
                            expectedFrameCount,
                            percent
                        )
                    } else if let expectedDuration, let elapsed = sample.elapsedSeconds {
                        detail = String(
                            format: "已处理 %.1f/%.1f 秒 · %.0f%%",
                            min(elapsed, expectedDuration),
                            expectedDuration,
                            percent
                        )
                    } else {
                        detail = String(format: "%.0f%%", percent)
                    }
                    progress(ProgressUpdate(fraction: fraction, stage: stage, detail: detail))
                case .log(let line):
                    progress(ProgressUpdate(fraction: start, stage: stage, detail: line, kind: .log))
                }
            }
        }
    }

    /// " · 约 8.1 秒/帧" for slow models, " · 约 12.5 帧/秒" for fast ones.
    public static func frameRateDescription(secondsPerItem seconds: Double) -> String {
        seconds >= 1
            ? String(format: " · 约 %.1f 秒/帧", seconds)
            : String(format: " · 约 %.1f 帧/秒", 1 / seconds)
    }

    static func lastPercent(in text: String) -> Double? {
        guard let range = text.range(of: #"([0-9]+(?:\.[0-9]+)?)%"#, options: .regularExpression) else { return nil }
        return Double(text[range].dropLast())
    }
}
