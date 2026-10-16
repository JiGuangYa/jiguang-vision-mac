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
    private var inFlightPercent = 0.0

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
    private let lock = NSLock()
    private var coalescer = PercentProgressCoalescer()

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

    private var tracker: RealESRGANProgressTracker
    private var coalescer = PercentProgressCoalescer()
    private var reportedCompletedCount = 0
    private var firstCompletionAt: Date?
    private var latestCompletionAt: Date?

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
    private let lock = NSLock()
    private var reporter: RealESRGANProgressReporter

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

/// The source frames one video chunk extracts. Consecutive chunks are
/// contiguous, so together they cover every frame exactly once.
public struct VideoChunkFrameRange: Sendable, Equatable {
    public let index: Int
    public let firstFrame: Int
    /// `nil` for the final chunk, which reads to the end of the stream.
    public let frameCount: Int?

    public var isFinal: Bool { frameCount == nil }

    fileprivate init(index: Int, firstFrame: Int, frameCount: Int?) {
        self.index = index
        self.firstFrame = firstFrame
        self.frameCount = frameCount
    }
}

public struct InterpolationChunkFramePlan: Sendable, Equatable {
    public let inputFrameCount: Int
    public let generatedFrameCount: Int
    public let discardedTrailingFrameCount: Int
    public let retainedFrameCount: Int

    fileprivate init(
        inputFrameCount: Int,
        generatedFrameCount: Int,
        discardedTrailingFrameCount: Int,
        retainedFrameCount: Int
    ) {
        self.inputFrameCount = inputFrameCount
        self.generatedFrameCount = generatedFrameCount
        self.discardedTrailingFrameCount = discardedTrailingFrameCount
        self.retainedFrameCount = retainedFrameCount
    }
}

private struct InterpolationSceneSignature {
    let rgb: [Double]
    let histogram: [Double]
}

public final class MediaProcessor: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (ProgressUpdate) -> Void
    public typealias EncoderFallbackHandler = @Sendable (EncoderFallbackRequest) async -> Bool
    public typealias RecoveryCheckpointHandler = @Sendable (ProcessingSessionChange) throws -> Void

    /// Temporary video frames favor fast, lossless PNG encoding. Level 1 keeps
    /// decoded pixels identical while avoiding the much heavier default zlib
    /// work; final user-facing PNGs retain their existing compression policy.
    public static let intermediatePNGCompressionLevel = 1

    /// Real-ESRGAN decodes upright JPEG, PNG and WebP directly. Rotated images
    /// and every other format are rewritten by ImageIO as an upright PNG.
    /// FFmpeg must not do this conversion: it demuxes only the first 512×512
    /// tile of a grid HEIC, which silently replaced the whole photo.
    public static func requiresNormalizedImageInput(_ input: URL, orientation: Int) -> Bool {
        orientation != 1 || !SupportedMedia.nativeUpscaleExtensions.contains(input.pathExtension.lowercased())
    }

    /// FFmpeg's image2 muxer and demuxer read every `%` in a sequence path as
    /// a pattern directive, so an output folder such as "50%off" broke frame
    /// extraction and encoding; `%%` is its literal percent sign.
    public static func frameSequencePattern(in directory: URL) -> String {
        directory.path.replacingOccurrences(of: "%", with: "%%") + "/%08d.png"
    }

    /// Frame rates reach FFmpeg as fractions. A decimal such as "29.970030"
    /// produced the non-standard rate and time base 979001/32666 instead of
    /// 30000/1001. Probed rates are exact fractions, so the smallest
    /// denominator up to 1001 that reproduces the value restores them;
    /// anything else keeps the decimal form.
    public static func frameRateArgument(_ fps: Double) -> String {
        if fps.isFinite, fps > 0 {
            for denominator in 1...1_001 {
                let numerator = (fps * Double(denominator)).rounded()
                guard numerator >= 1, numerator <= Double(Int32.max) else { continue }
                if abs(numerator / Double(denominator) - fps) <= fps * 1e-9 {
                    return denominator == 1 ? String(Int(numerator)) : "\(Int(numerator))/\(denominator)"
                }
            }
        }
        return String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), fps)
    }

    /// The storage budget remains the primary chunk limit. This ceiling keeps
    /// directory sizes bounded while avoiding needless model/process restarts
    /// for low-resolution and interpolation-only videos.
    public static let maximumVideoChunkFrames = 600

    /// Converts the usable storage budget into a bounded source-frame count.
    /// The minimum guarantees forward progress; the maximum prevents tiny
    /// media from creating directories with an excessive number of entries.
    public static func videoChunkFrameCount(
        storageBudgetBytes: Double,
        estimatedBytesPerSourceFrame: Double,
        minimumFrames: Int = 8
    ) -> Int {
        let minimum = max(1, minimumFrames)
        guard storageBudgetBytes.isFinite,
              estimatedBytesPerSourceFrame.isFinite,
              storageBudgetBytes >= 0,
              estimatedBytesPerSourceFrame > 0 else {
            return minimum
        }
        let budgetFrames = storageBudgetBytes / max(1, estimatedBytesPerSourceFrame)
        return max(minimum, Int(min(Double(Self.maximumVideoChunkFrames), budgetFrames)))
    }

    /// Plans a chunk only when at least half a frame remains after the
    /// previous boundary. Probed durations are rounded up to the microsecond
    /// (32 frames at 23.976 fps report 32.00001 frames), so a plain ceiling
    /// planned a trailing chunk that extracted zero frames and failed the job
    /// after every earlier chunk had already been processed.
    public static func videoChunkCount(sourceFrameEstimate: Double, framesPerChunk: Int) -> Int {
        guard sourceFrameEstimate.isFinite, sourceFrameEstimate > 0, framesPerChunk > 0 else { return 1 }
        return max(1, Int(ceil((sourceFrameEstimate - 0.5) / Double(framesPerChunk))))
    }

    /// Containers that store a frame count give it exactly; otherwise the
    /// probed video duration is converted to frames, and the chunk planner
    /// tolerates that rounding by half a frame.
    public static func videoSourceFrameEstimate(for probe: MediaProbe) -> Double {
        probe.frameCountIsReported ? Double(probe.frameCount) : probe.duration * probe.fps
    }

    /// Chunks are planned in source frames rather than seconds: chunk `index`
    /// starts at frame `index * framesPerChunk`. Only the final chunk is
    /// open-ended, so a low frame estimate cannot drop trailing frames.
    public static func videoChunkFrameRange(
        index: Int,
        chunkCount: Int,
        framesPerChunk: Int
    ) -> VideoChunkFrameRange? {
        guard framesPerChunk > 0, index >= 0, index < chunkCount else { return nil }
        let (firstFrame, firstOverflow) = index.multipliedReportingOverflow(by: framesPerChunk)
        let (_, endOverflow) = firstFrame.addingReportingOverflow(framesPerChunk)
        guard !firstOverflow, !endOverflow else { return nil }
        return VideoChunkFrameRange(
            index: index,
            firstFrame: firstFrame,
            frameCount: index + 1 < chunkCount ? framesPerChunk : nil
        )
    }

    /// Chunk windows open half a frame before a frame's nominal presentation
    /// time. Matroska and WebM store millisecond timestamps that stray up to
    /// 0.5 ms from the frame grid. Cuts placed exactly on the grid, with a
    /// `-t` measured from the first decoded frame, let neighbouring chunks
    /// both keep the boundary frame: 90 frames at 30 fps in chunks of 8
    /// extracted 94. Half a frame clears any such rounding.
    public static func videoChunkBoundaryTime(
        beforeFrame frame: Int,
        fps: Double,
        videoStartTime: Double
    ) -> Double {
        videoStartTime + (Double(frame) - 0.5) / fps
    }

    /// Seconds decoded before a chunk's window opens. MPEG-TS has no keyframe
    /// index, so a seek lands on an arbitrary packet and the decoder drops
    /// frames until the next keyframe; starting early lets that keyframe
    /// arrive before the window. Indexed containers already seek to a
    /// keyframe, so this adds decoding only where keyframes are dense.
    private static let videoChunkSeekPreroll: Double = 3

    /// Selects one chunk's frames by absolute presentation time. `-copyts`
    /// keeps source timestamps, so every chunk's `trim` compares against the
    /// same half-frame boundaries and adjacent windows partition the stream.
    /// A `-frames:v` cap alone would silently take later frames whenever a
    /// seek landed past the window. The first chunk has no lower bound and the
    /// final chunk no upper bound, so frames off the nominal grid at either
    /// end of the stream are never lost.
    public static func videoChunkExtractionArguments(
        input: URL,
        chunk: VideoChunkFrameRange,
        probe: MediaProbe,
        outputDirectory: URL
    ) -> [String] {
        func boundary(beforeFrame frame: Int) -> Double {
            videoChunkBoundaryTime(beforeFrame: frame, fps: probe.fps, videoStartTime: probe.videoStartTime)
        }
        var arguments = [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y", "-copyts",
        ]
        var trimBounds: [String] = []
        if chunk.firstFrame > 0 {
            let windowStart = boundary(beforeFrame: chunk.firstFrame)
            // Input -ss counts from the container start, not the video start.
            let seek = windowStart - videoChunkSeekPreroll - probe.containerStartTime
            if seek > 0 {
                arguments += ["-ss", decimalArgument(seek)]
            }
            trimBounds.append("start=\(decimalArgument(windowStart))")
        }
        arguments += ["-i", input.path, "-map", "0:v:0"]
        if let frameCount = chunk.frameCount {
            trimBounds.append("end=\(decimalArgument(boundary(beforeFrame: chunk.firstFrame + frameCount)))")
        }
        if !trimBounds.isEmpty {
            arguments += ["-vf", "trim=" + trimBounds.joined(separator: ":")]
        }
        return arguments + [
            "-fps_mode", "passthrough",
            "-compression_level", String(intermediatePNGCompressionLevel),
            frameSequencePattern(in: outputDirectory),
        ]
    }

    /// A chunk short of its planned frames means a seek landed past its first
    /// frame; a surplus means timestamps stray from the nominal frame grid.
    /// Either would reach the output as a skipped or repeated frame, which
    /// output validation cannot see because it counts what was extracted.
    public static func videoChunkExtractionIssue(
        chunk: VideoChunkFrameRange,
        extractedFrameCount: Int,
        previouslyExtractedFrameCount: Int,
        reportedSourceFrameCount: Int?
    ) -> String? {
        let consequence = "源视频无法按帧精确切分，继续处理会在分段边界跳帧或重复画面。可先转换为恒定帧率的 MP4 后重试。"
        if let expected = chunk.frameCount {
            guard extractedFrameCount != expected else { return nil }
            return "画面提取帧数不一致：第 \(chunk.index + 1) 段应为 \(expected) 帧，实际为 \(extractedFrameCount) 帧。\(consequence)"
        }
        guard let reportedSourceFrameCount else { return nil }
        let (total, overflow) = previouslyExtractedFrameCount.addingReportingOverflow(extractedFrameCount)
        guard overflow || total != reportedSourceFrameCount else { return nil }
        return "画面提取帧数不一致：源视频共 \(reportedSourceFrameCount) 帧，各分段合计 \(total) 帧。\(consequence)"
    }

    /// RIFE pads the final source frame to reach `N * factor` outputs. For a
    /// non-final chunk those padded frames would create a pause and omit the
    /// interpolation across the chunk boundary. The next chunk therefore
    /// prepends the preceding source frame, while every non-final chunk drops
    /// its padded final block. Across all chunks the retained total remains
    /// exactly `sourceFrameCount * factor` with the same pairwise results as a
    /// single uninterrupted RIFE invocation.
    public static func interpolationChunkFramePlan(
        sourceFrameCount: Int,
        interpolationFactor: Int,
        hasLeadingContext: Bool,
        hasFollowingChunk: Bool
    ) -> InterpolationChunkFramePlan? {
        guard sourceFrameCount > 0, interpolationFactor > 1 else { return nil }
        let leadingContextCount = hasLeadingContext ? 1 : 0
        let (inputFrameCount, inputOverflow) = sourceFrameCount.addingReportingOverflow(leadingContextCount)
        guard !inputOverflow else { return nil }
        let (generatedFrameCount, outputOverflow) = inputFrameCount.multipliedReportingOverflow(
            by: interpolationFactor
        )
        guard !outputOverflow else { return nil }
        let discardedTrailingFrameCount = hasFollowingChunk ? interpolationFactor : 0
        guard generatedFrameCount > discardedTrailingFrameCount else { return nil }
        return InterpolationChunkFramePlan(
            inputFrameCount: inputFrameCount,
            generatedFrameCount: generatedFrameCount,
            discardedTrailingFrameCount: discardedTrailingFrameCount,
            retainedFrameCount: generatedFrameCount - discardedTrailingFrameCount
        )
    }

    /// RIFE's directory mode places each source-frame anchor at the first
    /// output of a `factor`-sized block. At a hard cut, only the remaining
    /// `factor - 1` intermediate frames must be replaced; the next source
    /// anchor and the global frame count stay unchanged.
    public static func interpolationSceneCutReplacementFrameRange(
        pairStartPosition: Int,
        interpolationFactor: Int
    ) -> ClosedRange<Int>? {
        guard pairStartPosition >= 0, interpolationFactor > 1 else { return nil }
        let (blockOffset, multiplicationOverflow) = pairStartPosition.multipliedReportingOverflow(
            by: interpolationFactor
        )
        guard !multiplicationOverflow else { return nil }
        let (lowerBound, lowerOverflow) = blockOffset.addingReportingOverflow(2)
        let (nextPosition, positionOverflow) = pairStartPosition.addingReportingOverflow(1)
        guard !lowerOverflow, !positionOverflow else { return nil }
        let (upperBound, upperOverflow) = nextPosition.multipliedReportingOverflow(
            by: interpolationFactor
        )
        guard !upperOverflow, lowerBound <= upperBound else { return nil }
        return lowerBound...upperBound
    }

    /// Uses a small sRGB sample so scene-cut analysis remains independent of
    /// video resolution and adds no external runtime dependency. Thresholds
    /// intentionally target hard cuts and abrupt flashes; gradual fades keep
    /// their normal RIFE interpolation.
    public static func interpolationSceneCutDetected(
        between previousFrame: URL,
        and currentFrame: URL
    ) throws -> Bool {
        let previous = try interpolationSceneSignature(at: previousFrame)
        let current = try interpolationSceneSignature(at: currentFrame)
        return isInterpolationSceneCut(previous, current)
    }

    private static func interpolationSceneSignature(at frame: URL) throws -> InterpolationSceneSignature {
        guard let source = CGImageSourceCreateWithURL(frame as CFURL, nil) else {
            throw ProcessorError.outputValidationFailed(
                "切镜分析无法读取源帧：\(frame.lastPathComponent)"
            )
        }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 64,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw ProcessorError.outputValidationFailed(
                "切镜分析无法解码源帧：\(frame.lastPathComponent)"
            )
        }

        let sampleWidth = 32
        let sampleHeight = 32
        var pixels = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: &pixels,
                width: sampleWidth,
                height: sampleHeight,
                bitsPerComponent: 8,
                bytesPerRow: sampleWidth * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw ProcessorError.outputValidationFailed("无法创建 RIFE 切镜分析样本")
        }
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))

        let histogramBinCount = 8
        let pixelCount = sampleWidth * sampleHeight
        var rgb: [Double] = []
        rgb.reserveCapacity(pixelCount * 3)
        var histogram = [Double](repeating: 0, count: histogramBinCount * 3)
        for pixelIndex in 0..<pixelCount {
            let offset = pixelIndex * 4
            for channel in 0..<3 {
                let value = Double(pixels[offset + channel]) / 255
                rgb.append(value)
                let bin = min(histogramBinCount - 1, Int(value * Double(histogramBinCount)))
                histogram[channel * histogramBinCount + bin] += 1
            }
        }
        let normalization = Double(pixelCount)
        for index in histogram.indices {
            histogram[index] /= normalization
        }
        return InterpolationSceneSignature(rgb: rgb, histogram: histogram)
    }

    private static func isInterpolationSceneCut(
        _ previous: InterpolationSceneSignature,
        _ current: InterpolationSceneSignature
    ) -> Bool {
        guard previous.rgb.count == current.rgb.count,
              previous.histogram.count == current.histogram.count,
              !previous.rgb.isEmpty else {
            return true
        }
        var absoluteDifference = 0.0
        var changedPixelCount = 0
        let pixelCount = previous.rgb.count / 3
        for pixelIndex in 0..<pixelCount {
            let offset = pixelIndex * 3
            let pixelDifference = (
                abs(previous.rgb[offset] - current.rgb[offset])
                    + abs(previous.rgb[offset + 1] - current.rgb[offset + 1])
                    + abs(previous.rgb[offset + 2] - current.rgb[offset + 2])
            ) / 3
            absoluteDifference += pixelDifference
            if pixelDifference >= 0.20 {
                changedPixelCount += 1
            }
        }
        let meanAbsoluteDifference = absoluteDifference / Double(pixelCount)
        let changedPixelFraction = Double(changedPixelCount) / Double(pixelCount)
        let histogramDistance = zip(previous.histogram, current.histogram).reduce(0.0) {
            $0 + abs($1.0 - $1.1)
        } / 6

        // Large spatial changes stand on their own; smaller changes require a
        // matching global-color distribution jump to avoid treating ordinary
        // camera motion as a hard cut.
        return (meanAbsoluteDifference >= 0.34 && changedPixelFraction >= 0.70)
            || (meanAbsoluteDifference >= 0.18
                && changedPixelFraction >= 0.65
                && histogramDistance >= 0.20)
    }

    let runner: ProcessRunner
    private let generativeProcessor: GenerativeImageProcessor
    private let cancellationLock = NSLock()
    private var cancellationRequested = false
    private let childProcessorsLock = NSLock()
    private var activeChildProcessors: [UUID: MediaProcessor] = [:]

    public init(
        runner: ProcessRunner = ProcessRunner(),
        generativeProcessor: GenerativeImageProcessor = GenerativeImageProcessor()
    ) {
        self.runner = runner
        self.generativeProcessor = generativeProcessor
    }

    public func cancel() {
        markCancellationRequested()
        runner.cancel()
        snapshotChildProcessors().forEach { $0.cancel() }
    }

    /// Cancels the active external tool and does not return until that child
    /// has actually exited. App termination uses this stronger boundary so a
    /// delayed SIGKILL cannot be lost when the parent process disappears.
    public func cancelAndWait() async {
        markCancellationRequested()
        await runner.cancelAndWait()
        let children = snapshotChildProcessors()
        await withTaskGroup(of: Void.self) { group in
            for child in children {
                group.addTask { await child.cancelAndWait() }
            }
        }
    }

    private func markCancellationRequested() {
        cancellationLock.lock()
        cancellationRequested = true
        cancellationLock.unlock()
    }

    private func snapshotChildProcessors() -> [MediaProcessor] {
        childProcessorsLock.lock()
        let children = Array(activeChildProcessors.values)
        childProcessorsLock.unlock()
        return children
    }

    func registerChildProcessor(_ processor: MediaProcessor, identifier: UUID) -> Bool {
        cancellationLock.lock()
        let cancelled = cancellationRequested
        cancellationLock.unlock()
        guard !cancelled, !Task.isCancelled else {
            processor.cancel()
            return false
        }
        childProcessorsLock.lock()
        activeChildProcessors[identifier] = processor
        childProcessorsLock.unlock()

        // Close the registration race with cancel(): if cancellation arrived
        // after the first check, the child is now visible and is also stopped
        // directly here.
        cancellationLock.lock()
        let cancelledAfterRegistration = cancellationRequested
        cancellationLock.unlock()
        if cancelledAfterRegistration || Task.isCancelled {
            processor.cancel()
            unregisterChildProcessor(identifier: identifier)
            return false
        }
        return true
    }

    func unregisterChildProcessor(identifier: UUID) {
        childProcessorsLock.lock()
        activeChildProcessors.removeValue(forKey: identifier)
        childProcessorsLock.unlock()
    }

    public func process(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        encoderFallbackHandler: EncoderFallbackHandler? = nil,
        recoveryCheckpointHandler: RecoveryCheckpointHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> [URL] {
        resetCancellation()
        let tools = try validatedTools(for: mode, options: options)
        guard !inputs.isEmpty else { return [] }

        var outputs: [URL] = []
        let encoderSelections = EncoderSelectionCache()
        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let mappedProgress = mappedProgressHandler(
                index: index,
                count: inputs.count,
                input: input,
                progress: progress
            )
            let output = try await processSingle(
                input,
                mode: mode,
                options: options,
                tools: tools,
                encoderSelections: encoderSelections,
                encoderFallbackHandler: encoderFallbackHandler,
                recoveryCheckpointHandler: recoveryCheckpointHandler,
                progress: mappedProgress
            )
            outputs.append(output)
        }
        return outputs
    }

    /// Processes every file independently. Invalid media or a failed quality
    /// gate is recorded for that item while later files continue. Cancellation,
    /// invalid global options, and an unavailable toolchain still terminate the
    /// whole batch because retrying individual files cannot fix those states.
    public func processBatch(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        encoderFallbackHandler: EncoderFallbackHandler? = nil,
        recoveryCheckpointHandler: RecoveryCheckpointHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        resetCancellation()
        let tools = try validatedTools(for: mode, options: options)
        guard !inputs.isEmpty else { return BatchProcessingReport(outputs: [], failures: []) }

        if mode == .imageUpscale,
           options.imageEngine == .faithful,
           options.imageAIStrength > 0,
           inputs.count > 1 {
            return try await processFaithfulImageGroups(
                inputs: inputs,
                options: options,
                tools: tools,
                recoveryCheckpointHandler: recoveryCheckpointHandler,
                progress: progress
            )
        }
        return try await processBatchIndividually(
            inputs: inputs,
            mode: mode,
            options: options,
            tools: tools,
            encoderFallbackHandler: encoderFallbackHandler,
            recoveryCheckpointHandler: recoveryCheckpointHandler,
            progress: progress
        )
    }

    func processBatchIndividually(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderFallbackHandler: EncoderFallbackHandler?,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        var outputs: [URL] = []
        var failures: [BatchProcessingFailure] = []
        let encoderSelections = EncoderSelectionCache()
        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let mappedProgress = mappedProgressHandler(
                index: index,
                count: inputs.count,
                input: input,
                progress: progress
            )
            do {
                let output = try await processSingle(
                    input,
                    mode: mode,
                    options: options,
                    tools: tools,
                    encoderSelections: encoderSelections,
                    encoderFallbackHandler: encoderFallbackHandler,
                    recoveryCheckpointHandler: recoveryCheckpointHandler,
                    progress: mappedProgress
                )
                outputs.append(output)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ProcessorError {
                if error.requiresBatchAbort { throw error }
                failures.append(BatchProcessingFailure(input: input, message: error.localizedDescription))
                mappedProgress(ProgressUpdate(
                    fraction: 1,
                    stage: "文件处理失败",
                    detail: "\(input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile
                ))
            } catch {
                failures.append(BatchProcessingFailure(input: input, message: error.localizedDescription))
                mappedProgress(ProgressUpdate(
                    fraction: 1,
                    stage: "文件处理失败",
                    detail: "\(input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile
                ))
            }
        }
        return BatchProcessingReport(outputs: outputs, failures: failures)
    }

    /// Real-ESRGAN can consume a directory, so images that share an output
    /// volume reuse one model/GPU initialization. Preparation and validation
    /// stay per-file: malformed inputs and missing/bad outputs are isolated in
    /// the same report rather than aborting valid neighbors.
    func processFaithfulImageBatch(
        inputs: [URL],
        options: ProcessingOptions,
        tools: ToolchainStatus,
        outputDirectory: URL,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        guard let realESRGAN = tools.realESRGAN,
              let realESRGANModels = tools.realESRGANModels,
              let ffmpeg = tools.ffmpeg else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-batch-\(UUID().uuidString)", isDirectory: true)
        let preparedDirectory = workRoot.appendingPathComponent("prepared", isDirectory: true)
        let inferenceDirectory = workRoot.appendingPathComponent("inference", isDirectory: true)
        let finalDirectory = workRoot.appendingPathComponent("final", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: inputs.first,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: preparedDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inferenceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: finalDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        let inferenceScale = options.model.inferenceScale(for: options.scale)
        var items: [FaithfulImageBatchItem] = []
        var outputsByIndex = Array<URL?>(repeating: nil, count: inputs.count)
        var failuresByIndex = Array<String?>(repeating: nil, count: inputs.count)

        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let fraction = 0.1 * Double(index + 1) / Double(inputs.count)
            do {
                guard SupportedMedia.accepts(input, for: .imageUpscale) else {
                    throw ProcessorError.unsupportedInput(input)
                }
                let sourceInput = try frozenFidelitySource(input, in: workRoot, options: options)
                let orientedSize = try ImageQualityAuditor.orientedPixelSize(at: sourceInput)
                guard orientedSize.width > 0, orientedSize.height > 0 else {
                    throw ProcessorError.invalidMedia("无法读取图片尺寸：\(input.lastPathComponent)")
                }
                if options.requiresPhotoFidelityProcessing(for: input) {
                    try PhotoFidelityProcessor.validateScaledSize(width: orientedSize.width, height: orientedSize.height, scale: options.scale)
                }
                let identifier = String(format: "%08d", index)
                let orientation = ImageQualityAuditor.orientation(at: sourceInput)
                let preparedInput: URL
                if Self.requiresNormalizedImageInput(input, orientation: orientation) {
                    progress(ProgressUpdate(
                        fraction: fraction,
                        stage: "准备批量图片 · \(index + 1)/\(inputs.count)",
                        detail: orientation != 1
                            ? "应用 EXIF 方向 \(orientation)：\(input.lastPathComponent)"
                            : "转换图片格式：\(input.lastPathComponent)",
                        input: input
                    ))
                    preparedInput = preparedDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                    try await Task.detached(priority: .userInitiated) {
                        try ImageQualityAuditor.writeOrientationNormalizedPNG(from: sourceInput, to: preparedInput)
                    }.value
                } else {
                    preparedInput = preparedDirectory.appendingPathComponent(identifier)
                        .appendingPathExtension(input.pathExtension.lowercased())
                    if options.requiresPhotoFidelityProcessing(for: input) {
                        // AI and interpolation must read the same frozen pixels.
                        try FileManager.default.copyItem(at: sourceInput, to: preparedInput)
                    } else {
                        try stageBatchInput(from: input, to: preparedInput)
                    }
                }
                let preferredOutput = uniqueOutputURL(
                    directory: outputDirectory,
                    baseName: "\(input.deletingPathExtension().lastPathComponent)-\(options.requiresPhotoFidelityProcessing(for: input) ? "Natural" : "AI")-\(options.scale)x",
                    extension: "png"
                )
                let inferenceOutput = inferenceDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                let stagedOutput = inferenceScale == options.scale
                    ? inferenceOutput
                    : finalDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                items.append(FaithfulImageBatchItem(
                    index: index,
                    input: input,
                    preparedInput: preparedInput,
                    inputWidth: orientedSize.width,
                    inputHeight: orientedSize.height,
                    preferredOutput: preferredOutput,
                    inferenceOutput: inferenceOutput,
                    stagedOutput: stagedOutput
                ))
            } catch {
                try rethrowIfCancelled(error)
                failuresByIndex[index] = error.localizedDescription
                progress(ProgressUpdate(
                    fraction: fraction,
                    stage: "文件处理失败",
                    detail: "\(input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile,
                    input: input
                ))
            }
        }

        if !items.isEmpty {
            try checkCancellation()
            progress(ProgressUpdate(
                fraction: 0.1,
                stage: "AI 批量图片超分",
                detail: "一次加载 \(options.model.title) · \(items.count) 张 · \(options.scale)x"
            ))
            do {
                let engineOutput = try await runner.run(
                    executable: realESRGAN,
                    arguments: realESRGANArguments(
                        input: preparedDirectory,
                        output: inferenceDirectory,
                        models: realESRGANModels,
                        options: options,
                        inferenceScale: inferenceScale
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: realESRGANProgressForwarder(
                        start: 0.1,
                        end: 0.78,
                        stage: "AI 批量图片超分",
                        expectedItemCount: items.count,
                        progress: progress
                    )
                )
                if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                    throw ProcessorError.missingTools(issue)
                }
            } catch {
                try rethrowIfCancelled(error)
                for item in items {
                    failuresByIndex[item.index] = error.localizedDescription
                    progress(ProgressUpdate(
                        fraction: 0.8,
                        stage: "文件处理失败",
                        detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                        kind: .failedFile,
                        input: item.input
                    ))
                }
                items.removeAll()
            }
        }

        var inferenceReadyItems: [FaithfulImageBatchItem] = []
        for item in items {
            try checkCancellation()
            guard FileManager.default.fileExists(atPath: item.inferenceOutput.path) else {
                let message = ProcessorError.invalidMedia("超分工具没有生成输出文件").localizedDescription
                failuresByIndex[item.index] = message
                progress(ProgressUpdate(
                    fraction: 0.8,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(message)",
                    kind: .failedFile,
                    input: item.input
                ))
                continue
            }
            inferenceReadyItems.append(item)
        }

        if inferenceScale != options.scale, !inferenceReadyItems.isEmpty {
            let resizeFailures = try await batchImageResizeFailures(
                items: inferenceReadyItems,
                inferenceScale: inferenceScale,
                requestedScale: options.scale,
                ffmpeg: ffmpeg,
                progress: progress
            )
            for item in inferenceReadyItems {
                guard let message = resizeFailures[item.index] else { continue }
                failuresByIndex[item.index] = message
                progress(ProgressUpdate(
                    fraction: 0.88,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(message)",
                    kind: .failedFile,
                    input: item.input
                ))
            }
        }

        var validationItems: [FaithfulImageBatchItem] = []
        for item in inferenceReadyItems where failuresByIndex[item.index] == nil {
            try checkCancellation()
            do {
                try await applyPhotoFidelity(input: item.preparedInput, selectionInput: item.input,
                                             stagedOutput: item.stagedOutput, options: options, fraction: 0.89, progress: progress)
                try validateImageOutputMetadata(
                    item.stagedOutput,
                    expectedWidth: item.inputWidth * options.scale,
                    expectedHeight: item.inputHeight * options.scale
                )
                validationItems.append(item)
            } catch {
                try rethrowIfCancelled(error)
                failuresByIndex[item.index] = error.localizedDescription
                progress(ProgressUpdate(
                    fraction: 0.9,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile,
                    input: item.input
                ))
            }
        }

        if !validationItems.isEmpty {
            let decodeFailures = try await batchImageDecodeFailures(
                items: validationItems,
                requestedScale: options.scale,
                ffmpeg: ffmpeg,
                progress: progress
            )
            for item in validationItems {
                guard let message = decodeFailures[item.index] else { continue }
                failuresByIndex[item.index] = message
                progress(ProgressUpdate(
                    fraction: 0.92,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(message)",
                    kind: .failedFile,
                    input: item.input
                ))
            }
        }

        let qualityItems = validationItems.filter { failuresByIndex[$0.index] == nil }
        if !qualityItems.isEmpty {
            let processorConcurrency = min(
                qualityItems.count,
                Self.imageQualityAuditConcurrency(
                    activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
                )
            )
            let auditWaves = Self.imageQualityAuditExecutionWaves(
                pixelCounts: qualityItems.map {
                    Self.scaledPixelCount(
                        width: $0.inputWidth,
                        height: $0.inputHeight,
                        scale: options.scale
                    )
                },
                maximumConcurrentTasks: processorConcurrency
            )
            let concurrency = auditWaves.map(\.count).max() ?? 1
            progress(ProgressUpdate(
                fraction: 0.92,
                stage: "并行结构质量闸门",
                detail: "最多 \(concurrency) 路 / 96 MP · \(auditWaves.count) 波 · 共 \(qualityItems.count) 张 · 保持原顺序提交"
            ))

            var nextToCommit = 0
            var pending: [Int: FaithfulImageAuditOutcome] = [:]
            for wave in auditWaves {
                try checkCancellation()
                try await withThrowingTaskGroup(of: FaithfulImageAuditOutcome.self) { group in
                    for position in wave {
                    let item = qualityItems[position]
                    group.addTask(priority: .utility) {
                        do {
                            try Task.checkCancellation()
                            let metrics = try ImageQualityAuditor.audit(
                                input: item.preparedInput,
                                output: item.stagedOutput,
                                profile: .faithful
                            )
                            try Task.checkCancellation()
                            return FaithfulImageAuditOutcome(
                                position: position,
                                metrics: metrics,
                                failure: nil
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return FaithfulImageAuditOutcome(
                                position: position,
                                metrics: nil,
                                failure: error.localizedDescription
                            )
                        }
                    }
                    }

                    while let outcome = try await group.next() {
                        try checkCancellation()
                        pending[outcome.position] = outcome

                        while let ready = pending.removeValue(forKey: nextToCommit) {
                            try checkCancellation()
                            let item = qualityItems[nextToCommit]
                            let base = 0.92 + 0.08 * Double(nextToCommit) / Double(qualityItems.count)
                            let end = 0.92 + 0.08 * Double(nextToCommit + 1) / Double(qualityItems.count)

                            if let quality = ready.metrics {
                                do {
                                    progress(ProgressUpdate(
                                        fraction: max(base, end - 0.005),
                                        stage: "结构质量闸门 · \(nextToCommit + 1)/\(qualityItems.count)",
                                        detail: quality.summary,
                                        kind: .log,
                                        input: item.input
                                    ))
                                    let output = try commitValidatedOutput(
                                        stagedOutput: item.stagedOutput,
                                        preferredDestination: item.preferredOutput,
                                        input: item.input,
                                        recoveryCheckpointHandler: recoveryCheckpointHandler
                                    )
                                    outputsByIndex[item.index] = output
                                    progress(ProgressUpdate(
                                        fraction: end,
                                        stage: "已完成",
                                        detail: output.path,
                                        kind: .completedFile,
                                        input: item.input
                                    ))
                                } catch {
                                    try rethrowIfCancelled(error)
                                    try rethrowIfRecoveryCheckpointFailed(error)
                                    failuresByIndex[item.index] = error.localizedDescription
                                    progress(ProgressUpdate(
                                        fraction: end,
                                        stage: "文件处理失败",
                                        detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                                        kind: .failedFile,
                                        input: item.input
                                    ))
                                }
                            } else {
                                let message = ready.failure ?? "图片质量审计失败"
                                failuresByIndex[item.index] = message
                                progress(ProgressUpdate(
                                    fraction: end,
                                    stage: "文件处理失败",
                                    detail: "\(item.input.lastPathComponent)：\(message)",
                                    kind: .failedFile,
                                    input: item.input
                                ))
                            }
                            nextToCommit += 1
                        }
                    }
                }
            }
        }

        let outputs = outputsByIndex.compactMap { $0 }
        let failures = inputs.enumerated().compactMap { index, input -> BatchProcessingFailure? in
            failuresByIndex[index].map { BatchProcessingFailure(input: input, message: $0) }
        }
        return BatchProcessingReport(outputs: outputs, failures: failures)
    }

    private func validatedTools(for mode: TaskMode, options: ProcessingOptions) throws -> ToolchainStatus {
        if let issue = options.validationIssue(for: mode) {
            throw ProcessorError.invalidOptions(issue)
        }
        let tools = ToolLocator.discover()
        guard tools.isReady(for: mode, options: options) else {
            throw ProcessorError.missingTools(tools.missingSummary(for: mode, options: options))
        }
        if mode.performsUpscale,
           !options.usesGenerativeImageEngine(for: mode),
           let modelDirectory = tools.realESRGANModels,
           !options.model.isAvailable(in: modelDirectory) {
            throw ProcessorError.missingTools("缺少超分模型：\(options.model.title)")
        }
        return tools
    }

    private func mappedProgressHandler(
        index: Int,
        count: Int,
        input: URL,
        progress: @escaping ProgressHandler
    ) -> ProgressHandler {
        let base = Double(index) / Double(count)
        let span = 1.0 / Double(count)
        return { update in
            progress(ProgressUpdate(
                fraction: base + update.fraction * span,
                stage: update.stage,
                detail: update.detail,
                kind: update.kind,
                input: update.input ?? input,
                aiCostSample: update.aiCostSample
            ))
        }
    }

    private func processSingle(
        _ input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderSelections: EncoderSelectionCache,
        encoderFallbackHandler: EncoderFallbackHandler?,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard SupportedMedia.accepts(input, for: mode) else {
            throw ProcessorError.unsupportedInput(input)
        }
        if mode == .imageUpscale {
            if options.usesGenerativeImageEngine(for: mode) {
                return try await processGenerativeImage(
                    input,
                    options: options,
                    tools: tools,
                    recoveryCheckpointHandler: recoveryCheckpointHandler,
                    progress: progress
                )
            }
            return try await processImage(
                input,
                options: options,
                tools: tools,
                recoveryCheckpointHandler: recoveryCheckpointHandler,
                progress: progress
            )
        }
        return try await processVideo(
            input,
            mode: mode,
            options: options,
            tools: tools,
            encoderSelections: encoderSelections,
            encoderFallbackHandler: encoderFallbackHandler,
            recoveryCheckpointHandler: recoveryCheckpointHandler,
            progress: progress
        )
    }

    private func processGenerativeImage(
        _ input: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let modelDirectory = tools.generativeModels else {
            throw ProcessorError.missingTools("缺少 VOSR 生成式模型包")
        }
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory)
        let output = uniqueOutputURL(
            directory: outputDirectory,
            baseName: "\(input.deletingPathExtension().lastPathComponent)-GenAI-4x",
            extension: "png"
        )
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: input,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        let stagedOutput = workRoot.appendingPathComponent("generated.png")
        do {
            try await generativeProcessor.process(
                input: input,
                output: stagedOutput,
                modelDirectory: modelDirectory,
                seed: options.generativeSeed,
                colorAlignment: options.generativeColorAlignment,
                progress: progress,
                checkCancellation: { [weak self] in
                    guard let self else { throw ProcessorError.cancelled }
                    try self.checkCancellation()
                }
            )
            try checkCancellation()
            progress(ProgressUpdate(
                fraction: 0.995,
                stage: "质量闸门",
                detail: "检查空白、透明、结构失配与重复拼块"
            ))
            let quality = try await Task.detached(priority: .utility) {
                try ImageQualityAuditor.audit(input: input, output: stagedOutput, profile: .generative)
            }.value
            progress(ProgressUpdate(
                fraction: 0.995,
                stage: "质量闸门",
                detail: quality.summary,
                kind: .log
            ))
        } catch {
            throw error
        }
        let committedOutput = try commitValidatedOutput(
            stagedOutput: stagedOutput,
            preferredDestination: output,
            input: input,
            recoveryCheckpointHandler: recoveryCheckpointHandler
        )
        progress(ProgressUpdate(
            fraction: 1,
            stage: "已完成",
            detail: committedOutput.path,
            kind: .completedFile,
            input: input
        ))
        return committedOutput
    }

    public func probe(_ input: URL) async throws -> MediaProbe {
        let tools = ToolLocator.discover()
        guard let ffprobe = tools.ffprobe else { throw ProcessorError.missingTools("缺少 FFprobe") }
        return try await probe(input, ffprobe: ffprobe)
    }

    /// Audits an already-produced video without modifying it. Used by the CLI,
    /// regression fixtures, and support workflows to reproduce output validation.
    public func auditVideoOutput(
        input: URL,
        output: URL,
        expectedScale: Int,
        expectedFPS: Double,
        expectedFrameCount: Int? = nil
    ) async throws {
        let tools = ToolLocator.discover()
        guard let ffmpeg = tools.ffmpeg, let ffprobe = tools.ffprobe else {
            throw ProcessorError.missingTools("缺少 FFmpeg/FFprobe")
        }
        let inputProbe = try await probe(input, ffprobe: ffprobe)
        let expectedFrames = expectedFrameCount ?? max(1, Int((inputProbe.duration * expectedFPS).rounded()))
        try await validateVideoOutput(
            output,
            input: input,
            inputProbe: inputProbe,
            expectedScale: expectedScale,
            expectedFPS: expectedFPS,
            expectedFrameCount: expectedFrames,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe
        )
    }

    private func processImage(
        _ input: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let realESRGAN = tools.realESRGAN,
              let realESRGANModels = tools.realESRGANModels,
              let ffmpeg = tools.ffmpeg else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory)
        let output = uniqueOutputURL(
            directory: outputDirectory,
            baseName: "\(input.deletingPathExtension().lastPathComponent)-\(options.requiresPhotoFidelityProcessing(for: input) ? "Natural" : "AI")-\(options.scale)x",
            extension: "png"
        )
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: input,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        let stagedOutput = workRoot.appendingPathComponent("output.png")

        let sourceInput = try frozenFidelitySource(input, in: workRoot, options: options)
        if options.requiresPhotoFidelityProcessing(for: input) {
            let sourceSize = try ImageQualityAuditor.orientedPixelSize(at: sourceInput)
            try PhotoFidelityProcessor.validateScaledSize(width: sourceSize.width, height: sourceSize.height, scale: options.scale)
        }
        let preparedInput: URL
        let orientation = ImageQualityAuditor.orientation(at: sourceInput)
        if Self.requiresNormalizedImageInput(input, orientation: orientation) {
            progress(orientation != 1
                ? ProgressUpdate(fraction: 0.04, stage: "规范图片方向", detail: "应用 EXIF 方向 \(orientation)，避免竖拍图片旋转")
                : ProgressUpdate(fraction: 0.05, stage: "转换图片格式", detail: input.lastPathComponent))
            preparedInput = workRoot.appendingPathComponent("oriented-input.png")
            try await Task.detached(priority: .userInitiated) {
                try ImageQualityAuditor.writeOrientationNormalizedPNG(from: sourceInput, to: preparedInput)
            }.value
        } else if options.requiresPhotoFidelityProcessing(for: input) {
            preparedInput = workRoot.appendingPathComponent("frozen-input").appendingPathExtension(input.pathExtension)
            try FileManager.default.copyItem(at: sourceInput, to: preparedInput)
        } else {
            preparedInput = input
        }
        let inputSize = try ImageQualityAuditor.orientedPixelSize(at: preparedInput)
        guard inputSize.width > 0, inputSize.height > 0 else {
            throw ProcessorError.invalidMedia("无法读取图片尺寸：\(input.lastPathComponent)")
        }

        progress(ProgressUpdate(fraction: 0.1, stage: options.imageAIStrength == 0 ? "原图插值" : "AI 图片超分", detail: "\(options.model.title) · \(options.scale)x"))
        let inferenceScale = options.model.inferenceScale(for: options.scale)
        let inferenceOutput = inferenceScale == options.scale
            ? stagedOutput
            : workRoot.appendingPathComponent("native-\(inferenceScale)x.png")
        if options.imageAIStrength == 0 {
            try await Task.detached(priority: .userInitiated) {
                try PhotoFidelityProcessor.writeInterpolatedPNG(from: preparedInput, to: stagedOutput, scale: options.scale,
                    checkCancellation: { try self.checkCancellation() })
            }.value
        } else {
          do {
            let engineOutput = try await runner.run(
                executable: realESRGAN,
                arguments: realESRGANArguments(
                    input: preparedInput,
                    output: inferenceOutput,
                    models: realESRGANModels,
                    options: options,
                    inferenceScale: inferenceScale
                ),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: realESRGANProgressForwarder(
                    start: 0.1,
                    end: inferenceScale == options.scale ? (options.requiresPhotoFidelityProcessing(for: input) ? 0.93 : 0.96) : 0.9,
                    stage: "AI 图片超分",
                    progress: progress
                )
            )
            if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                throw ProcessorError.missingTools(issue)
            }

            if inferenceScale != options.scale {
                try checkCancellation()
                progress(ProgressUpdate(
                    fraction: 0.91,
                    stage: "生成目标倍率",
                    detail: "原生 \(inferenceScale)x 推理 → 高质量 \(options.scale)x"
                ))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: [
                        "-hide_banner", "-loglevel", "warning", "-y",
                        "-i", inferenceOutput.path,
                        "-frames:v", "1",
                        "-update", "1",
                        "-vf", resizeFilter(from: inferenceScale, to: options.scale),
                        stagedOutput.path,
                    ],
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: logForwarder(stage: "生成目标倍率", progress: progress)
                )
            }
          } catch {
            throw error
          }
        }
        try checkCancellation()
        guard FileManager.default.fileExists(atPath: stagedOutput.path) else {
            throw ProcessorError.invalidMedia("超分工具没有生成输出文件")
        }
        try await applyPhotoFidelity(input: preparedInput, selectionInput: input,
                                     stagedOutput: stagedOutput, options: options, progress: progress)
        progress(ProgressUpdate(
            fraction: 0.97,
            stage: "质量闸门",
            detail: "检查尺寸、解码、空白、透明、结构失配与重复拼块"
        ))
        do {
            let quality = try await validateImageOutput(
                stagedOutput,
                input: preparedInput,
                expectedWidth: inputSize.width * options.scale,
                expectedHeight: inputSize.height * options.scale,
                profile: .faithful,
                ffmpeg: ffmpeg
            )
            progress(ProgressUpdate(
                fraction: 0.99,
                stage: "质量闸门",
                detail: quality.summary,
                kind: .log
            ))
        } catch {
            throw error
        }
        let committedOutput = try commitValidatedOutput(
            stagedOutput: stagedOutput,
            preferredDestination: output,
            input: input,
            recoveryCheckpointHandler: recoveryCheckpointHandler
        )
        progress(ProgressUpdate(
            fraction: 1,
            stage: "已完成",
            detail: committedOutput.path,
            kind: .completedFile,
            input: input
        ))
        return committedOutput
    }

    private func processVideo(
        _ input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderSelections: EncoderSelectionCache,
        encoderFallbackHandler: EncoderFallbackHandler?,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let ffmpeg = tools.ffmpeg, let ffprobe = tools.ffprobe else {
            throw ProcessorError.missingTools(tools.missingSummary)
        }
        let probe = try await probe(input, ffprobe: ffprobe)
        guard probe.width > 0, probe.height > 0, probe.fps > 0, probe.duration > 0 else {
            throw ProcessorError.invalidMedia("分辨率、帧率或时长无效")
        }

        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory)
        let suffix: String
        switch mode {
        case .videoUpscale: suffix = "AI-\(options.scale)x"
        case .videoInterpolate: suffix = "RIFE-\(options.interpolationFactor)xFPS"
        case .videoEnhance: suffix = "AI-\(options.scale)x-RIFE-\(options.interpolationFactor)xFPS"
        case .imageUpscale: suffix = "AI"
        }
        let output = uniqueOutputURL(
            directory: outputDirectory,
            baseName: "\(input.deletingPathExtension().lastPathComponent)-\(suffix)",
            extension: "mp4"
        )
        let workRoot = outputDirectory.appendingPathComponent(".jgv-video-\(UUID().uuidString)", isDirectory: true)
        let segmentsDirectory = workRoot.appendingPathComponent("segments", isDirectory: true)
        let chunkDirectory = workRoot.appendingPathComponent("chunk", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: input,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        let plan = try makeChunkPlan(probe: probe, mode: mode, options: options, outputDirectory: outputDirectory)
        progress(ProgressUpdate(
            fraction: 0.01,
            stage: "分析视频",
            detail: String(format: "%dx%d · %.3f FPS · %.1f 秒 · %d 个分段", probe.width, probe.height, probe.fps, probe.duration, plan.chunkCount)
        ))
        progress(ProgressUpdate(
            fraction: 0.015,
            stage: "临时空间保护",
            detail: String(format: "每段最多约 %.1f GB，完成一段即清理临时图片", plan.estimatedChunkGB),
            kind: .log
        ))

        let outputScale = mode.performsUpscale ? options.scale : 1
        let encoder = try await selectEncoder(
            ffmpeg: ffmpeg,
            width: probe.width * outputScale,
            height: probe.height * outputScale,
            workRoot: workRoot,
            requestedCodec: options.videoCodec,
            quality: options.videoQuality,
            selections: encoderSelections,
            fallbackHandler: encoderFallbackHandler,
            progress: progress
        )
        let targetFPS = probe.fps * (mode.performsInterpolation ? Double(options.interpolationFactor) : 1)
        var segmentURLs: [URL] = []
        var totalOutputFrames = 0
        var extractedSourceFrames = 0
        let interpolationContext = workRoot.appendingPathComponent("rife-leading-context.png")
        var precedingInterpolationSceneSignature: InterpolationSceneSignature?

        for chunkIndex in 0..<plan.chunkCount {
            try checkCancellation()
            if FileManager.default.fileExists(atPath: chunkDirectory.path) {
                try FileManager.default.removeItem(at: chunkDirectory)
            }
            let sourceFrames = chunkDirectory.appendingPathComponent("source", isDirectory: true)
            let upscaledFrames = chunkDirectory.appendingPathComponent("upscaled", isDirectory: true)
            let resizedFrames = chunkDirectory.appendingPathComponent("resized", isDirectory: true)
            let interpolatedFrames = chunkDirectory.appendingPathComponent("interpolated", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceFrames, withIntermediateDirectories: true)

            guard let chunk = Self.videoChunkFrameRange(
                index: chunkIndex,
                chunkCount: plan.chunkCount,
                framesPerChunk: plan.framesPerChunk
            ) else {
                throw ProcessorError.outputValidationFailed("无法建立视频分段计划")
            }
            let startTime = Double(chunk.firstFrame) / probe.fps
            let endTime = chunk.frameCount.map { Double(chunk.firstFrame + $0) / probe.fps }
                ?? max(startTime, probe.duration)
            let expectedSourceCount = chunk.frameCount
                ?? max(1, Int((plan.sourceFrameEstimate - Double(chunk.firstFrame)).rounded()))
            let chunkBase = 0.02 + Double(chunkIndex) / Double(plan.chunkCount) * 0.9
            let chunkSpan = 0.9 / Double(plan.chunkCount)
            progress(ProgressUpdate(
                fraction: chunkBase,
                stage: "提取画面 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                detail: String(format: "%.1f–%.1f 秒", startTime, endTime)
            ))

            _ = try await runner.run(
                executable: ffmpeg,
                arguments: Self.videoChunkExtractionArguments(
                    input: input,
                    chunk: chunk,
                    probe: probe,
                    outputDirectory: sourceFrames
                ),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: ffmpegProgressForwarder(
                    start: chunkBase,
                    end: chunkBase + chunkSpan * 0.15,
                    stage: "提取画面 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    expectedFrameCount: expectedSourceCount,
                    progress: progress
                )
            )
            let sourceCount = countFrames(in: sourceFrames)
            guard sourceCount > 0 else { throw ProcessorError.noFrames }
            if let issue = Self.videoChunkExtractionIssue(
                chunk: chunk,
                extractedFrameCount: sourceCount,
                previouslyExtractedFrameCount: extractedSourceFrames,
                reportedSourceFrameCount: probe.frameCountIsReported ? probe.frameCount : nil
            ) {
                throw ProcessorError.outputValidationFailed(issue)
            }
            extractedSourceFrames += sourceCount

            var sceneCutPairPositions: [Int] = []
            let sceneAnalysisHadLeadingContext = precedingInterpolationSceneSignature != nil
            if mode.performsInterpolation {
                let analysis = try interpolationSceneCutPairPositions(
                    in: sourceFrames,
                    frameCount: sourceCount,
                    leadingSignature: precedingInterpolationSceneSignature
                )
                sceneCutPairPositions = analysis.pairStartPositions
                precedingInterpolationSceneSignature = analysis.trailingSignature
            }

            var processedFrames = sourceFrames
            var processedFrameCount = sourceCount
            var encodeResizeFilter: String?
            if mode.performsUpscale {
                guard let realESRGAN = tools.realESRGAN, let realESRGANModels = tools.realESRGANModels else { throw ProcessorError.missingTools("缺少 Real-ESRGAN") }
                let inferenceScale = options.model.inferenceScale(for: options.scale)
                // RIFE needs frames at the target size; otherwise the encoder
                // resizes while reading, without another set of PNG frames.
                let requiresResize = Self.resizesVideoFramesBeforeEncoding(
                    mode: mode, inferenceScale: inferenceScale, requestedScale: options.scale
                )
                if inferenceScale != options.scale && !requiresResize {
                    encodeResizeFilter = resizeFilter(from: inferenceScale, to: options.scale)
                }
                try FileManager.default.createDirectory(at: upscaledFrames, withIntermediateDirectories: true)
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * 0.16,
                    stage: "AI 超分 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    detail: "\(options.model.title) · \(options.scale)x"
                ))
                let engineOutput = try await runner.run(
                    executable: realESRGAN,
                    arguments: realESRGANArguments(
                        input: sourceFrames,
                        output: upscaledFrames,
                        models: realESRGANModels,
                        options: options,
                        inferenceScale: inferenceScale
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: realESRGANProgressForwarder(
                        start: chunkBase + chunkSpan * 0.16,
                        end: chunkBase + chunkSpan * (requiresResize ? 0.52 : (mode.performsInterpolation ? 0.58 : 0.78)),
                        stage: "AI 超分 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        expectedItemCount: sourceCount,
                        costKey: AIUpscaleCostKey(model: options.model, requestedScale: options.scale, usesTTA: options.useTTA),
                        inputMegapixels: Double(probe.width) * Double(probe.height) / 1_000_000,
                        progress: progress
                    )
                )
                if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                    throw ProcessorError.missingTools(issue)
                }
                let upscaledCount = countFrames(in: upscaledFrames)
                guard upscaledCount == sourceCount else {
                    throw ProcessorError.outputValidationFailed(
                        "AI 超分帧数不完整：应为 \(sourceCount)，实际为 \(upscaledCount)"
                    )
                }
                processedFrames = upscaledFrames
                processedFrameCount = upscaledCount
                try? FileManager.default.removeItem(at: sourceFrames)

                if requiresResize {
                    try checkCancellation()
                    try FileManager.default.createDirectory(at: resizedFrames, withIntermediateDirectories: true)
                    progress(ProgressUpdate(
                        fraction: chunkBase + chunkSpan * 0.53,
                        stage: "生成目标倍率 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        detail: "原生 \(inferenceScale)x 推理 → 高质量 \(options.scale)x"
                    ))
                    _ = try await runner.run(
                        executable: ffmpeg,
                        arguments: [
                            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
                            "-i", Self.frameSequencePattern(in: upscaledFrames),
                            "-vf", resizeFilter(from: inferenceScale, to: options.scale),
                            "-compression_level", String(Self.intermediatePNGCompressionLevel),
                            Self.frameSequencePattern(in: resizedFrames),
                        ],
                        maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                        onOutput: ffmpegProgressForwarder(
                            start: chunkBase + chunkSpan * 0.53,
                            end: chunkBase + chunkSpan * 0.59,
                            stage: "生成目标倍率 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                            expectedFrameCount: sourceCount,
                            progress: progress
                        )
                    )
                    let resizedCount = countFrames(in: resizedFrames)
                    guard resizedCount == sourceCount else {
                        throw ProcessorError.outputValidationFailed(
                            "目标倍率帧数不完整：应为 \(sourceCount)，实际为 \(resizedCount)"
                        )
                    }
                    try? FileManager.default.removeItem(at: upscaledFrames)
                    processedFrames = resizedFrames
                    processedFrameCount = resizedCount
                }
            }

            if mode.performsInterpolation {
                guard let rife = tools.rife, let rifeModel = tools.rifeModel else { throw ProcessorError.missingTools("缺少 RIFE") }
                let sourceFrameCount = processedFrameCount
                let hasFollowingChunk = chunkIndex + 1 < plan.chunkCount
                let trailingSourceFrame = hasFollowingChunk
                    ? try frame(numbered: sourceFrameCount, in: processedFrames)
                    : nil
                let hasLeadingContext = FileManager.default.fileExists(atPath: interpolationContext.path)
                if hasLeadingContext {
                    let leadingFrame = processedFrames.appendingPathComponent("00000000.png")
                    guard !FileManager.default.fileExists(atPath: leadingFrame.path) else {
                        throw ProcessorError.outputValidationFailed(
                            "RIFE 分段上下文与现有帧编号冲突：\(leadingFrame.lastPathComponent)"
                        )
                    }
                    try stageBatchInput(from: interpolationContext, to: leadingFrame)
                    try FileManager.default.removeItem(at: interpolationContext)
                }
                if let trailingSourceFrame {
                    try stageBatchInput(from: trailingSourceFrame, to: interpolationContext)
                }
                guard sceneAnalysisHadLeadingContext == hasLeadingContext else {
                    throw ProcessorError.outputValidationFailed("切镜分析与 RIFE 分段上下文不一致")
                }
                guard let framePlan = Self.interpolationChunkFramePlan(
                    sourceFrameCount: sourceFrameCount,
                    interpolationFactor: options.interpolationFactor,
                    hasLeadingContext: hasLeadingContext,
                    hasFollowingChunk: hasFollowingChunk
                ) else {
                    throw ProcessorError.outputValidationFailed("无法建立 RIFE 分段连续性计划")
                }
                try FileManager.default.createDirectory(at: interpolatedFrames, withIntermediateDirectories: true)
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                    stage: "RIFE 补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    detail: "\(options.interpolationFactor)x 帧率"
                ))
                if hasLeadingContext || hasFollowingChunk {
                    progress(ProgressUpdate(
                        fraction: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                        stage: "RIFE 分段连续性",
                        detail: "保留相邻帧上下文，避免边界停顿或跳帧",
                        kind: .log
                    ))
                }
                _ = try await runner.run(
                    executable: rife,
                    arguments: [
                        "-i", processedFrames.path,
                        "-o", interpolatedFrames.path,
                        "-n", String(framePlan.generatedFrameCount),
                        "-m", rifeModel.path,
                        "-g", "0",
                        "-f", "%08d.png",
                    ],
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: percentForwarder(
                        start: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                        end: chunkBase + chunkSpan * 0.8,
                        stage: "RIFE 补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        progress: progress
                    )
                )
                let interpolatedCount = countFrames(in: interpolatedFrames)
                guard interpolatedCount == framePlan.generatedFrameCount else {
                    throw ProcessorError.outputValidationFailed(
                        "RIFE 补帧数量不完整：应为 \(framePlan.generatedFrameCount)，实际为 \(interpolatedCount)"
                    )
                }
                if !sceneCutPairPositions.isEmpty {
                    let protectedFrameCount = try replaceInterpolationFramesAtSceneCuts(
                        pairStartPositions: sceneCutPairPositions,
                        sourceFrames: processedFrames,
                        outputFrames: interpolatedFrames,
                        hasLeadingContext: hasLeadingContext,
                        framePlan: framePlan,
                        interpolationFactor: options.interpolationFactor
                    )
                    progress(ProgressUpdate(
                        fraction: chunkBase + chunkSpan * 0.8,
                        stage: "RIFE 切镜保护",
                        detail: "识别 \(sceneCutPairPositions.count) 处硬切，已替换 \(protectedFrameCount) 张跨镜中间帧",
                        kind: .log
                    ))
                }
                if framePlan.discardedTrailingFrameCount > 0 {
                    try removeTrailingFrames(
                        in: interpolatedFrames,
                        generatedFrameCount: framePlan.generatedFrameCount,
                        count: framePlan.discardedTrailingFrameCount
                    )
                }
                let retainedFrameCount = countFrames(in: interpolatedFrames)
                guard retainedFrameCount == framePlan.retainedFrameCount else {
                    throw ProcessorError.outputValidationFailed(
                        "RIFE 分段边界裁剪异常：应保留 \(framePlan.retainedFrameCount)，实际为 \(retainedFrameCount)"
                    )
                }
                if processedFrames != sourceFrames { try? FileManager.default.removeItem(at: processedFrames) }
                processedFrames = interpolatedFrames
                processedFrameCount = retainedFrameCount
            }

            let outputFrameCount = processedFrameCount
            guard outputFrameCount > 0 else { throw ProcessorError.noFrames }
            totalOutputFrames += outputFrameCount
            let segmentURL = segmentsDirectory.appendingPathComponent(String(format: "segment_%05d.mp4", chunkIndex))
            progress(ProgressUpdate(
                fraction: chunkBase + chunkSpan * 0.82,
                stage: "编码视频 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                detail: encoder.title
            ))
            _ = try await runner.run(
                executable: ffmpeg,
                arguments: encodeArguments(
                    frames: processedFrames, fps: targetFPS, encoder: encoder, resizeFilter: encodeResizeFilter, output: segmentURL
                ),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: ffmpegProgressForwarder(
                    start: chunkBase + chunkSpan * 0.82,
                    end: chunkBase + chunkSpan * 0.89,
                    stage: "编码视频 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    expectedFrameCount: outputFrameCount,
                    progress: progress
                )
            )
            segmentURLs.append(segmentURL)
            do {
                try FileManager.default.removeItem(at: chunkDirectory)
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * 0.9,
                    stage: "临时空间保护",
                    detail: "分段 \(chunkIndex + 1)/\(plan.chunkCount) 临时帧已释放",
                    kind: .log
                ))
            } catch {
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * 0.9,
                    stage: "临时空间保护",
                    detail: "分段 \(chunkIndex + 1)/\(plan.chunkCount) 无法立即清理，将在任务结束时重试：\(error.localizedDescription)",
                    kind: .log
                ))
            }
        }

        try checkCancellation()
        let outputDuration = Double(totalOutputFrames) / targetFPS
        let needsMux = probe.hasAudio || options.preserveMetadata
        let finalTemporary = workRoot.appendingPathComponent("final.mp4")
        let audioPlan = Self.audioMuxPlan(for: probe, bitrate: options.videoQuality.audioBitrate)
        let muxStage = probe.hasAudio ? "合并原始音轨" : "保留媒体信息"
        let muxDetail: String
        if probe.hasAudio {
            let copied = audioPlan.filter(\.copiesSource).count
            let converted = audioPlan.count - copied
            switch (copied, converted) {
            case (_, 0): muxDetail = "原样保留全部 \(copied) 条兼容音轨"
            case (0, _): muxDetail = "\(converted) 条音轨按需转换为 AAC"
            default: muxDetail = "\(copied) 条兼容音轨原样保留，\(converted) 条转换为 AAC"
            }
        } else {
            muxDetail = "复制来源元数据与章节"
        }

        if segmentURLs.count == 1, let onlySegment = segmentURLs.first {
            progress(ProgressUpdate(
                fraction: needsMux ? 0.96 : 0.98,
                stage: "准备视频成品",
                detail: "单分段直接复用，跳过无损合并",
                kind: .log
            ))
            if needsMux {
                progress(ProgressUpdate(fraction: 0.965, stage: muxStage, detail: muxDetail))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: videoMuxArguments(
                        videoInputArguments: ["-i", onlySegment.path],
                        originalInput: input,
                        outputDuration: outputDuration,
                        audioPlan: audioPlan,
                        preserveMetadata: options.preserveMetadata,
                        output: finalTemporary
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: ffmpegProgressForwarder(
                        start: 0.965,
                        end: 0.98,
                        stage: muxStage,
                        expectedDuration: outputDuration,
                        progress: progress
                    )
                )
            } else {
                try FileManager.default.moveItem(at: onlySegment, to: finalTemporary)
            }
        } else {
            let manifest = segmentsDirectory.appendingPathComponent("segments.txt")
            let manifestText = segmentURLs.map { "file '\($0.lastPathComponent)'" }.joined(separator: "\n") + "\n"
            try manifestText.write(to: manifest, atomically: true, encoding: .utf8)
            if needsMux {
                let combinedStage = probe.hasAudio ? "合并分段与原始音轨" : "合并分段并保留媒体信息"
                progress(ProgressUpdate(
                    fraction: 0.93,
                    stage: combinedStage,
                    detail: "共 \(segmentURLs.count) 段 · \(muxDetail)"
                ))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: videoMuxArguments(
                        videoInputArguments: ["-f", "concat", "-safe", "0", "-i", manifest.path],
                        originalInput: input,
                        outputDuration: outputDuration,
                        audioPlan: audioPlan,
                        preserveMetadata: options.preserveMetadata,
                        output: finalTemporary
                    ),
                    currentDirectory: segmentsDirectory,
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: ffmpegProgressForwarder(
                        start: 0.93,
                        end: 0.98,
                        stage: combinedStage,
                        expectedDuration: outputDuration,
                        progress: progress
                    )
                )
            } else {
                progress(ProgressUpdate(fraction: 0.93, stage: "合并视频分段", detail: "共 \(segmentURLs.count) 段"))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: [
                        "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
                        "-f", "concat", "-safe", "0", "-i", manifest.path,
                        "-c", "copy", finalTemporary.path,
                    ],
                    currentDirectory: segmentsDirectory,
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: ffmpegProgressForwarder(
                        start: 0.93,
                        end: 0.98,
                        stage: "合并视频分段",
                        expectedDuration: outputDuration,
                        progress: progress
                    )
                )
            }
        }
        progress(ProgressUpdate(fraction: 0.985, stage: "校验输出", detail: "检查分辨率、帧数、音画时序、黑帧和冻结"))
        try await validateVideoOutput(
            finalTemporary,
            input: input,
            inputProbe: probe,
            expectedScale: outputScale,
            expectedFPS: targetFPS,
            expectedFrameCount: totalOutputFrames,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe
        )
        let committedOutput = try commitValidatedOutput(
            stagedOutput: finalTemporary,
            preferredDestination: output,
            input: input,
            recoveryCheckpointHandler: recoveryCheckpointHandler
        )
        progress(ProgressUpdate(
            fraction: 1,
            stage: "已完成",
            detail: committedOutput.path,
            kind: .completedFile,
            input: input
        ))
        return committedOutput
    }

    private func videoMuxArguments(
        videoInputArguments: [String],
        originalInput: URL,
        outputDuration: Double,
        audioPlan: [AudioMuxItem],
        preserveMetadata: Bool,
        output: URL
    ) -> [String] {
        var arguments = [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
        ] + videoInputArguments + [
            "-i", originalInput.path,
            "-map", "0:v:0", "-map", "1:a?",
            "-c:v", "copy",
            "-t", formatDecimal(outputDuration), "-movflags", "+faststart",
        ]
        for (index, item) in audioPlan.enumerated() {
            arguments += ["-c:a:\(index)", item.copiesSource ? "copy" : item.outputCodec]
            if !item.copiesSource {
                arguments += ["-b:a:\(index)", item.bitrate]
            }
        }
        if preserveMetadata {
            arguments += ["-map_metadata", "1", "-map_chapters", "1"]
        }
        arguments.append(output.path)
        return arguments
    }

    private struct ChunkPlan {
        let framesPerChunk: Int
        let chunkCount: Int
        let sourceFrameEstimate: Double
        let estimatedChunkGB: Double
    }

    private func makeChunkPlan(
        probe: MediaProbe,
        mode: TaskMode,
        options: ProcessingOptions,
        outputDirectory: URL
    ) throws -> ChunkPlan {
        let basePixels = Double(probe.width) * Double(probe.height)
        let inferenceScale = options.model.inferenceScale(for: options.scale)
        let upscaleMultiplier = mode.performsUpscale ? Double(options.scale * options.scale) : 1
        let inferenceMultiplier = mode.performsUpscale ? Double(inferenceScale * inferenceScale) : 1
        let interpolationMultiplier = mode.performsInterpolation ? Double(options.interpolationFactor) : 1
        let sourceBytes = basePixels * 3 * 0.72
        let enhancedBytes = basePixels * upscaleMultiplier * 3 * 0.72
        let inferenceBytes = basePixels * inferenceMultiplier * 3 * 0.72
        var bytesPerSourceFrame = sourceBytes
        if mode.performsUpscale {
            bytesPerSourceFrame += inferenceBytes
            if Self.resizesVideoFramesBeforeEncoding(mode: mode, inferenceScale: inferenceScale, requestedScale: options.scale) {
                bytesPerSourceFrame += enhancedBytes
            }
        }
        if mode.performsInterpolation { bytesPerSourceFrame += enhancedBytes * interpolationMultiplier }

        let requestedBudget = max(1, options.chunkStorageLimitGB) * 1_000_000_000
        let availableBytes = availableSpace(at: outputDirectory)
        let safeBudget = min(requestedBudget, Double(availableBytes) * 0.65)
        let minimumFrames = 8
        let minimumRequired = bytesPerSourceFrame * Double(minimumFrames)
        if minimumRequired > Double(availableBytes) * 0.8 {
            throw ProcessorError.insufficientSpace(
                requiredGB: minimumRequired / 1_000_000_000,
                availableGB: Double(availableBytes) / 1_000_000_000
            )
        }
        let framesPerChunk = Self.videoChunkFrameCount(
            storageBudgetBytes: safeBudget,
            estimatedBytesPerSourceFrame: bytesPerSourceFrame,
            minimumFrames: minimumFrames
        )
        // High frame rates keep chunks at least a quarter second long.
        let chunkFrames = max(framesPerChunk, Int((0.25 * probe.fps).rounded()))
        let sourceFrameEstimate = Self.videoSourceFrameEstimate(for: probe)
        let chunkCount = Self.videoChunkCount(
            sourceFrameEstimate: sourceFrameEstimate,
            framesPerChunk: chunkFrames
        )
        let estimateGB = bytesPerSourceFrame * Double(framesPerChunk) / 1_000_000_000
        return ChunkPlan(
            framesPerChunk: chunkFrames,
            chunkCount: chunkCount,
            sourceFrameEstimate: sourceFrameEstimate,
            estimatedChunkGB: estimateGB
        )
    }

    private struct VideoEncoder {
        enum Backend {
            case hevcVideoToolbox
            case h264VideoToolbox
            case hevcSoftware
            case h264Software
        }

        let backend: Backend
        let quality: VideoQuality
        /// FFmpeg 8 added VideoToolbox's `spatial_aq`; earlier builds reject
        /// the whole command, so it is passed only when the encoder lists it.
        var usesSpatialAQ = false

        var usesHardware: Bool {
            switch backend {
            case .hevcVideoToolbox, .h264VideoToolbox: return true
            case .hevcSoftware, .h264Software: return false
            }
        }

        var title: String {
            switch backend {
            case .hevcVideoToolbox: return "Apple VideoToolbox · HEVC · \(quality.title)"
            case .h264VideoToolbox: return "Apple VideoToolbox · H.264 · \(quality.title)"
            case .hevcSoftware: return "CPU · HEVC · \(quality.title)"
            case .h264Software: return "CPU · H.264 · \(quality.title)"
            }
        }

        var arguments: [String] {
            let hardwareQuality: String
            let h264CRF: String
            let hevcCRF: String
            switch quality {
            case .compact:
                hardwareQuality = "55"
                h264CRF = "23"
                hevcCRF = "28"
            case .balanced:
                hardwareQuality = "65"
                h264CRF = "18"
                hevcCRF = "22"
            case .high:
                hardwareQuality = "80"
                h264CRF = "14"
                hevcCRF = "17"
            }

            switch backend {
            case .hevcVideoToolbox:
                return [
                    "-c:v", "hevc_videotoolbox", "-q:v", hardwareQuality,
                    "-tag:v", "hvc1", "-allow_sw", "0",
                ] + (usesSpatialAQ ? ["-spatial_aq", "1"] : [])
            case .h264VideoToolbox:
                return [
                    "-c:v", "h264_videotoolbox", "-q:v", hardwareQuality,
                    "-profile:v", "high", "-allow_sw", "0",
                ] + (usesSpatialAQ ? ["-spatial_aq", "1"] : [])
            case .hevcSoftware:
                return ["-c:v", "libx265", "-preset", "medium", "-crf", hevcCRF, "-tag:v", "hvc1"]
            case .h264Software:
                return ["-c:v", "libx264", "-preset", "medium", "-crf", h264CRF, "-profile:v", "high"]
            }
        }
    }

    private struct EncoderSelectionKey: Hashable {
        let width: Int
        let height: Int
        let codec: String
        let quality: String
    }

    /// Scoped to one user-started operation. Reusing a successful selection
    /// avoids launching one or two throwaway FFmpeg processes for every later
    /// video with the same output size and settings, while a new operation still
    /// revalidates current hardware availability.
    private final class EncoderSelectionCache {
        var values: [EncoderSelectionKey: VideoEncoder] = [:]
        var videoToolboxSpatialAQ: Bool?
    }

    /// Whether this FFmpeg's VideoToolbox encoders accept `-spatial_aq`,
    /// read once per operation from the encoder help.
    private func videoToolboxSupportsSpatialAQ(ffmpeg: URL, selections: EncoderSelectionCache) async -> Bool {
        if let known = selections.videoToolboxSpatialAQ { return known }
        let help = (try? await runner.run(
            executable: ffmpeg,
            arguments: ["-hide_banner", "-h", "encoder=h264_videotoolbox"],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
            separatesStandardError: true
        )) ?? ""
        let supported = Self.videoToolboxHelpListsSpatialAQ(help)
        selections.videoToolboxSpatialAQ = supported
        return supported
    }

    public static func videoToolboxHelpListsSpatialAQ(_ help: String) -> Bool {
        help.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-spatial_aq ") }
    }

    private func selectEncoder(
        ffmpeg: URL,
        width: Int,
        height: Int,
        workRoot: URL,
        requestedCodec: VideoCodec,
        quality: VideoQuality,
        selections: EncoderSelectionCache,
        fallbackHandler: EncoderFallbackHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> VideoEncoder {
        let testOutput = workRoot.appendingPathComponent("encoder-test.mp4")
        let targetSize = Self.evenEncoderSize(width: width, height: height)
        let selectionKey = EncoderSelectionKey(
            width: targetSize.width,
            height: targetSize.height,
            codec: requestedCodec.rawValue,
            quality: quality.rawValue
        )
        if let selected = selections.values[selectionKey] {
            progress(ProgressUpdate(
                fraction: 0.018,
                stage: "编码器检查",
                detail: "复用已验证的 \(selected.title) · \(targetSize.description)",
                kind: .log
            ))
            return selected
        }
        let candidates: [VideoEncoder.Backend]
        switch requestedCodec {
        case .automatic:
            candidates = [.hevcVideoToolbox, .h264VideoToolbox, .h264Software]
        case .hevc:
            candidates = [.hevcVideoToolbox, .hevcSoftware]
        case .h264:
            candidates = [.h264VideoToolbox, .h264Software]
        }

        var lastError: Error?
        var failedHardwareChecks: [String] = []
        let spatialAQ = await videoToolboxSupportsSpatialAQ(ffmpeg: ffmpeg, selections: selections)
        for backend in candidates {
            let candidate = VideoEncoder(backend: backend, quality: quality, usesSpatialAQ: spatialAQ)
            if !candidate.usesHardware, !failedHardwareChecks.isEmpty, let fallbackHandler {
                let request = EncoderFallbackRequest(
                    requestedCodec: requestedCodec,
                    targetSize: targetSize,
                    failedHardwareChecks: failedHardwareChecks,
                    softwareEncoderTitle: candidate.title
                )
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "等待编码回退确认",
                    detail: "Apple 硬件编码未通过目标预检；是否仅本次改用 \(candidate.title)"
                ))
                guard await fallbackHandler(request) else {
                    throw ProcessorError.encoderFallbackDeclined
                }
                try checkCancellation()
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "编码器检查",
                    detail: "用户已确认仅本次改用 \(candidate.title)",
                    kind: .log
                ))
            }

            let preflightSizes = candidate.usesHardware
                ? Self.hardwareEncoderPreflightSizes(targetWidth: targetSize.width, targetHeight: targetSize.height)
                : [targetSize]
            let primarySize = preflightSizes[0]
            do {
                try await runEncoderPreflight(
                    ffmpeg: ffmpeg,
                    encoder: candidate,
                    size: primarySize,
                    output: testOutput
                )
                if candidate.usesHardware {
                    progress(ProgressUpdate(
                        fraction: 0.018,
                        stage: "编码器检查",
                        detail: "\(candidate.title) · \(primarySize.description) 目标预检通过",
                        kind: .log
                    ))
                }
                progress(ProgressUpdate(fraction: 0.018, stage: "编码器检查", detail: "已选择 \(candidate.title)", kind: .log))
                selections.values[selectionKey] = candidate
                return candidate
            } catch ProcessorError.cancelled {
                throw ProcessorError.cancelled
            } catch {
                lastError = error
                if candidate.usesHardware {
                    var failedCheck = "\(candidate.title) · \(primarySize.description)"
                    if preflightSizes.count > 1 {
                        let diagnosticSize = preflightSizes[1]
                        do {
                            try await runEncoderPreflight(
                                ffmpeg: ffmpeg,
                                encoder: candidate,
                                size: diagnosticSize,
                                output: testOutput
                            )
                            failedCheck += "（\(diagnosticSize.description) 可用，仅目标尺寸失败）"
                            progress(ProgressUpdate(
                                fraction: 0.018,
                                stage: "编码器检查",
                                detail: "\(candidate.title) · \(diagnosticSize.description) 诊断通过，仅目标尺寸不可用",
                                kind: .log
                            ))
                        } catch ProcessorError.cancelled {
                            throw ProcessorError.cancelled
                        } catch {
                            failedCheck += "（\(diagnosticSize.description) 同样不可用）"
                            progress(ProgressUpdate(
                                fraction: 0.018,
                                stage: "编码器检查",
                                detail: "\(candidate.title) · \(diagnosticSize.description) 诊断同样失败",
                                kind: .log
                            ))
                        }
                    }
                    failedHardwareChecks.append(failedCheck)
                }
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "编码器检查",
                    detail: "\(candidate.title) · \(primarySize.description) 不可用，尝试后备方案",
                    kind: .log
                ))
            }
        }
        throw lastError ?? ProcessorError.invalidMedia("没有可用的视频编码器")
    }

    private func runEncoderPreflight(
        ffmpeg: URL,
        encoder: VideoEncoder,
        size: EncoderPreflightSize,
        output: URL
    ) async throws {
        try checkCancellation()
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await runner.run(
            executable: ffmpeg,
            arguments: [
                "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "color=black:size=\(size.width)x\(size.height):rate=1",
                "-frames:v", "1",
            ] + encoder.arguments + ["-pix_fmt", "yuv420p", output.path],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
    }

    /// The first size is the only check on the normal path. A distinct 720p
    /// size follows only as a failure diagnostic, allowing the UI to distinguish
    /// an unsupported target resolution from a generally unavailable encoder.
    public static func hardwareEncoderPreflightSizes(
        targetWidth: Int,
        targetHeight: Int
    ) -> [EncoderPreflightSize] {
        let baseline = EncoderPreflightSize(width: 1280, height: 720)
        let target = evenEncoderSize(width: targetWidth, height: targetHeight)
        return target == baseline ? [target] : [target, baseline]
    }

    private static func evenEncoderSize(width: Int, height: Int) -> EncoderPreflightSize {
        EncoderPreflightSize(
            width: max(2, width / 2 * 2),
            height: max(2, height / 2 * 2)
        )
    }

    private func encodeArguments(
        frames: URL, fps: Double, encoder: VideoEncoder, resizeFilter: String? = nil, output: URL
    ) -> [String] {
        [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
            "-framerate", Self.frameRateArgument(fps),
            "-i", Self.frameSequencePattern(in: frames),
            "-an", "-vf", Self.videoEncodeFilter(resize: resizeFilter),
        ] + encoder.arguments + ["-pix_fmt", "yuv420p", "-movflags", "+faststart", output.path]
    }

    /// Frames are resized to the requested scale as a separate PNG pass only
    /// when RIFE interpolates them afterwards; otherwise the encoder does it.
    public static func resizesVideoFramesBeforeEncoding(mode: TaskMode, inferenceScale: Int, requestedScale: Int) -> Bool {
        mode.performsUpscale && inferenceScale != requestedScale && mode.performsInterpolation
    }

    /// The encoder's filter: an optional resize, then even dimensions for 4:2:0.
    public static func videoEncodeFilter(resize: String?) -> String {
        let evenDimensions = "scale=trunc(iw/2)*2:trunc(ih/2)*2"
        return resize.map { "\($0),\(evenDimensions)" } ?? evenDimensions
    }

    private func realESRGANArguments(
        input: URL,
        output: URL,
        models: URL,
        options: ProcessingOptions,
        inferenceScale: Int
    ) -> [String] {
        var arguments = [
            "-i", input.path,
            "-o", output.path,
            "-s", String(inferenceScale),
            "-n", options.model.rawValue,
            "-m", models.path,
            "-t", String(options.tileSize),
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
            "find_blob_index_by_name data failed",
            "find_blob_index_by_name output failed",
        ]
        guard fatalMarkers.contains(where: normalized.contains) else { return nil }
        return "Real-ESRGAN 模型加载失败；请重新运行环境准备或重新安装应用，确认模型文件已完整下载"
    }

    private func validateImageOutput(
        _ output: URL,
        input: URL,
        expectedWidth: Int,
        expectedHeight: Int,
        profile: ImageQualityProfile,
        ffmpeg: URL
    ) async throws -> ImageQualityMetrics {
        try validateImageOutputMetadata(
            output,
            expectedWidth: expectedWidth,
            expectedHeight: expectedHeight
        )
        try await validateImageDecodability(output, ffmpeg: ffmpeg)
        return try await Task.detached(priority: .utility) {
            try ImageQualityAuditor.audit(input: input, output: output, profile: profile)
        }.value
    }

    private func validateVideoOutput(
        _ output: URL,
        input: URL,
        inputProbe: MediaProbe,
        expectedScale: Int,
        expectedFPS: Double,
        expectedFrameCount: Int,
        ffmpeg: URL,
        ffprobe: URL
    ) async throws {
        let result = try await probe(output, ffprobe: ffprobe)
        let expectedWidth = max(2, inputProbe.width * expectedScale / 2 * 2)
        let expectedHeight = max(2, inputProbe.height * expectedScale / 2 * 2)
        guard result.width == expectedWidth, result.height == expectedHeight else {
            throw ProcessorError.outputValidationFailed(
                "视频尺寸应为 \(expectedWidth)x\(expectedHeight)，实际为 \(result.width)x\(result.height)"
            )
        }
        let fpsTolerance = max(0.01, expectedFPS * 0.001)
        guard abs(result.fps - expectedFPS) <= fpsTolerance else {
            throw ProcessorError.outputValidationFailed(
                String(format: "视频帧率应为 %.3f，实际为 %.3f", expectedFPS, result.fps)
            )
        }
        let durationTolerance = max(0.5, 2 / max(1, expectedFPS))
        guard abs(result.duration - inputProbe.duration) <= durationTolerance else {
            throw ProcessorError.outputValidationFailed(
                String(format: "视频时长应约为 %.3f 秒，实际为 %.3f 秒", inputProbe.duration, result.duration)
            )
        }
        if result.audioStreamCount != inputProbe.audioStreamCount {
            throw ProcessorError.outputValidationFailed(
                "输入含 \(inputProbe.audioStreamCount) 条音轨，输出只有 \(result.audioStreamCount) 条"
            )
        }
        if let codecIssue = Self.audioCodecIssue(input: inputProbe, output: result) {
            throw ProcessorError.outputValidationFailed(codecIssue)
        }
        if result.frameCountIsReported && abs(result.frameCount - expectedFrameCount) > 1 {
            throw ProcessorError.outputValidationFailed(
                "视频应包含约 \(expectedFrameCount) 帧，实际编码 \(result.frameCount) 帧"
            )
        }
        if let timelineIssue = Self.audioTimelineIssue(input: inputProbe, output: result) {
            throw ProcessorError.outputValidationFailed(timelineIssue)
        }
        guard result.frameCount > 0, fileSize(of: output) > 0 else {
            throw ProcessorError.outputValidationFailed("视频没有有效画面或文件为空")
        }
        let duration = min(inputProbe.duration, result.duration)
        let windows = Self.temporalSampleStarts(duration: duration).map { start in
            TemporalSampleWindow(start: start, duration: min(3, max(0, duration - start)))
        }.filter { $0.duration > 0 }
        let outputAnalysis = try await analyzeTemporalWindows(
            in: output,
            windows: windows,
            includesLumaSamples: true,
            ffmpeg: ffmpeg
        )
        if Self.hasAlternatingBlackPattern(outputAnalysis.lumaSamples) {
            throw ProcessorError.outputValidationFailed("检测到交替黑帧，已阻止保存异常视频")
        }
        try await validateTemporalContinuity(
            input: input,
            windows: windows,
            outputFreezeDurations: outputAnalysis.freezeDurations,
            ffmpeg: ffmpeg
        )
    }

    private struct TemporalSampleWindow {
        let start: Double
        let duration: Double
    }

    private struct TemporalWindowAnalysis {
        let lumaSamples: [Double]
        let freezeDurations: [Double]
    }

    public static func hasAlternatingBlackPattern(_ lumaSamples: [Double]) -> Bool {
        guard lumaSamples.count >= 6 else { return false }
        let even = lumaSamples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
        let odd = lumaSamples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? nil : $0.element }
        guard !even.isEmpty, !odd.isEmpty else { return false }

        func ratio(_ values: [Double], matching predicate: (Double) -> Bool) -> Double {
            Double(values.filter(predicate).count) / Double(values.count)
        }

        let evenBlack = ratio(even) { $0 <= 18.5 }
        let oddBlack = ratio(odd) { $0 <= 18.5 }
        let evenVisible = ratio(even) { $0 >= 24 }
        let oddVisible = ratio(odd) { $0 >= 24 }
        return (evenBlack >= 0.8 && oddVisible >= 0.8) || (oddBlack >= 0.8 && evenVisible >= 0.8)
    }

    public static func audioTimelineIssue(input: MediaProbe, output: MediaProbe) -> String? {
        guard input.audioStreamCount == output.audioStreamCount else {
            return "输入含 \(input.audioStreamCount) 条音轨，输出只有 \(output.audioStreamCount) 条"
        }
        for index in 0..<input.audioStreamCount {
            let inputDuration = input.audioStreamDurations.indices.contains(index)
                ? input.audioStreamDurations[index] : 0
            let outputDuration = output.audioStreamDurations.indices.contains(index)
                ? output.audioStreamDurations[index] : 0
            if inputDuration > 0, outputDuration > 0 {
                let expectedDuration = min(inputDuration, output.duration)
                let tolerance = max(0.35, expectedDuration * 0.01)
                if abs(outputDuration - expectedDuration) > tolerance {
                    return String(
                        format: "第 %d 条音轨时长漂移：应约 %.3f 秒，实际 %.3f 秒",
                        index + 1, expectedDuration, outputDuration
                    )
                }
            }

            let inputStart = input.audioStreamStartTimes.indices.contains(index)
                ? input.audioStreamStartTimes[index] : input.videoStartTime
            let outputStart = output.audioStreamStartTimes.indices.contains(index)
                ? output.audioStreamStartTimes[index] : output.videoStartTime
            let inputOffset = inputStart - input.videoStartTime
            let outputOffset = outputStart - output.videoStartTime
            if abs(outputOffset - inputOffset) > 0.25 {
                return String(
                    format: "第 %d 条音轨起点漂移：输入偏移 %.3f 秒，输出偏移 %.3f 秒",
                    index + 1, inputOffset, outputOffset
                )
            }
        }
        return nil
    }

    public struct AudioMuxItem: Sendable, Equatable {
        public let sourceCodec: String
        public let outputCodec: String
        public let copiesSource: Bool
        public let bitrate: String

        public init(sourceCodec: String, outputCodec: String, copiesSource: Bool, bitrate: String) {
            self.sourceCodec = sourceCodec
            self.outputCodec = outputCodec
            self.copiesSource = copiesSource
            self.bitrate = bitrate
        }
    }

    /// Conservative QuickTime/MP4 allowlist. Codecs outside this set are
    /// transcoded independently so one incompatible track does not force a
    /// lossy re-encode of every other track.
    public static func audioMuxPlan(for input: MediaProbe, bitrate: String) -> [AudioMuxItem] {
        let copyableCodecs: Set<String> = ["aac", "alac", "ac3", "eac3", "mp3"]
        return (0..<input.audioStreamCount).map { index in
            let source = input.audioStreamCodecs.indices.contains(index)
                ? input.audioStreamCodecs[index].lowercased()
                : ""
            let copiesSource = copyableCodecs.contains(source)
            return AudioMuxItem(
                sourceCodec: source,
                outputCodec: copiesSource ? source : "aac",
                copiesSource: copiesSource,
                bitrate: bitrate
            )
        }
    }

    public static func audioCodecIssue(input: MediaProbe, output: MediaProbe) -> String? {
        let expected = audioMuxPlan(for: input, bitrate: "").map(\.outputCodec)
        guard expected.count == output.audioStreamCount else {
            return "音轨数量不一致，无法验证编码格式"
        }
        for (index, expectedCodec) in expected.enumerated() {
            let actualCodec = output.audioStreamCodecs.indices.contains(index)
                ? output.audioStreamCodecs[index].lowercased()
                : ""
            if actualCodec != expectedCodec {
                return "第 \(index + 1) 条音轨编码应为 \(expectedCodec)，实际为 \(actualCodec.isEmpty ? "未知" : actualCodec)"
            }
        }
        return nil
    }

    public static func temporalSampleStarts(duration: Double, window: Double = 3) -> [Double] {
        guard duration > 0, window > 0 else { return [] }
        let maximumStart = max(0, duration - window)
        if maximumStart == 0 { return [0] }
        let fractions: [Double] = duration <= 12 ? [0, 1] : [0, 0.25, 0.5, 0.75, 1]
        var result: [Double] = []
        for fraction in fractions {
            let value = maximumStart * fraction
            if result.last.map({ abs($0 - value) > 0.01 }) ?? true { result.append(value) }
        }
        return result
    }

    public static func longestFreezeDuration(in detectorOutput: String, analyzedDuration: Double) -> Double {
        longestFreezeDurations(in: detectorOutput, analyzedDurations: [analyzedDuration]).first ?? 0
    }

    /// Parses independently named `freezedetect@jgvN` filters from one FFmpeg
    /// process. A single unlabeled stream remains supported for diagnostics and
    /// backwards-compatible self-tests.
    public static func longestFreezeDurations(
        in detectorOutput: String,
        analyzedDurations: [Double]
    ) -> [Double] {
        guard !analyzedDurations.isEmpty else { return [] }
        var longest = Array(repeating: 0.0, count: analyzedDurations.count)
        var openFreezeStarts = Array<Double?>(repeating: nil, count: analyzedDurations.count)
        for lineSlice in detectorOutput.split(whereSeparator: { $0.isNewline }) {
            let line = String(lineSlice)
            let index = freezeWindowIndex(in: line) ?? (analyzedDurations.count == 1 ? 0 : nil)
            guard let index, analyzedDurations.indices.contains(index) else { continue }
            if let value = freezeValue(in: line, marker: "lavfi.freezedetect.freeze_start:") {
                openFreezeStarts[index] = value
            }
            if let value = freezeValue(in: line, marker: "lavfi.freezedetect.freeze_duration:") {
                longest[index] = max(longest[index], value)
            }
            if line.contains("lavfi.freezedetect.freeze_end:") { openFreezeStarts[index] = nil }
        }
        for index in analyzedDurations.indices {
            if let openFreezeStart = openFreezeStarts[index] {
                longest[index] = max(longest[index], max(0, analyzedDurations[index] - openFreezeStart))
            }
        }
        return longest
    }

    private static func freezeWindowIndex(in line: String) -> Int? {
        guard let range = line.range(of: "[freezedetect@jgv") else { return nil }
        let digits = line[range.upperBound...].prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : Int(digits)
    }

    private static func freezeValue(in line: String, marker: String) -> Double? {
        guard let range = line.range(of: marker) else { return nil }
        let tail = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = tail.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
        return Double(token)
    }

    private func validateTemporalContinuity(
        input: URL,
        windows: [TemporalSampleWindow],
        outputFreezeDurations: [Double],
        ffmpeg: URL
    ) async throws {
        let suspiciousIndices = windows.indices.filter {
            outputFreezeDurations.indices.contains($0) && outputFreezeDurations[$0] >= 1.25
        }
        guard !suspiciousIndices.isEmpty else { return }
        try checkCancellation()
        let suspiciousWindows = suspiciousIndices.map { windows[$0] }
        let inputAnalysis = try await analyzeTemporalWindows(
            in: input,
            windows: suspiciousWindows,
            includesLumaSamples: false,
            ffmpeg: ffmpeg
        )
        for (position, outputIndex) in suspiciousIndices.enumerated() {
            let outputFreeze = outputFreezeDurations[outputIndex]
            let inputFreeze = inputAnalysis.freezeDurations.indices.contains(position)
                ? inputAnalysis.freezeDurations[position] : 0
            if outputFreeze > inputFreeze + 0.75 {
                throw ProcessorError.outputValidationFailed(String(
                    format: "在 %.1f 秒附近检测到新增长冻结：输出 %.2f 秒，原片 %.2f 秒",
                    windows[outputIndex].start, outputFreeze, inputFreeze
                ))
            }
        }
    }

    private func analyzeTemporalWindows(
        in video: URL,
        windows: [TemporalSampleWindow],
        includesLumaSamples: Bool,
        ffmpeg: URL
    ) async throws -> TemporalWindowAnalysis {
        guard !windows.isEmpty else { return TemporalWindowAnalysis(lumaSamples: [], freezeDurations: []) }
        var arguments = ["-hide_banner", "-loglevel", "info", "-nostats"]
        for window in windows {
            arguments += [
                "-ss", formatDecimal(window.start),
                "-t", formatDecimal(window.duration),
                "-i", video.path,
            ]
        }

        var filters: [String] = []
        var outputLabels: [String] = []
        for index in windows.indices {
            let freezeInput: String
            if index == 0, includesLumaSamples {
                filters.append("[0:v]split=2[jgv_luma_input][jgv_freeze_input]")
                filters.append("[jgv_luma_input]select=lt(n\\,16),signalstats,metadata=print:file=-[jgv_luma]")
                outputLabels.append("jgv_luma")
                freezeInput = "jgv_freeze_input"
            } else {
                freezeInput = "\(index):v"
            }
            let outputLabel = "jgv_freeze_\(index)"
            filters.append(
                "[\(freezeInput)]scale=320:-2:force_original_aspect_ratio=decrease," +
                "freezedetect@jgv\(index)=n=-50dB:d=1[\(outputLabel)]"
            )
            outputLabels.append(outputLabel)
        }
        arguments += ["-filter_complex", filters.joined(separator: ";")]
        for outputLabel in outputLabels { arguments += ["-map", "[\(outputLabel)]"] }
        arguments += ["-an", "-f", "null", "-"]

        let text = try await runner.run(
            executable: ffmpeg,
            arguments: arguments,
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
        let lumaPrefix = "lavfi.signalstats.YAVG="
        let lumaSamples = text.split(whereSeparator: { $0.isNewline }).compactMap { line -> Double? in
            guard line.hasPrefix(lumaPrefix) else { return nil }
            return Double(line.dropFirst(lumaPrefix.count))
        }
        var freezeDurations = Self.longestFreezeDurations(in: text, analyzedDurations: windows.map(\.duration))
        if Self.freezeEventsNeedPerWindowAnalysis(in: text, windowCount: windows.count) {
            // Each window on its own, so every event belongs to that window.
            freezeDurations = []
            for window in windows {
                try checkCancellation()
                let single = try await analyzeTemporalWindows(
                    in: video, windows: [window], includesLumaSamples: false, ffmpeg: ffmpeg
                )
                freezeDurations.append(single.freezeDurations.first ?? 0)
            }
        }
        return TemporalWindowAnalysis(lumaSamples: lumaSamples, freezeDurations: freezeDurations)
    }

    /// FFmpeg 8 logs each detector under its instance name
    /// (`[freezedetect@jgv2 @ …]`); FFmpeg 7 logs `[freezedetect @ …]` only, so
    /// events from several windows cannot be told apart.
    public static func freezeEventsNeedPerWindowAnalysis(in detectorOutput: String, windowCount: Int) -> Bool {
        guard windowCount > 1 else { return false }
        return detectorOutput.split(whereSeparator: { $0.isNewline }).contains { line in
            line.contains("lavfi.freezedetect.") && freezeWindowIndex(in: String(line)) == nil
        }
    }

    private func probe(_ input: URL, ffprobe: URL) async throws -> MediaProbe {
        let output = try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-show_streams", "-show_format", "-of", "json", input.path],
            separatesStandardError: true
        )
        guard let data = output.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let video = streams.first(where: { ($0["codec_type"] as? String) == "video" }) else {
            throw ProcessorError.invalidMedia(input.lastPathComponent)
        }
        let format = json["format"] as? [String: Any]
        let width = numberInt(video["width"])
        let height = numberInt(video["height"])
        let averageFrameRate = (video["avg_frame_rate"] as? String) ?? "0/1"
        let realFrameRate = (video["r_frame_rate"] as? String) ?? averageFrameRate
        let fps = Self.parseRate(averageFrameRate) > 0
            ? Self.parseRate(averageFrameRate)
            : Self.parseRate(realFrameRate)
        // Matroska/WebM keep per-stream durations only in tags. The container
        // duration also covers a longer audio track, which overstated the
        // frame estimate and planned video chunks past the last frame.
        let streamDuration: ([String: Any]) -> Double? = { stream in
            if let duration = self.numberDouble(stream["duration"]) { return duration }
            guard let tags = stream["tags"] as? [String: Any],
                  let taggedDuration = tags["DURATION"] as? String else { return nil }
            return Self.parseClockDuration(taggedDuration)
        }
        let duration = streamDuration(video) ?? numberDouble(format?["duration"]) ?? 0
        let reportedFrames = numberInt(video["nb_frames"])
        let estimatedFrames = max(1, Int((duration * fps).rounded()))
        let frameCount = reportedFrames > 0 ? reportedFrames : estimatedFrames
        let audioStreams = streams.filter { ($0["codec_type"] as? String) == "audio" }
        let audioStreamCount = audioStreams.count
        let formatDuration = numberDouble(format?["duration"]) ?? duration
        let videoStartTime = numberDouble(video["start_time"]) ?? 0
        let containerStartTime = numberDouble(format?["start_time"]) ?? 0
        let audioDurations = audioStreams.map { streamDuration($0) ?? formatDuration }
        let audioStartTimes = audioStreams.map { numberDouble($0["start_time"]) ?? videoStartTime }
        let audioCodecs = audioStreams.map { ($0["codec_name"] as? String) ?? "" }
        let subtitleStreamCount = streams.filter { ($0["codec_type"] as? String) == "subtitle" }.count
        let metadataReportsVFR = Self.isVariableFrameRate(
            averageFrameRate: averageFrameRate,
            realFrameRate: realFrameRate
        )
        let sampledTimestampsReportVFR = metadataReportsVFR
            ? false
            : try await sampledVideoHasVariableFrameRate(
                input,
                ffprobe: ffprobe,
                nominalFrameRate: fps,
                duration: duration,
                expectedFrameCount: frameCount
            )
        if let issue = Self.videoInputCompatibilityIssue(
            pixelFormat: (video["pix_fmt"] as? String) ?? "",
            bitsPerRawSample: max(
                numberInt(video["bits_per_raw_sample"]),
                numberInt(video["bits_per_component"])
            ),
            colorTransfer: (video["color_transfer"] as? String) ?? "",
            colorPrimaries: (video["color_primaries"] as? String) ?? "",
            averageFrameRate: averageFrameRate,
            realFrameRate: realFrameRate,
            subtitleStreamCount: subtitleStreamCount,
            hasVariableFrameTimestamps: sampledTimestampsReportVFR
        ) {
            throw ProcessorError.invalidMedia(issue)
        }
        return MediaProbe(
            width: width,
            height: height,
            fps: fps,
            duration: duration,
            frameCount: frameCount,
            audioStreamCount: audioStreamCount,
            frameCountIsReported: reportedFrames > 0,
            videoStartTime: videoStartTime,
            containerStartTime: containerStartTime,
            audioStreamDurations: audioDurations,
            audioStreamStartTimes: audioStartTimes,
            audioStreamCodecs: audioCodecs
        )
    }

    /// The current frame pipeline intentionally emits 8-bit SDR CFR video and
    /// the MP4 mux maps video plus audio only. Reject sources whose semantics
    /// would otherwise be silently destroyed. This boundary can be removed
    /// only after extraction, inference, encoding, muxing, and validation all
    /// preserve the corresponding capability end to end.
    public static func videoInputCompatibilityIssue(
        pixelFormat: String,
        bitsPerRawSample: Int,
        colorTransfer: String,
        colorPrimaries: String,
        averageFrameRate: String,
        realFrameRate: String,
        subtitleStreamCount: Int,
        hasVariableFrameTimestamps: Bool = false
    ) -> String? {
        let format = pixelFormat.lowercased()
        let transfer = colorTransfer.lowercased()
        let primaries = colorPrimaries.lowercased()
        let highBitDepthMarkers = [
            "p9", "p10", "p12", "p14", "p16", "p010", "p012", "p016",
            "10le", "12le", "16le",
        ]
        let hasHighBitDepth = bitsPerRawSample > 8
            || highBitDepthMarkers.contains(where: format.contains)
        let hasHDRTransfer = ["smpte2084", "arib-std-b67", "hlg", "pq"].contains(where: transfer.contains)
        let hasWideColor = primaries.contains("bt2020")
        if hasHighBitDepth || hasHDRTransfer || hasWideColor {
            return "检测到 HDR、广色域或高于 8-bit 的视频。当前增强管线只能可靠输出 8-bit SDR（Rec.709），继续处理会丢失动态范围或色彩。请先用剪辑软件导出 8-bit SDR Rec.709 副本后再处理，并保留原片。"
        }
        if subtitleStreamCount > 0 {
            return "检测到 \(subtitleStreamCount) 条字幕轨。当前 MP4 合成不会保留字幕；请先导出无字幕副本，增强完成后再重新封装原字幕。"
        }
        if hasVariableFrameTimestamps
            || isVariableFrameRate(averageFrameRate: averageFrameRate, realFrameRate: realFrameRate) {
            return "检测到可变帧率视频。当前逐帧增强会按固定帧率重建，可能改变原始时间戳。请先转为恒定帧率（CFR）副本后再处理。"
        }
        return nil
    }

    public static func isVariableFrameRate(
        averageFrameRate: String,
        realFrameRate: String
    ) -> Bool {
        let average = parseRate(averageFrameRate)
        let nominal = parseRate(realFrameRate)
        guard average.isFinite, nominal.isFinite, average > 0, nominal > 0 else { return false }
        return abs(average - nominal) / max(average, nominal) > 0.01
    }

    /// Detects VFR from one contiguous presentation-timestamp window even when
    /// container metadata reports identical average and nominal rates. The
    /// caller probes windows separately so repeated PTS and long local gaps are
    /// evidence rather than being confused with overlap between sample ranges.
    public static func hasVariableFrameTimestamps(
        _ timestamps: [Double],
        nominalFrameRate: Double
    ) -> Bool {
        let ordered = timestamps.filter(\.isFinite)
        guard ordered.count >= 4 else { return false }
        let nominalInterval = nominalFrameRate.isFinite && nominalFrameRate > 0
            ? 1 / nominalFrameRate
            : 0
        var deltas: [Double] = []
        deltas.reserveCapacity(ordered.count - 1)
        for (earlier, later) in zip(ordered, ordered.dropFirst()) {
            let delta = later - earlier
            if delta <= 0.000_001 { return true }
            deltas.append(delta)
        }
        deltas.sort()
        guard deltas.count >= 3 else { return false }
        let median = deltas[deltas.count / 2]
        let reference = nominalInterval > 0 ? nominalInterval : median
        let tolerance = max(0.001, reference * 0.08)
        if nominalInterval > 0, abs(median - nominalInterval) > tolerance {
            return true
        }
        return deltas.contains { abs($0 - median) > tolerance }
    }

    private func sampledVideoHasVariableFrameRate(
        _ input: URL,
        ffprobe: URL,
        nominalFrameRate: Double,
        duration: Double,
        expectedFrameCount: Int
    ) async throws -> Bool {
        guard expectedFrameCount >= 4, duration > 0 else { return false }
        let minimumFourFrameWindow = nominalFrameRate.isFinite && nominalFrameRate > 0
            ? 4.25 / nominalFrameRate
            : 3
        let windowDuration = min(duration, max(3, minimumFourFrameWindow))
        let finalStart = max(0, duration - windowDuration)
        let starts = [0.0, finalStart * 0.25, finalStart * 0.5, finalStart * 0.75, finalStart]
        var uniqueStarts: [Double] = []
        for start in starts where uniqueStarts.last.map({ abs(start - $0) >= 0.25 }) ?? true {
            uniqueStarts.append(start)
        }
        var sampledFrameCount = 0
        var analyzedWindow = false
        for start in uniqueStarts {
            let interval = String(
                format: "%.3f%%+%.3f",
                locale: Locale(identifier: "en_US_POSIX"),
                start,
                windowDuration
            )
            let output = try await runner.run(
                executable: ffprobe,
                arguments: [
                    "-v", "error",
                    "-select_streams", "v:0",
                    "-read_intervals", interval,
                    "-show_frames",
                    "-show_entries", "frame=best_effort_timestamp_time",
                    "-of", "json",
                    input.path,
                ],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                separatesStandardError: true
            )
            guard let data = output.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let frames = object["frames"] as? [[String: Any]] else {
                throw ProcessorError.invalidMedia("无法验证视频是否为恒定帧率；请先导出 CFR 副本后再处理。")
            }
            let timestamps = frames.compactMap { numberDouble($0["best_effort_timestamp_time"]) }
            sampledFrameCount += timestamps.count
            guard timestamps.count >= 4 else { continue }
            analyzedWindow = true
            if Self.hasVariableFrameTimestamps(timestamps, nominalFrameRate: nominalFrameRate) {
                return true
            }
        }
        let minimumEvidence = min(expectedFrameCount, 4)
        guard analyzedWindow, sampledFrameCount >= minimumEvidence else {
            throw ProcessorError.invalidMedia("视频时间戳不足，无法确认恒定帧率；请先导出 CFR 副本后再处理。")
        }
        return false
    }

    public static func parseRate(_ value: String) -> Double {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2, let numerator = Double(parts[0]), let denominator = Double(parts[1]), denominator != 0 {
            return numerator / denominator
        }
        return Double(value) ?? 0
    }

    public static func parseClockDuration(_ value: String) -> Double? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              hours >= 0, minutes >= 0, minutes < 60, seconds >= 0, seconds < 60 else {
            return nil
        }
        return hours * 3_600 + minutes * 60 + seconds
    }

    private func numberInt(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) ?? 0 }
        return 0
    }

    private func numberDouble(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    private func prepareOutputDirectory(for input: URL, override: URL?) throws -> URL {
        let directory = Self.outputDirectory(for: input, override: override)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func outputDirectory(for input: URL, override: URL?) -> URL {
        (override ?? input.deletingLastPathComponent()
            .appendingPathComponent("JiGuang Vision Output", isDirectory: true)).standardizedFileURL
    }

    private func interpolationSceneCutPairPositions(
        in directory: URL,
        frameCount: Int,
        leadingSignature: InterpolationSceneSignature?
    ) throws -> (pairStartPositions: [Int], trailingSignature: InterpolationSceneSignature) {
        guard frameCount > 0 else { throw ProcessorError.noFrames }
        var pairStartPositions: [Int] = []
        var previousSignature = leadingSignature
        var nextPairStartPosition = 0
        for frameNumber in 1...frameCount {
            try checkCancellation()
            let sourceFrame = try frame(numbered: frameNumber, in: directory)
            let currentSignature = try autoreleasepool {
                try Self.interpolationSceneSignature(at: sourceFrame)
            }
            if let previousSignature {
                if Self.isInterpolationSceneCut(previousSignature, currentSignature) {
                    pairStartPositions.append(nextPairStartPosition)
                }
                nextPairStartPosition += 1
            }
            previousSignature = currentSignature
        }
        guard let trailingSignature = previousSignature else { throw ProcessorError.noFrames }
        return (pairStartPositions, trailingSignature)
    }

    private func replaceInterpolationFramesAtSceneCuts(
        pairStartPositions: [Int],
        sourceFrames: URL,
        outputFrames: URL,
        hasLeadingContext: Bool,
        framePlan: InterpolationChunkFramePlan,
        interpolationFactor: Int
    ) throws -> Int {
        var replacedFrameCount = 0
        for pairStartPosition in Set(pairStartPositions).sorted() {
            try checkCancellation()
            guard pairStartPosition >= 0,
                  pairStartPosition < framePlan.inputFrameCount - 1,
                  let replacementRange = Self.interpolationSceneCutReplacementFrameRange(
                    pairStartPosition: pairStartPosition,
                    interpolationFactor: interpolationFactor
                  ),
                  replacementRange.upperBound <= framePlan.generatedFrameCount - interpolationFactor else {
                throw ProcessorError.outputValidationFailed(
                    "RIFE 切镜保护帧位置越界：\(pairStartPosition)"
                )
            }
            let sourceFrameNumber = pairStartPosition + (hasLeadingContext ? 0 : 1)
            let sourceFrame = try frame(numbered: sourceFrameNumber, in: sourceFrames)
            for outputFrameNumber in replacementRange {
                let outputFrame = try frame(numbered: outputFrameNumber, in: outputFrames)
                try FileManager.default.removeItem(at: outputFrame)
                try stageBatchInput(from: sourceFrame, to: outputFrame)
                replacedFrameCount += 1
            }
        }
        return replacedFrameCount
    }

    private func stageBatchInput(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.linkItem(at: source, to: destination)
        } catch {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    public func suggestedOutputURL(for input: URL, mode: TaskMode, options: ProcessingOptions) -> URL {
        let directory = options.outputDirectory ?? input.deletingLastPathComponent().appendingPathComponent("JiGuang Vision Output", isDirectory: true)
        let base: String
        switch mode {
        case .imageUpscale where options.usesGenerativeImageEngine(for: mode):
            base = "\(input.deletingPathExtension().lastPathComponent)-GenAI-4x"
        case .imageUpscale: base = "\(input.deletingPathExtension().lastPathComponent)-\(options.requiresPhotoFidelityProcessing(for: input) ? "Natural" : "AI")-\(options.scale)x"
        case .videoUpscale: base = "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x"
        case .videoInterpolate: base = "\(input.deletingPathExtension().lastPathComponent)-RIFE-\(options.interpolationFactor)xFPS"
        case .videoEnhance: base = "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x-RIFE-\(options.interpolationFactor)xFPS"
        }
        return directory.appendingPathComponent(base).appendingPathExtension(mode.expectsImages ? "png" : "mp4")
    }

    private func uniqueOutputURL(directory: URL, baseName: String, extension ext: String) -> URL {
        var candidate = directory.appendingPathComponent(baseName).appendingPathExtension(ext)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(index)").appendingPathExtension(ext)
            index += 1
        }
        return candidate
    }

    private func countFrames(in directory: URL) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        return names.reduce(into: 0) { count, name in
            if name.hasSuffix(".png") { count += 1 }
        }
    }

    private func frame(numbered index: Int, in directory: URL) throws -> URL {
        let frame = directory.appendingPathComponent(String(format: "%08d.png", index))
        guard FileManager.default.fileExists(atPath: frame.path) else {
            throw ProcessorError.outputValidationFailed(
                "RIFE 分段缺少边界源帧：\(frame.lastPathComponent)"
            )
        }
        return frame
    }

    private func removeTrailingFrames(
        in directory: URL,
        generatedFrameCount: Int,
        count: Int
    ) throws {
        guard count > 0 else { return }
        guard generatedFrameCount > count else {
            throw ProcessorError.outputValidationFailed(
                "RIFE 分段边界没有足够帧可裁剪：现有 \(generatedFrameCount)，需要移除 \(count)"
            )
        }
        for index in (generatedFrameCount - count + 1)...generatedFrameCount {
            try FileManager.default.removeItem(at: frame(numbered: index, in: directory))
        }
    }

    func fileSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func availableSpace(at directory: URL) -> Int64 {
        if let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? Int64.max / 4
    }

    private func formatDecimal(_ value: Double) -> String {
        Self.decimalArgument(value)
    }

    private static func decimalArgument(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func percentForwarder(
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
    private func realESRGANProgressForwarder(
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

    private func ffmpegProgressForwarder(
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

    private func resetCancellation() {
        cancellationLock.lock()
        cancellationRequested = false
        cancellationLock.unlock()
    }

    /// The quality audit can be the slowest step after the staged file is
    /// complete. Re-check at the commit boundary so a cancellation observed
    /// during that audit never publishes the staged result as a success. A
    /// recovery checkpoint is executed by `AtomicOutputCommitter` after the
    /// exact collision-resolved rename and before success returns, enclosing
    /// work-directory cleanup, or a later input can begin.
    private func commitValidatedOutput(
        stagedOutput: URL,
        preferredDestination: URL,
        input: URL,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?
    ) throws -> URL {
        try checkCancellation()
        return try AtomicOutputCommitter.commit(
            stagedOutput: stagedOutput,
            preferredDestination: preferredDestination,
            beforeCommit: { try self.checkCancellation() },
            afterCommit: { output in
                try self.persistRecoveryCheckpoint(
                    .completed(input: input, output: output),
                    handler: recoveryCheckpointHandler
                )
            }
        )
    }

    /// Record cleanup intent before creating the directory. A crash after the
    /// durable checkpoint but before `mkdir` is harmless because recovery
    /// treats a confirmed-missing directory as already clean; the opposite
    /// order could leave a large unowned cache after a crash.
    private func checkpointWorkingDirectory(
        _ directory: URL,
        input: URL?,
        handler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) throws {
        try persistRecoveryCheckpoint(.workDirectory(directory), handler: handler)
        progress(ProgressUpdate(
            fraction: 0,
            stage: "记录暂存目录",
            detail: directory.path,
            kind: .workingDirectory,
            input: input
        ))
    }

    private func persistRecoveryCheckpoint(
        _ change: ProcessingSessionChange,
        handler: RecoveryCheckpointHandler?
    ) throws {
        guard let handler else { return }
        do {
            try handler(change)
        } catch let error as ProcessorError {
            if case .recoveryCheckpointFailed = error { throw error }
            throw ProcessorError.recoveryCheckpointFailed(
                change: change,
                detail: error.localizedDescription
            )
        } catch {
            throw ProcessorError.recoveryCheckpointFailed(
                change: change,
                detail: error.localizedDescription
            )
        }
    }

    func checkCancellation() throws {
        cancellationLock.lock()
        let cancelled = cancellationRequested
        cancellationLock.unlock()
        if cancelled || Task.isCancelled { throw ProcessorError.cancelled }
    }

    func rethrowIfCancelled(_ error: Error) throws {
        if error is CancellationError {
            throw CancellationError()
        }
        if let processorError = error as? ProcessorError,
           case .cancelled = processorError {
            throw processorError
        }
    }

    func rethrowIfRecoveryCheckpointFailed(_ error: Error) throws {
        guard let processorError = error as? ProcessorError,
              case .recoveryCheckpointFailed = processorError else { return }
        throw processorError
    }
}
