import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// The source frames one video chunk extracts. Consecutive chunks are
/// contiguous, so together they cover every frame exactly once.
public struct VideoChunkFrameRange: Sendable, Equatable {
    public let index: Int
    public let firstFrame: Int
    /// `nil` for the final chunk, which reads to the end of the stream.
    public let frameCount: Int?

    public var isFinal: Bool { frameCount == nil }

    init(index: Int, firstFrame: Int, frameCount: Int?) {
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

/// Generated-frame count for one RIFE chunk, merged into 1 % steps.
private final class RIFEFrameProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let expectedFrameCount: Int
    private var completedFrameCount = 0
    private var coalescer = PercentProgressCoalescer()

    init(expectedFrameCount: Int) {
        self.expectedFrameCount = max(1, expectedFrameCount)
    }

    func frameDone() -> (percent: Double, completed: Int)? {
        lock.lock()
        defer { lock.unlock() }
        completedFrameCount = min(expectedFrameCount, completedFrameCount + 1)
        let overall = Double(completedFrameCount) / Double(expectedFrameCount) * 100
        return coalescer.consume(reportedPercent: overall).map { ($0, completedFrameCount) }
    }

    func reported(percent: Double) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return coalescer.consume(reportedPercent: percent)
    }
}

public struct InterpolationSceneSignature: Codable, Sendable, Equatable {
    public let rgb: [Double]
    public let histogram: [Double]

    public init(rgb: [Double], histogram: [Double]) {
        self.rgb = rgb
        self.histogram = histogram
    }
}

// The chunked video pipeline: frame extraction, AI upscaling, RIFE interpolation, encoding and muxing.
extension MediaProcessor {

    /// Decides whether a checkpoint is useful after an operation failed. The
    /// segment itself can be retried after an interruption or an unavailable
    /// volume. Deterministic media/validation failures are discarded so a
    /// later run cannot get stuck replaying the same bad segment list.
    public static func shouldRetainVideoCheckpoint(for error: Error) -> Bool {
        if error is CancellationError { return true }
        if let processorError = error as? ProcessorError {
            switch processorError {
            case .cancelled, .insufficientSpace:
                return true
            case .processFailed:
                // The segments were checked one by one, so a tool that failed
                // afterwards (subtitles, container, metadata) does not cost them.
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            switch nsError.code {
            case Int(ENOSPC), Int(ENOENT), Int(ENOTDIR), Int(ENODEV), Int(ENXIO), Int(EIO):
                return true
            default:
                break
            }
        }
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case CocoaError.Code.fileWriteOutOfSpace.rawValue,
                 CocoaError.Code.fileNoSuchFile.rawValue,
                 CocoaError.Code.fileReadNoSuchFile.rawValue:
                return true
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return shouldRetainVideoCheckpoint(for: underlying)
        }
        return false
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

    /// VideoToolbox returns NV12/P010. Restore the software decoder's
    /// planar layout before any colour conversion or FFmpeg uses a different
    /// chroma upsampler. ProRes still differs even after that conversion.
    package static func supportsHardwareDecoding(probe: MediaProbe, fieldOrder: VideoFieldOrder?) -> Bool {
        let source = probe.source
        guard fieldOrder == nil, !source.isFlaggedInterlaced, source.timeline == nil,
              source.orientation == .upright, !source.hasDolbyVision,
              source.color.effectiveRange == "tv", probe.width.isMultiple(of: 2), probe.height.isMultiple(of: 2),
              max(probe.width, probe.height) >= 1_920 else { return false }
        switch (source.codecName.lowercased(), source.color.pixelFormat, source.color.bitDepth) {
        case ("h264", "yuv420p", 8), ("hevc", "yuv420p", 8), ("hevc", "yuv420p10le", 10): return true
        default: return false
        }
    }

    /// Each attempt owns only its chunk's unpublished pictures or temporary
    /// segment. Retry after the decoder has stopped and the partial output
    /// is gone. Never mix earlier hardware frames with a software retry.
    package func decodeVideoChunk<Value>(
        hardware: inout Bool, partialOutput: URL, directory: Bool, fraction: Double,
        progress: ProgressHandler, attempt: (Bool) async throws -> Value
    ) async throws -> Value {
        try checkCancellation()
        do {
            return try await attempt(hardware)
        } catch {
            try rethrowIfCancelled(error)
            try checkCancellation()
            guard hardware, let failure = error as? ProcessorError else { throw error }
            switch failure {
            case .processFailed(let command, _, _) where directory || command == "FFmpeg（解码）": break
            case .noFrames, .outputValidationFailed: break
            default: throw error
            }
            hardware = false
            progress(ProgressUpdate(fraction: fraction, stage: "视频解码",
                detail: "VideoToolbox 解码失败，改用软件解码重试：\(error.localizedDescription)", kind: .log))
            if FileManager.default.fileExists(atPath: partialOutput.path) {
                try FileManager.default.removeItem(at: partialOutput)
            }
            if directory {
                try FileManager.default.createDirectory(at: partialOutput, withIntermediateDirectories: true)
            }
            try checkCancellation()
            return try await attempt(false)
        }
    }

    /// Selects one chunk's frames by absolute presentation time. `-copyts`
    /// keeps source timestamps, so every chunk's `trim` compares against the
    /// same half-frame boundaries and adjacent windows partition the stream.
    /// A `-frames:v` cap alone would silently take later frames whenever a
    /// seek landed past the window. The first chunk has no lower bound and the
    /// final chunk no upper bound, so frames off the nominal grid at either
    /// end of the stream are never lost.
    ///
    /// Whatever the source needs is added to the same filter chain. FFmpeg
    /// itself turns rotated pictures before the first filter, except when
    /// fields still have to be joined first.
    public static func videoChunkExtractionArguments(
        input: URL,
        chunk: VideoChunkFrameRange,
        probe: MediaProbe,
        fieldOrder: VideoFieldOrder? = nil,
        handling: VideoInputHandling = VideoInputHandling(),
        outputDirectory: URL,
        allowHardwareDecoding: Bool = true
    ) -> [String] {
        let source = videoExtractionSource(input: input, chunk: chunk, probe: probe, fieldOrder: fieldOrder,
                                           handling: handling, allowHardwareDecoding: allowHardwareDecoding)
        return ["-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y"] + source.input
            + (source.filters.isEmpty ? [] : ["-vf", source.filters.joined(separator: ",")]) + source.frameLimit
            + [
                "-fps_mode", "passthrough",
                "-compression_level", String(intermediatePNGCompressionLevel),
                frameSequencePattern(in: outputDirectory),
            ]
    }

    /// What to read for a chunk and how to filter it, whatever the pictures
    /// are written to.
    package static func videoExtractionSource(
        input: URL, chunk: VideoChunkFrameRange, probe: MediaProbe, fieldOrder: VideoFieldOrder?,
        handling: VideoInputHandling, allowHardwareDecoding: Bool
    ) -> (input: [String], filters: [String], frameLimit: [String]) {
        let turnsExplicitly = fieldOrder != nil && probe.source.orientation.filter != nil
        func boundary(beforeFrame frame: Int) -> Double {
            videoChunkBoundaryTime(beforeFrame: frame, fps: probe.fps, videoStartTime: probe.videoStartTime)
        }
        var arguments = ["-copyts"] + (turnsExplicitly ? ["-noautorotate"] : [])
        var filters: [String] = []
        if allowHardwareDecoding, supportsHardwareDecoding(probe: probe, fieldOrder: fieldOrder) {
            arguments += ["-xerror", "-hwaccel", "videotoolbox"]
            filters.append("format=\(probe.source.color.pixelFormat)")
        }
        let cleaningEnabled = handling.denoise != .off || handling.deblock || handling.deband
        if let fieldOrder { filters.append("bwdif=mode=send_frame:parity=\(fieldOrder.rawValue):deint=all") }
        let map = "0:v:\(probe.source.streamOrdinal)"
        var frameLimit: [String] = []
        if let timeline = probe.source.timeline {
            // Rebuild a constant rate on one grid counted from the first
            // frame. Each chunk starts decoding at the source frame its first
            // output frame shows, which may lie far back in a still passage,
            // so splitting never changes a frame.
            if chunk.firstFrame > 0 {
                let cleanupPreroll = handling.denoise == .off && !handling.deblock && !handling.deband ? 0 : Self.videoCleanupSeekPreroll
                let seek = timeline.seekTime(beforeFrame: chunk.firstFrame) - cleanupPreroll - probe.containerStartTime
                if seek > 0 { arguments += ["-ss", decimalArgument(seek)] }
            }
            let rate = frameRateArgument(timeline.frameRate)
            let start = Double(chunk.firstFrame) / timeline.frameRate
            filters.append("setpts=PTS-\(decimalArgument(timeline.timestamps[0]))/TB")
            filters.append("fps=\(rate):start_time=\(decimalArgument(start)):round=near")
            let count = chunk.frameCount ?? max(1, timeline.frameCount - chunk.firstFrame)
            // The last picture stays up until the end of the stream.
            if chunk.frameCount == nil { filters.append("tpad=stop=-1:stop_mode=clone") }
            frameLimit = ["-frames:v", String(count)]
            arguments += ["-i", input.path, "-map", map]
        }
        var trimBounds: [String] = []
        if probe.source.timeline == nil, chunk.firstFrame > 0 {
            let windowStart = boundary(beforeFrame: chunk.firstFrame)
            // Input -ss counts from the container start, not the video start.
            let cleaningPreroll = handling.denoise == .off && !handling.deblock && !handling.deband ? Self.videoChunkSeekPreroll : Self.videoCleanupSeekPreroll
            let seek = windowStart - cleaningPreroll - probe.containerStartTime
            if seek > 0 {
                arguments += ["-ss", decimalArgument(seek)]
            }
            trimBounds.append("start=\(decimalArgument(windowStart))")
        }
        if probe.source.timeline == nil {
            arguments += ["-i", input.path, "-map", map]
            if let frameCount = chunk.frameCount {
                trimBounds.append("end=\(decimalArgument(boundary(beforeFrame: chunk.firstFrame + frameCount)))")
            }
        }
        let trimFilter = trimBounds.isEmpty ? nil : "trim=" + trimBounds.joined(separator: ":")
        if !cleaningEnabled, let trimFilter { filters.append(trimFilter) }
        if cleaningEnabled {
            // Filters operate in 10-bit YUV.  The existing colour conversion,
            // when needed, follows this chain and finally emits the 8-bit RGB
            // frames expected by the inference engine.
            filters.append("format=yuv420p10le")
            if let cleanup = VideoCleanupFilter.filter(
                height: probe.height,
                denoise: handling.denoise,
                deblock: handling.deblock,
                deband: handling.deband
            ) { filters.append(cleanup) }
        }
        if handling.keepsColor(of: probe.source.color) { filters.append(probe.source.color.tagFilter) }
        else if let color = probe.source.color.extractionFilter { filters.append(color) }
        else if cleaningEnabled { filters.append("format=gbrp") }
        if cleaningEnabled, let trimFilter { filters.append(trimFilter) }
        if turnsExplicitly, let turn = probe.source.orientation.filter { filters.append(turn) }
        return (arguments, filters, frameLimit)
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

    package static func interpolationSceneSignature(at frame: URL) throws -> InterpolationSceneSignature {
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

    package static func isInterpolationSceneCut(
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

    func processVideo(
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
        let wholeProbe = try await probe(input, ffprobe: ffprobe)
        guard wholeProbe.width > 0, wholeProbe.height > 0, Self.videoFrameRateRange.contains(wholeProbe.fps),
              wholeProbe.duration > 0, Self.videoFrameCountRange.contains(wholeProbe.frameCount),
              Self.estimatedFrameCount(duration: wholeProbe.duration, fps: wholeProbe.fps) != nil else {
            throw ProcessorError.invalidMedia("分辨率、帧率或时长无效")
        }
        if let issue = options.videoInputHandling.rejection(of: wholeProbe.source) { throw ProcessorError.invalidMedia(issue) }
        if let issue = options.videoInputHandling.keepRejection(of: wholeProbe.source.color, mode: mode, options: options) {
            throw ProcessorError.invalidOptions(issue)
        }
        let keepsColor = options.videoInputHandling.keepsColor(of: wholeProbe.source.color)
        let videoCodec: VideoCodec = keepsColor && options.videoCodec == .automatic ? .hevc10 : options.videoCodec
        let slowMotion = mode.performsInterpolation && options.interpolationSettings.isSlowMotion
        let preserveSubtitles = options.videoContainerSettings.preserveSubtitles && !slowMotion
        // With a range, everything below works on `probe` as if the source
        // held only those pictures. Only the extraction of the pictures and
        // the companion file look at the whole source.
        let window = try options.videoRange(for: input)?.window(in: wholeProbe)
        let probe = window.map {
            wholeProbe.cut(to: $0, subtitleTracks: wholeProbe.subtitleTracks.filter(Self.canCutSubtitle), attachments: wholeProbe.attachments)
        } ?? wholeProbe
        if let window, let range = options.videoRange(for: input) {
            progress(ProgressUpdate(
                fraction: 0.002,
                stage: "处理范围",
                detail: "只处理 \(range.displayString()) · 共 \(window.frameCount) 帧",
                kind: .log
            ))
            for notice in preserveSubtitles ? Self.uncutSubtitleNotices(wholeProbe.subtitleTracks) : [] {
                progress(ProgressUpdate(fraction: 0.002, stage: "字幕轨道", detail: notice, kind: .log))
            }
        }
        let outputContainer = VideoContainerPlan.selectedContainer(
            settings: options.videoContainerSettings,
            subtitles: probe.subtitleTracks,
            attachments: probe.attachments,
            slowMotion: slowMotion,
            codec: videoCodec
        )
        var subtitleTracksForMux = options.videoContainerSettings.preserveSubtitles
            ? VideoContainerPlan.mappableTracks(for: outputContainer, tracks: probe.subtitleTracks)
            : []
        var attachmentsForMux = options.videoContainerSettings.preserveSubtitles && outputContainer == .mkv
            ? probe.attachments.filter(\.isFont) : []
        var coverArtsForMux: [VideoCoverArtInfo] = options.preserveMetadata && outputContainer != .mov ? wholeProbe.coverArts : []
        for message in VideoContainerPlan.preflightMessages(
            settings: options.videoContainerSettings,
            subtitles: probe.subtitleTracks,
            attachments: probe.attachments,
            videoHasClosedCaptions: probe.videoHasClosedCaptions,
            slowMotion: slowMotion,
            codec: videoCodec
        ) {
            progress(ProgressUpdate(fraction: 0.003, stage: "字幕轨道", detail: message, kind: .log))
        }
        if !slowMotion {
            try await rehearseSubtitleMux(input, container: outputContainer, tracks: subtitleTracksForMux, attachments: attachmentsForMux, ffmpeg: ffmpeg)
        }
        let interpolationEnabled = mode.performsInterpolation
        let requestedInterpolationFPS = slowMotion ? nil : options.interpolationSettings.requestedTargetFPS
        let generationFPS = slowMotion
            ? probe.fps * Double(options.interpolationSettings.slowMotionFactor)
            : options.interpolationSettings.effectiveTargetFPS(sourceFPS: probe.fps, interpolationFactor: options.interpolationFactor)
        let generationRatio = generationFPS / probe.fps
        let rifeGenerationFactor = Int(generationRatio.rounded())
        if requestedInterpolationFPS != nil {
            let effectiveRequested = generationFPS
            guard probe.fps < effectiveRequested else {
                throw ProcessorError.invalidOptions(String(format: "来源帧率 %.3f FPS 已不低于目标 %.3f FPS，无需补帧", probe.fps, effectiveRequested))
            }
            if options.interpolationSettings.engine == .rife,
               !options.interpolationSettings.supportsRIFETarget(sourceFPS: probe.fps, interpolationFactor: options.interpolationFactor) {
                throw ProcessorError.invalidOptions("RIFE 仅支持来源帧率的 2x 或 4x，请改用系统引擎")
            }
        }

        let interpolationSuffix: String = {
            if options.interpolationSettings.engine == .rife,
               !slowMotion,
               options.interpolationSettings.requestedTargetFPS != nil {
                return "RIFE-\(rifeGenerationFactor)xFPS"
            }
            return options.interpolationOutputSuffix
        }()
        let targetFPS = interpolationEnabled && !slowMotion ? generationFPS : probe.fps
        let processingDate = Date()
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory, options: options)
        let nameScale = mode.performsUpscale ? options.scale : 1
        let outputBase = outputBaseName(
            for: input,
            mode: mode,
            options: options,
            width: probe.width * nameScale,
            height: probe.height * nameScale,
            fps: targetFPS,
            date: processingDate,
            interpolationSuffix: interpolationSuffix
        ) + options.outputNaming.suffix
        let output = uniqueOutputURL(directory: outputDirectory, baseName: options.outputNaming.isTemplateEnabled ? OutputNaming.sanitize(outputBase) : outputBase, extension: outputContainer.fileExtension)

        let fieldOrder = options.videoInputHandling.deinterlace == .automatic
            ? try await detectedFieldOrder(input, probe: wholeProbe, ffmpeg: ffmpeg) : nil
        for conversion in probe.source.conversionSummaries(fieldOrder: fieldOrder, handling: options.videoInputHandling) {
            progress(ProgressUpdate(fraction: 0.005, stage: "素材转换", detail: conversion, kind: .log))
        }

        let route = VideoFrameRoute.choose(mode: mode, options: options, tools: tools, color: wholeProbe.source.color)
        let upscaler: VideoCoreMLStream?
        if case .coreML(let model) = route {
            upscaler = try VideoCoreMLStream(probe: probe, model: model, options: options, interpolates: interpolationEnabled)
        } else { upscaler = nil }
        let outputScale = mode.performsUpscale ? options.scale : 1
        let direct = route.isDirect && interpolationEnabled
            ? try DirectInterpolationPipeline(width: probe.width * outputScale, height: probe.height * outputScale,
                dynamicRange: keepsColor ? wholeProbe.source.color.dynamicRange : .sdr, upscaler: upscaler) : nil
        let plan = try makeChunkPlan(probe: probe, mode: mode, options: options, outputDirectory: outputDirectory, streaming: route.isDirect)
        let segmentResumeEnabled = options.resumeVideoSegments && plan.chunkCount > 1
        progress(ProgressUpdate(
            fraction: 0.01,
            stage: "分析视频",
            detail: String(format: "%dx%d · %.3f FPS · %.1f 秒 · %d 个分段", probe.width, probe.height, probe.fps, probe.duration, plan.chunkCount)
        ))
        if case .pictures(let reason?) = route {
            progress(ProgressUpdate(fraction: 0.014, stage: "分段图片模式", detail: reason, kind: .log))
        }
        progress(ProgressUpdate(
            fraction: 0.015,
            stage: "临时空间保护",
            detail: route.isDirect ? "视频直连，临时画面只在内存中传递"
                : String(format: "每段最多约 %.1f GB，完成一段即清理临时图片", plan.estimatedChunkGB),
            kind: .log
        ))
        if options.videoCodec == .prores422 || options.videoCodec == .prores422HQ,
           let estimateBytes = VideoOutputEstimate.bytes(codec: options.videoCodec, width: probe.width * (mode.performsUpscale ? options.scale : 1), height: probe.height * (mode.performsUpscale ? options.scale : 1), fps: targetFPS, duration: probe.duration) {
            let estimate = Double(estimateBytes) / 1_000_000_000
            let available = Double(availableSpace(at: outputDirectory))
            progress(ProgressUpdate(fraction: 0.016, stage: "成品空间预检", detail: String(format: "预计成品约 %.1f GB，可用空间约 %.1f GB", estimate, available / 1_000_000_000), kind: .log))
            if Double(estimateBytes) > available {
                throw ProcessorError.insufficientSpace(requiredGB: estimate, availableGB: available / 1_000_000_000)
            }
        }

        // Keep the encoder probe in the same recorded work directory as the
        // rest of the job. A forced exit before encoder selection must be
        // cleaned by the normal recovery sweep instead of leaking /tmp data.
        let initialWorkRoot = outputDirectory.appendingPathComponent(".jgv-video-\(UUID().uuidString)", isDirectory: true)
        try checkpointWorkingDirectory(
            initialWorkRoot,
            input: input,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: initialWorkRoot, withIntermediateDirectories: true)
        var checkpoint: VideoSegmentCheckpoint?
        var workRoot = initialWorkRoot
        var segmentLock: AdvisoryFileLock?
        var retainCheckpoint = false
        var cleanupRoot = initialWorkRoot
        defer {
            if retainCheckpoint, let checkpoint, checkpoint.completedCount > 0 {
                try? FileManager.default.removeItem(at: workRoot.appendingPathComponent("chunk", isDirectory: true))
                try? FileManager.default.removeItem(at: workRoot.appendingPathComponent("final.\(outputContainer.fileExtension)"))
            } else {
                try? FileManager.default.removeItem(at: cleanupRoot)
            }
            if cleanupRoot.standardizedFileURL != initialWorkRoot.standardizedFileURL {
                try? FileManager.default.removeItem(at: initialWorkRoot)
            }
            segmentLock?.release()
        }
        if options.resumeVideoSegments {
            // The lock tells other runs that this directory is in use. The
            // input marker lets the next --resume run recognize and remove it
            // when this one is killed while it still tries out encoders.
            segmentLock = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: initialWorkRoot), blocking: true)
            try VideoSegmentCheckpointStore.writeInput(input, in: initialWorkRoot)
        }
        if options.preserveMetadata, outputContainer == .mov, !wholeProbe.coverArts.isEmpty {
            progress(ProgressUpdate(fraction: 0.018, stage: "封面图", detail: "MOV 无法携带原有封面图，已略过", kind: .log))
        }
        // Only x265 writes what an HDR10 file says about its mastering display.
        let hdr10Parameters = keepsColor && wholeProbe.source.color.dynamicRange == .pq
            ? try await hdr10Parameters(of: input, streamOrdinal: wholeProbe.source.streamOrdinal, ffprobe: ffprobe) : nil
        let encoder = try await selectEncoder(
            ffmpeg: ffmpeg,
            width: probe.width * outputScale,
            height: probe.height * outputScale,
            workRoot: initialWorkRoot,
            requestedCodec: videoCodec,
            quality: options.videoQuality,
            selections: encoderSelections,
            fallbackHandler: encoderFallbackHandler,
            progress: progress,
            prefersSoftwareHEVC10: hdr10Parameters != nil
        )
        if hdr10Parameters != nil, encoder.backend != .hevc10Software {
            progress(ProgressUpdate(fraction: 0.019, stage: "HDR 视频", detail: "\(encoder.isProRes ? "ProRes" : "所用编码器")不保存 HDR10 的母带与最高亮度信息，成品不带", kind: .log))
        }

        let signature = options.resumeVideoSegments ? try VideoSegmentTaskSignature.make(
            input: input, mode: mode, options: options,
            plan: (plan.framesPerChunk, plan.chunkCount, plan.sourceFrameEstimate), tools: tools,
            encoderIdentifier: encoder.identifier,
            streamsCoreML: upscaler != nil,
            rangeWindow: window.map { ($0.firstFrame, $0.frameCount, $0.reachesEnd) }
        ) : nil
        if segmentResumeEnabled, let signature,
           let candidate = VideoSegmentCheckpointStore.discover(in: outputDirectory, matching: signature).first,
           let acquired = try? AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: candidate.root), blocking: false),
           let locked = try? VideoSegmentCheckpointStore.load(from: candidate.root),
           locked.formatVersion == VideoSegmentCheckpoint.currentFormatVersion, locked.signature == signature {
            workRoot = candidate.root
            cleanupRoot = workRoot
            segmentLock?.release()
            segmentLock = acquired
            checkpoint = locked
            retainCheckpoint = true
            // The adopted directory may have come from another process or a
            // previous CLI run. Register it before doing any more work so a
            // second forced exit still leaves a recoverable card.
            try checkpointWorkingDirectory(
                workRoot,
                input: input,
                handler: recoveryCheckpointHandler,
                progress: progress
            )
            try? FileManager.default.removeItem(at: initialWorkRoot)
        } else {
            if segmentResumeEnabled, let signature {
                checkpoint = VideoSegmentCheckpoint(signature: signature)
                try VideoSegmentCheckpointStore.save(checkpoint!, in: workRoot)
                retainCheckpoint = true
            }
        }
        if let signature {
            // Also after taking over earlier progress: a run that was killed
            // before its first segment leaves a directory next to it.
            VideoSegmentCheckpointStore.removeMismatched(
                in: outputDirectory,
                inputPath: input.standardizedFileURL.path,
                matching: signature,
                excluding: workRoot
            )
        }
        if !coverArtsForMux.isEmpty {
            coverArtsForMux = try await extractCoverArts(coverArtsForMux, from: input, to: workRoot, ffmpeg: ffmpeg, progress: progress)
        }
        let segmentsDirectory = workRoot.appendingPathComponent("segments", isDirectory: true)
        func segmentName(_ index: Int) -> String {
            String(format: "segment_%05d.", index) + encoder.segmentExtension
        }
        let chunkDirectory = workRoot.appendingPathComponent("chunk", isDirectory: true)
        try FileManager.default.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)
        guard VideoSegmentCheckpointStore.isDirectory(segmentsDirectory) else {
            throw ProcessorError.outputValidationFailed("续做分段目录无效，请清理旧进度后重试")
        }
        if workRoot != initialWorkRoot {
            // A hard kill bypasses the normal per-attempt defer. Only remove
            // unpublished segment files while holding the adopted job's lock.
            for name in try FileManager.default.contentsOfDirectory(atPath: segmentsDirectory.path)
                where name.hasPrefix(".segment_") && name.hasSuffix(".tmp.\(encoder.segmentExtension)") {
                try FileManager.default.removeItem(at: segmentsDirectory.appendingPathComponent(name))
            }
        }

        var segmentURLs: [URL] = []
        var totalOutputFrames = 0
        var extractedSourceFrames = 0
        var hardware = Self.supportsHardwareDecoding(probe: wholeProbe, fieldOrder: fieldOrder)
        var currentChunkIndex = 0
        var currentTemporarySegmentURL: URL?
        var currentTemporaryContextURL: URL?
        defer {
            // A retained checkpoint owns completed segments only. In
            // particular, a cancelled pipe may have written a partial MOV.
            if let currentTemporarySegmentURL { try? FileManager.default.removeItem(at: currentTemporarySegmentURL) }
            if let currentTemporaryContextURL { try? FileManager.default.removeItem(at: currentTemporaryContextURL) }
        }
        func contextURL(for chunkIndex: Int) -> URL {
            workRoot.appendingPathComponent(String(format: "context_%05d.png", chunkIndex))
        }
        var precedingInterpolationSceneSignature: InterpolationSceneSignature?
        // With repeated animation pictures removed, the context is the last
        // key picture, which may lie a few pictures before the chunk.
        var precedingAnimationKey: AnimationKeyframes.Handover?

        // Recheck every recorded segment with ffprobe before trusting it. A
        // truncated file or a record written after an interrupted rename makes
        // that segment and all later segments start over.
        if var saved = checkpoint {
            var candidates: [(record: VideoSegmentCheckpointRecord, url: URL)] = []
            for record in saved.records {
                try checkCancellation()
                guard record.index == candidates.count, record.index < plan.chunkCount,
                      Self.videoFrameCountRange.contains(record.frameCount), record.byteCount > 0,
                      record.relativePath == "segments/" + segmentName(record.index) else { break }
                if let sourceCount = record.sourceFrameCount {
                    guard Self.videoFrameCountRange.contains(sourceCount),
                          record.index == plan.chunkCount - 1 || sourceCount == plan.framesPerChunk,
                          interpolationEnabled || sourceCount == record.frameCount else { break }
                    if record.index + 1 == plan.chunkCount, probe.frameCountIsReported,
                       record.index * plan.framesPerChunk + sourceCount != probe.frameCount { break }
                } else if route.isDirect || interpolationEnabled { break }
                if interpolationEnabled {
                    guard let scene = record.trailingSceneSignature, scene.rgb.count == 32 * 32 * 3,
                          scene.histogram.count == 24 else { break }
                    if let key = record.animationKey {
                        guard options.interpolationSettings.deduplicateAnimationFrames,
                              key.runStart >= 0, key.runStart <= key.frame,
                              key.frame >= record.index * plan.framesPerChunk,
                              key.frame < (record.index + 1) * plan.framesPerChunk else { break }
                    }
                    if let contextRelativePath = record.contextRelativePath {
                        let context = contextURL(for: record.index)
                        guard direct == nil, contextRelativePath == context.lastPathComponent,
                              VideoSegmentCheckpointStore.isFile(context), let digest = record.contextSHA256,
                              digest == (try? VideoSegmentTaskSignature.fingerprint(of: context).headTailSHA256) else { break }
                    } else if record.index + 1 < plan.chunkCount, direct == nil {
                        break
                    }
                }
                guard record.encoderIdentifier == nil || record.encoderIdentifier == encoder.identifier else { break }
                let segment = workRoot.appendingPathComponent(record.relativePath)
                guard VideoSegmentCheckpointStore.isFile(segment),
                      VideoSegmentCheckpointStore.byteCount(of: segment) == record.byteCount else { break }
                candidates.append((record, segment))
            }

            // Process a few ffprobe calls concurrently. This keeps startup
            // bounded on small machines while avoiding one process launch per
            // segment in series for very long videos.
            var probeResults: [Int: (frameCount: Int, reported: Bool)] = [:]
            let expectedSize = Self.evenEncoderSize(width: probe.width * outputScale, height: probe.height * outputScale)
            let probeBatchSize = QueueExecutionPolicy.current.concurrency(4)
            var batchStart = 0
            while batchStart < candidates.count {
                let batch = candidates[batchStart ..< min(batchStart + probeBatchSize, candidates.count)]
                QueueExecutionPolicy.observe?(.probeWave, batch.count)
                await withTaskGroup(of: (Int, Int, Bool)?.self) { group in
                    for candidate in batch {
                        group.addTask {
                            // Each outstanding probe needs its own process
                            // token so pause and cancel reach every child.
                            let child = MediaProcessor(runner: self.runner.makeIndependentRunner())
                            let id = UUID()
                            guard self.registerChildProcessor(child, identifier: id) else { return nil }
                            defer { self.unregisterChildProcessor(identifier: id) }
                            guard let segmentProbe = try? await child.probe(candidate.url, ffprobe: ffprobe),
                                  segmentProbe.width == expectedSize.width, segmentProbe.height == expectedSize.height else { return nil }
                            return (candidate.record.index, segmentProbe.frameCount, segmentProbe.frameCountIsReported)
                        }
                    }
                    for await result in group {
                        if let result {
                            probeResults[result.0] = (result.1, result.2)
                        }
                    }
                }
                // A cancelled probe says nothing about the stored video.
                try checkCancellation()
                batchStart += probeBatchSize
            }

            var validCount = 0
            for candidate in candidates {
                guard let segmentProbe = probeResults[candidate.record.index],
                      !segmentProbe.reported || segmentProbe.frameCount == candidate.record.frameCount else { break }
                segmentURLs.append(candidate.url)
                totalOutputFrames += candidate.record.frameCount
                validCount += 1
            }
            try checkCancellation()
            if validCount != saved.records.count {
                try VideoSegmentCheckpointStore.removeRecordsAndFiles(after: validCount, in: workRoot, checkpoint: &saved)
            }
            // Older upscale-only checkpoints have no sourceFrameCount. There
            // is one output frame per input frame in this case.
            extractedSourceFrames = saved.records.reduce(0) { $0 + ($1.sourceFrameCount ?? $1.frameCount) }
            precedingInterpolationSceneSignature = saved.records.last?.trailingSceneSignature
            precedingAnimationKey = saved.records.last?.animationKey
            checkpoint = saved
            if validCount > 0 {
                progress(ProgressUpdate(
                    fraction: 0.02 + 0.9 * Double(validCount) / Double(plan.chunkCount),
                    stage: "接着上次的进度", detail: "已完成 \(validCount)/\(plan.chunkCount) 段"
                ))
            }
        }

        do {
            for chunkIndex in 0..<plan.chunkCount {
                currentChunkIndex = chunkIndex
                try checkCancellation()
                if chunkIndex < segmentURLs.count {
                    continue
                }
                if FileManager.default.fileExists(atPath: chunkDirectory.path) {
                    try FileManager.default.removeItem(at: chunkDirectory)
                }
                let sourceFrames = chunkDirectory.appendingPathComponent("source", isDirectory: true)
                let upscaledFrames = chunkDirectory.appendingPathComponent("upscaled", isDirectory: true)
                let resizedFrames = chunkDirectory.appendingPathComponent("resized", isDirectory: true)
                let interpolatedFrames = chunkDirectory.appendingPathComponent("interpolated", isDirectory: true)
                if !route.isDirect { try FileManager.default.createDirectory(at: sourceFrames, withIntermediateDirectories: true) }

                guard let chunk = Self.videoChunkFrameRange(
                    index: chunkIndex,
                    chunkCount: plan.chunkCount,
                    framesPerChunk: plan.framesPerChunk
                ) else {
                    throw ProcessorError.outputValidationFailed("无法建立视频分段计划")
                }
                let sourceChunk = window?.sourceChunk(for: chunk) ?? chunk
                let startTime = Double(sourceChunk.firstFrame) / probe.fps
                let endTime = sourceChunk.frameCount.map { Double(sourceChunk.firstFrame + $0) / probe.fps }
                    ?? max(startTime, wholeProbe.duration)
                let expectedSourceCount = sourceChunk.frameCount
                    ?? max(1, Int((plan.sourceFrameEstimate - Double(chunk.firstFrame)).rounded()))
                let chunkBase = 0.02 + Double(chunkIndex) / Double(plan.chunkCount) * 0.9
                let chunkSpan = 0.9 / Double(plan.chunkCount)
                progress(ProgressUpdate(
                    fraction: chunkBase,
                    stage: "提取画面 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    detail: String(format: "%.1f–%.1f 秒", startTime, endTime)
                ))

                let temporarySegmentURL = segmentsDirectory.appendingPathComponent(".segment_\(String(format: "%05d", chunkIndex))-\(UUID().uuidString).tmp.\(encoder.segmentExtension)")
                currentTemporarySegmentURL = temporarySegmentURL
                var sourceCount = 0
                var processedFrames = sourceFrames
                var processedFrameCount = 0
                var encodeResizeFilter: String?
                var pendingContextTemporary: URL?
                var pendingContextRelativePath: String?
                var chunkTrailingSceneSignature: InterpolationSceneSignature?
                var animationKey: AnimationKeyframes.Handover?
                func validateExtractedFrames(_ count: Int) throws {
                    guard count > 0 else { throw ProcessorError.noFrames }
                    if let issue = Self.videoChunkExtractionIssue(
                        chunk: sourceChunk, extractedFrameCount: count,
                        previouslyExtractedFrameCount: extractedSourceFrames,
                        reportedSourceFrameCount: probe.frameCountIsReported ? probe.frameCount : nil
                    ) {
                        throw ProcessorError.outputValidationFailed(issue)
                    }
                }
                if route.isDirect {
                    let part = DirectInterpolationPipeline.Part(
                        firstFrame: chunk.firstFrame, hasLeadingFrame: interpolationEnabled && chunkIndex > 0,
                        isLast: chunkIndex + 1 == plan.chunkCount, expectedFrameCount: expectedSourceCount
                    )
                    let lead = part.hasLeadingFrame ? 1 : 0
                    let segment = "分段 \(chunkIndex + 1)/\(plan.chunkCount)"
                    let stage = (upscaler == nil ? "系统补帧" : interpolationEnabled ? "AI 超分与系统补帧" : "AI 超分") + " · " + segment
                    let pipeScale = upscaler?.pipeScale ?? 1
                    let resize = pipeScale == outputScale ? nil : resizeFilter(from: pipeScale, to: outputScale)
                    let frameProgress = VideoStreamProgress(stage: stage, start: chunkBase, span: chunkSpan, progress: progress)
                    if let upscaler {
                        progress(ProgressUpdate(fraction: chunkBase, stage: stage,
                            detail: "Core ML 直连 · \(upscaler.modelURL.deletingPathExtension().lastPathComponent) · \(options.scale)x", kind: .log))
                    }
                    let result = try await decodeVideoChunk(
                        hardware: &hardware, partialOutput: temporarySegmentURL, directory: false,
                        fraction: chunkBase, progress: progress
                    ) { enabled in
                        let pipes = DirectPipePair(
                            ffmpeg: ffmpeg,
                            decoderArguments: Self.rawExtractionArguments(
                                input: input,
                                chunk: VideoChunkFrameRange(index: sourceChunk.index, firstFrame: sourceChunk.firstFrame - lead, frameCount: sourceChunk.frameCount.map { $0 + lead }),
                                probe: wholeProbe, fieldOrder: fieldOrder, handling: options.videoInputHandling,
                                allowHardwareDecoding: enabled, coreML: upscaler != nil
                            ),
                            encoderArguments: Self.rawEncodingArguments(
                                width: probe.width * pipeScale, height: probe.height * pipeScale, fps: targetFPS, encoder: encoder, source: probe.source,
                                keepsColor: keepsColor, hdr10Parameters: hdr10Parameters, output: temporarySegmentURL,
                                coreML: upscaler != nil, resize: resize
                            ),
                            processor: self
                        )
                        let inferProgress: @Sendable (Double) -> Void = { frames in
                            frameProgress.inferred(frames, total: expectedSourceCount + lead, interpolates: interpolationEnabled)
                        }
                        let result = try await pipes.run {
                            if let direct {
                                return try await direct.run(pipes: pipes, part: part, sourceFrameRate: probe.fps, targetFrameRate: generationFPS,
                                                            inferenceProgress: inferProgress) { completed, total in
                                    frameProgress.generated(completed, total: total, upscales: upscaler != nil)
                                }
                            }
                            guard let upscaler else { throw ProcessorError.invalidOptions("缺少视频直连超分模型") }
                            return try await upscaler.run(pipes: pipes, progress: inferProgress)
                        }
                        try validateExtractedFrames(result.sourceFrameCount)
                        return result
                    }
                    upscaler?.report(seconds: result.inferenceSeconds, frames: result.sourceFrameCount + lead,
                                     fraction: chunkBase + chunkSpan * 0.89, stage: stage, progress: progress)
                    if result.cutCount > 0 {
                        progress(ProgressUpdate(
                            fraction: chunkBase + chunkSpan * 0.89, stage: "系统补帧切镜保护",
                            detail: "识别 \(result.cutCount) 处硬切，生成时跳过跨镜中间帧", kind: .log
                        ))
                    }
                    sourceCount = result.sourceFrameCount
                    extractedSourceFrames += sourceCount
                    processedFrameCount = result.outputFrameCount
                    chunkTrailingSceneSignature = result.trailingSceneSignature
                } else {
                    sourceCount = try await decodeVideoChunk(
                        hardware: &hardware, partialOutput: sourceFrames, directory: true,
                        fraction: chunkBase, progress: progress
                    ) { enabled in
                        _ = try await runner.run(
                            executable: ffmpeg,
                            arguments: Self.videoChunkExtractionArguments(
                                input: input,
                                chunk: sourceChunk,
                                probe: wholeProbe,
                                fieldOrder: fieldOrder,
                                handling: options.videoInputHandling,
                                outputDirectory: sourceFrames, allowHardwareDecoding: enabled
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
                        let count = countFrames(in: sourceFrames)
                        try validateExtractedFrames(count)
                        return count
                    }
                    extractedSourceFrames += sourceCount

                    var sceneCutPairPositions: [Int] = []
                    let sceneAnalysisHadLeadingContext = precedingInterpolationSceneSignature != nil
                    if interpolationEnabled {
                        let analysis = try await interpolationSceneCutPairPositions(
                            in: sourceFrames,
                            frameCount: sourceCount,
                            leadingSignature: precedingInterpolationSceneSignature
                        )
                        sceneCutPairPositions = analysis.pairStartPositions
                        precedingInterpolationSceneSignature = analysis.trailingSignature
                        chunkTrailingSceneSignature = analysis.trailingSignature
                    }

                    processedFrames = sourceFrames
                    processedFrameCount = sourceCount
                    if mode.performsUpscale {
                        let inferenceScale = options.currentModel.inferenceScale(for: options.scale)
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
                            detail: "\(options.currentModel.title) · \(options.scale)x"
                        ))
                        try await runFaithfulUpscale(
                            tools: tools,
                            input: sourceFrames,
                            output: upscaledFrames,
                            outputIsDirectory: true,
                            options: options,
                            inferenceScale: inferenceScale,
                            start: chunkBase + chunkSpan * 0.16,
                            end: chunkBase + chunkSpan * (requiresResize ? 0.52 : (interpolationEnabled ? 0.58 : 0.78)),
                            stage: "AI 超分 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                            expectedItemCount: sourceCount,
                            inputMegapixels: Double(probe.width) * Double(probe.height) / 1_000_000,
                            longestEdge: max(probe.width, probe.height),
                            progress: progress
                        )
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

                    if interpolationEnabled {
                        let sourceFrameCount = processedFrameCount
                        let hasFollowingChunk = chunkIndex + 1 < plan.chunkCount
                        let trailingSourceFrame = hasFollowingChunk
                            ? try frame(numbered: sourceFrameCount, in: processedFrames)
                            : nil
                        let leadingContext = chunkIndex > 0 ? contextURL(for: chunkIndex - 1) : nil
                        let hasLeadingContext = leadingContext.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
                        let trailingContext = hasFollowingChunk ? contextURL(for: chunkIndex) : nil
                        let trailingContextTemporary = trailingContext.map { $0.deletingLastPathComponent().appendingPathComponent(".\($0.lastPathComponent).tmp-\(UUID().uuidString)") }
                        pendingContextTemporary = trailingContextTemporary
                    currentTemporaryContextURL = trailingContextTemporary
                        pendingContextRelativePath = trailingContext?.lastPathComponent
                        if let trailingSourceFrame, let trailingContextTemporary {
                            try stageBatchInput(from: trailingSourceFrame, to: trailingContextTemporary)
                        }
                        if options.interpolationSettings.engine == .system {
                            if let leadingContext {
                                try stageBatchInput(from: leadingContext, to: processedFrames.appendingPathComponent("00000000.png"))
                            }
                            // The context frame is the last one before this chunk, or
                            // the last key picture if repeated pictures are removed.
                            let timelineFirstFrame = hasLeadingContext ? precedingAnimationKey?.frame ?? chunk.firstFrame - 1 : chunk.firstFrame
                            var animation: AnimationKeyframes?
                            if options.interpolationSettings.deduplicateAnimationFrames {
                                let frames = (hasLeadingContext ? [timelineFirstFrame] : []) + (0..<sourceFrameCount).map { chunk.firstFrame + $0 }
                                animation = AnimationKeyframes(
                                    frames: frames,
                                    changed: try await changedPictures(in: processedFrames, count: frames.count, startNumber: hasLeadingContext ? 0 : 1, ffmpeg: ffmpeg),
                                    leadingRunStart: hasLeadingContext ? precedingAnimationKey?.runStart : nil
                                )
                                guard animation != nil else { throw ProcessorError.outputValidationFailed("无法建立动画关键画面时间轴") }
                            }
                            if let handover = animation?.handover, hasFollowingChunk, handover.frame > timelineFirstFrame, let trailingContextTemporary {
                                animationKey = handover
                                try? FileManager.default.removeItem(at: trailingContextTemporary)
                                try stageBatchInput(from: frame(numbered: handover.frame - chunk.firstFrame + 1, in: processedFrames), to: trailingContextTemporary)
                            }
                            // Up to the frame that the next chunk takes over as its
                            // own context.
                            let ownedFrameCount = (hasFollowingChunk ? animationKey?.frame ?? chunk.firstFrame + sourceFrameCount - 1 : chunk.firstFrame + sourceFrameCount) - timelineFirstFrame
                            // The last chunk ends the video at the frames that exist,
                            // whatever count the container reported.
                            let extractedTotal = chunk.firstFrame + sourceFrameCount
                            let sourceTotal = hasFollowingChunk
                                ? max(probe.frameCountIsReported ? probe.frameCount : Int((probe.duration * probe.fps).rounded()), extractedTotal + 1)
                                : extractedTotal
                            guard let timeline = InterpolationTimelinePlan(
                                sourceFrameCount: sourceTotal,
                                sourceFrameRate: probe.fps,
                                targetFrameRate: generationFPS,
                                chunkFirstFrame: timelineFirstFrame,
                                chunkFrameCount: ownedFrameCount
                            ) else {
                                throw ProcessorError.outputValidationFailed("无法建立系统补帧时间计划")
                            }
                            try FileManager.default.createDirectory(at: interpolatedFrames, withIntermediateDirectories: true)
                            let interpolationStart = mode.performsUpscale ? 0.6 : 0.22
                            progress(ProgressUpdate(
                                fraction: chunkBase + chunkSpan * interpolationStart,
                                stage: "系统补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                                detail: String(format: "%.3f → %.3f FPS", probe.fps, targetFPS)
                            ))
                            let report: (Int, Int) -> Void = { completed, total in
                                let percent = Double(completed) / Double(max(1, total))
                                progress(ProgressUpdate(
                                    fraction: chunkBase + chunkSpan * (interpolationStart + (0.8 - interpolationStart) * percent),
                                    stage: "系统补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                                    detail: "\(Int((percent * 100).rounded()))% · 已生成 \(completed)/\(total) 帧"
                                ))
                            }
                            if let animation {
                                let share = Double(animation.mergedCount) / Double(sourceFrameCount) * 100
                                progress(ProgressUpdate(
                                    fraction: chunkBase + chunkSpan * interpolationStart,
                                    stage: "动画去重复帧",
                                    detail: animation.mergedCount > 0 ? "合并 \(animation.mergedCount) 张重复画面（\(Int(share.rounded()))%）" : "未识别到连续重复画面",
                                    kind: .log
                                ))
                            }
                            // Without repeats this is the ordinary way, except when the
                            // previous chunk handed over an earlier picture.
                            let keyed = animation.flatMap { $0.mergedCount > 0 || timelineFirstFrame < chunk.firstFrame - 1 ? $0 : nil }
                            try await SystemFrameRateConversionRunner(processor: self).interpolate(
                                input: processedFrames,
                                output: interpolatedFrames,
                                sourceFrameCount: sourceFrameCount,
                                sourceFrameRate: probe.fps,
                                targetFrameRate: generationFPS,
                                chunkFirstFrame: chunk.firstFrame,
                                totalSourceFrameCount: sourceTotal,
                                hasLeadingContext: hasLeadingContext,
                                ownedFrameCount: ownedFrameCount,
                                onFrame: report,
                                protectedPairPositions: Set(sceneCutPairPositions),
                                timelineFirstFrame: timelineFirstFrame,
                                animation: keyed
                            )
                            let interpolatedCount = countFrames(in: interpolatedFrames)
                            guard interpolatedCount == timeline.outputFrameCount else {
                                throw ProcessorError.outputValidationFailed("系统补帧数量不完整：应为 \(timeline.outputFrameCount)，实际为 \(interpolatedCount)")
                            }
                            if !sceneCutPairPositions.isEmpty {
                                progress(ProgressUpdate(
                                    fraction: chunkBase + chunkSpan * 0.8,
                                    stage: "系统补帧切镜保护",
                                    detail: "识别 \(sceneCutPairPositions.count) 处硬切，生成时跳过跨镜中间帧",
                                    kind: .log
                                ))
                            }
                            precedingAnimationKey = animationKey
                            if processedFrames != sourceFrames { try? FileManager.default.removeItem(at: processedFrames) }
                            processedFrames = interpolatedFrames
                            processedFrameCount = interpolatedCount
                        } else {
                            guard let rife = tools.rife, let rifeModel = tools.rifeModel else { throw ProcessorError.missingTools("缺少 RIFE") }
                            if hasLeadingContext, let leadingContext {
                                let leadingFrame = processedFrames.appendingPathComponent("00000000.png")
                                guard !FileManager.default.fileExists(atPath: leadingFrame.path) else {
                                    throw ProcessorError.outputValidationFailed(
                                        "RIFE 分段上下文与现有帧编号冲突：\(leadingFrame.lastPathComponent)"
                                    )
                                }
                                try stageBatchInput(from: leadingContext, to: leadingFrame)
                            }
                            guard sceneAnalysisHadLeadingContext == hasLeadingContext else {
                                throw ProcessorError.outputValidationFailed("切镜分析与 RIFE 分段上下文不一致")
                            }
                            guard let framePlan = Self.interpolationChunkFramePlan(
                                sourceFrameCount: sourceFrameCount,
                                interpolationFactor: rifeGenerationFactor,
                                hasLeadingContext: hasLeadingContext,
                                hasFollowingChunk: hasFollowingChunk
                            ) else {
                                throw ProcessorError.outputValidationFailed("无法建立 RIFE 分段连续性计划")
                            }
                            try FileManager.default.createDirectory(at: interpolatedFrames, withIntermediateDirectories: true)
                            progress(ProgressUpdate(
                                fraction: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                                stage: "RIFE 补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                                detail: "\(rifeGenerationFactor)x 帧率"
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
                                arguments: Self.rifeArguments(
                                    input: processedFrames,
                                    output: interpolatedFrames,
                                    generatedFrameCount: framePlan.generatedFrameCount,
                                    model: rifeModel,
                                    width: probe.width * outputScale, height: probe.height * outputScale
                                ),
                                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                                onOutput: rifeProgressForwarder(
                                    start: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                                    end: chunkBase + chunkSpan * 0.8,
                                    stage: "RIFE 补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                                    generatedFrameCount: framePlan.generatedFrameCount,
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
                                    interpolationFactor: rifeGenerationFactor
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
                    }
                }
                let outputFrameCount = processedFrameCount
                guard outputFrameCount > 0 else { throw ProcessorError.noFrames }
                let segmentURL = segmentsDirectory.appendingPathComponent(segmentName(chunkIndex))
                if !route.isDirect {
                    progress(ProgressUpdate(
                        fraction: chunkBase + chunkSpan * 0.82,
                        stage: "编码视频 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        detail: encoder.title
                    ))
                    _ = try await runner.run(
                        executable: ffmpeg,
                        arguments: encodeArguments(
                            frames: processedFrames, fps: targetFPS, encoder: encoder, resizeFilter: encodeResizeFilter,
                            source: probe.source, output: temporarySegmentURL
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
                }
                let encodedProbe = try await self.probe(temporarySegmentURL, ffprobe: ffprobe)
                guard !encodedProbe.frameCountIsReported || encodedProbe.frameCount == outputFrameCount else {
                    throw ProcessorError.outputValidationFailed("视频分段帧数不完整：应为 \(outputFrameCount)，实际为 \(encodedProbe.frameCount)")
                }
                guard let byteCount = VideoSegmentCheckpointStore.byteCount(of: temporarySegmentURL), byteCount > 0 else {
                    throw ProcessorError.outputValidationFailed("视频分段为空：第 \(chunkIndex + 1) 段")
                }
                try DurableFileSystem.synchronize(temporarySegmentURL, level: .full)
                if FileManager.default.fileExists(atPath: segmentURL.path) { try FileManager.default.removeItem(at: segmentURL) }
                try DurableFileSystem.rename(temporarySegmentURL, to: segmentURL)
                currentTemporarySegmentURL = nil
                try DurableFileSystem.synchronizeDirectory(segmentsDirectory)
                var committedContextSHA256: String?
                if let pendingContextTemporary, let pendingContextRelativePath {
                    let committedContext = workRoot.appendingPathComponent(pendingContextRelativePath)
                    try DurableFileSystem.synchronize(pendingContextTemporary, level: .full)
                    if FileManager.default.fileExists(atPath: committedContext.path) { try FileManager.default.removeItem(at: committedContext) }
                    try DurableFileSystem.rename(pendingContextTemporary, to: committedContext)
                currentTemporaryContextURL = nil
                    try DurableFileSystem.synchronizeDirectory(workRoot)
                    committedContextSHA256 = try VideoSegmentTaskSignature.fingerprint(of: committedContext).headTailSHA256
                }
                if var saved = checkpoint {
                    try saved.append(VideoSegmentCheckpointRecord(
                        index: chunkIndex,
                        relativePath: "segments/" + segmentURL.lastPathComponent,
                        frameCount: outputFrameCount,
                        byteCount: byteCount,
                        sourceFrameCount: sourceCount,
                        contextRelativePath: pendingContextRelativePath,
                        contextSHA256: committedContextSHA256,
                        trailingSceneSignature: chunkTrailingSceneSignature,
                        encoderIdentifier: encoder.identifier,
                        animationKey: animationKey
                    ))
                    try VideoSegmentCheckpointStore.save(saved, in: workRoot)
                    checkpoint = saved
                }
                totalOutputFrames += outputFrameCount
                segmentURLs.append(segmentURL)
                do {
                    if !route.isDirect { try FileManager.default.removeItem(at: chunkDirectory) }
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
        } catch let error as ProcessorError {
            if case .outputValidationFailed = error, segmentResumeEnabled, var saved = checkpoint {
                // Keep the already verified prefix. The failed chunk is the
                // only one that needs another attempt, and any stale output
                // or leading context for that chunk must not be trusted.
                try? VideoSegmentCheckpointStore.removeRecordsAndFiles(
                    after: currentChunkIndex,
                    in: workRoot,
                    checkpoint: &saved
                )
                try? FileManager.default.removeItem(
                    at: segmentsDirectory.appendingPathComponent(segmentName(currentChunkIndex))
                )
                if let currentTemporarySegmentURL {
                    try? FileManager.default.removeItem(at: currentTemporarySegmentURL)
                }
                if let currentTemporaryContextURL {
                    try? FileManager.default.removeItem(at: currentTemporaryContextURL)
                }
                try? FileManager.default.removeItem(at: contextURL(for: currentChunkIndex))
                checkpoint = saved
                retainCheckpoint = true
            } else {
                retainCheckpoint = segmentResumeEnabled && Self.shouldRetainVideoCheckpoint(for: error)
            }
            if case .outputValidationFailed = error, segmentResumeEnabled, retainCheckpoint {
                progress(ProgressUpdate(
                    fraction: 0,
                    stage: "分段校验失败",
                    detail: "第 \(currentChunkIndex + 1) 段会重做，前面已完成的分段会保留",
                    kind: .log
                ))
            }
            throw error
        } catch {
            retainCheckpoint = segmentResumeEnabled && Self.shouldRetainVideoCheckpoint(for: error)
            throw error
        }
        do {
            try checkCancellation()
            let outputDuration = Double(totalOutputFrames) / targetFPS
            let preserveOutputMetadata = options.preserveMetadata
            let outputTimecode: String? = {
                guard preserveOutputMetadata, !slowMotion, let sourceTimecode = probe.source.timecode else { return nil }
                let frameOffset = window?.firstFrame ?? 0
                return VideoTimecode.convert(sourceTimecode, sourceFPS: probe.fps, targetFPS: targetFPS, frameOffset: frameOffset)
            }()
            if preserveOutputMetadata, probe.source.timecode != nil, slowMotion {
                progress(ProgressUpdate(fraction: 0.91, stage: "时间码", detail: "慢动作不写入原片时间码", kind: .log))
            } else if preserveOutputMetadata, !slowMotion, probe.source.timecode != nil, outputTimecode == nil {
                progress(ProgressUpdate(fraction: 0.91, stage: "时间码", detail: "原片时间码无法按当前帧率换算，成品不写入", kind: .log))
            }
            // Slow motion keeps no sound, subtitles or chapters to cut.
            var companion: VideoRangeCompanion?
            if let window, !slowMotion {
                companion = try await makeVideoRangeCompanion(
                    input: input,
                    probe: wholeProbe,
                    window: window,
                    duration: Double(extractedSourceFrames) / probe.fps,
                    subtitleTracks: subtitleTracksForMux,
                    attachments: attachmentsForMux,
                    keepsChapters: preserveOutputMetadata,
                    workRoot: workRoot,
                    ffmpeg: ffmpeg,
                    ffprobe: ffprobe,
                    progress: progress
                )
                subtitleTracksForMux = companion?.probe.subtitleTracks ?? []
                attachmentsForMux = companion?.probe.attachments ?? []
            }
            let needsMux = outputContainer == .mkv || (!slowMotion && probe.hasAudio) || preserveOutputMetadata || !coverArtsForMux.isEmpty || (preserveSubtitles && (!subtitleTracksForMux.isEmpty || !attachmentsForMux.isEmpty))
            let videoStartOffset = Self.muxVideoStartOffset(for: probe, preservesSubtitles: preserveSubtitles && !subtitleTracksForMux.isEmpty)
            let finalTemporary = workRoot.appendingPathComponent("final.\(outputContainer.fileExtension)")
            let audioPlan = slowMotion ? [] : Self.audioMuxPlan(for: probe, bitrate: options.videoQuality.audioBitrate, container: outputContainer, videoCodec: options.videoCodec)
            let muxStage = slowMotion && probe.hasAudio ? "移除原声并保留媒体信息" : (probe.hasAudio ? "合并原始音轨" : "保留媒体信息")
            let muxDetail: String
            if slowMotion && probe.hasAudio {
                muxDetail = "慢动作不拉长原声，成品不带音轨"
            } else if probe.hasAudio {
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
                            rangeCompanion: companion?.url,
                            outputDuration: outputDuration,
                            videoStartOffset: videoStartOffset,
                            audioPlan: audioPlan,
                            preserveMetadata: preserveOutputMetadata,
                            preserveChapters: !slowMotion && (window == nil || companion != nil),
                            preserveSubtitles: preserveSubtitles,
                            outputContainer: outputContainer,
                            outputFrameRate: targetFPS,
                            videoCodec: options.videoCodec,
                            subtitleTracks: subtitleTracksForMux,
                            attachments: attachmentsForMux,
                            coverArts: coverArtsForMux,
                            coverInput: 1,
                            timecode: outputTimecode,
                            clearTimecode: slowMotion,
                            includeAudio: !slowMotion && probe.hasAudio,
                            output: finalTemporary
                        ),
                        maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                        onOutput: ffmpegProgressForwarder(
                            start: 0.965,
                            end: 0.98,
                            stage: muxStage,
                            expectedDuration: outputDuration + videoStartOffset,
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
                            rangeCompanion: companion?.url,
                            outputDuration: outputDuration,
                            videoStartOffset: videoStartOffset,
                            audioPlan: audioPlan,
                            preserveMetadata: preserveOutputMetadata,
                            preserveChapters: !slowMotion && (window == nil || companion != nil),
                            preserveSubtitles: preserveSubtitles,
                            outputContainer: outputContainer,
                            outputFrameRate: targetFPS,
                            videoCodec: options.videoCodec,
                            subtitleTracks: subtitleTracksForMux,
                            attachments: attachmentsForMux,
                            coverArts: coverArtsForMux,
                            coverInput: 1,
                            timecode: outputTimecode,
                            clearTimecode: slowMotion,
                            includeAudio: !slowMotion && probe.hasAudio,
                            output: finalTemporary
                        ),
                        currentDirectory: segmentsDirectory,
                        maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                        onOutput: ffmpegProgressForwarder(
                            start: 0.93,
                            end: 0.98,
                            stage: combinedStage,
                            expectedDuration: outputDuration + videoStartOffset,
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
            do {
                try await validateVideoOutput(
                    finalTemporary,
                    input: companion?.url ?? input,
                    inputProbe: companion?.probe ?? probe,
                    expectedScale: outputScale,
                    expectedFPS: targetFPS,
                    expectedFrameCount: totalOutputFrames,
                    slowMotionFactor: slowMotion ? options.interpolationSettings.slowMotionFactor : 1,
                    outputContainer: outputContainer,
                    expectedSubtitleTracks: preserveSubtitles ? subtitleTracksForMux : [],
                    expectedChapterCount: preserveOutputMetadata && !slowMotion ? (companion?.probe ?? probe).chapterCount : 0,
                    expectedAttachmentCount: outputContainer == .mkv ? attachmentsForMux.count : 0,
                    expectedCoverCount: outputContainer == .mov ? 0 : coverArtsForMux.count,
                    expectedVideoCodec: videoCodec,
                    keepsColor: keepsColor,
                    expectedTimecode: outputTimecode,
                    preservesSubtitles: preserveSubtitles,
                    expectedVideoDuration: slowMotion || window != nil ? outputDuration : (probe.hasAudio ? probe.duration : outputDuration),
                    rangePictures: window.map {
                        VideoRangePictures(
                            source: input,
                            seek: rangeStartTime($0, in: wholeProbe) - wholeProbe.containerStartTime,
                            start: Double($0.firstFrame) / wholeProbe.fps
                        )
                    },
                    ffmpeg: ffmpeg,
                    ffprobe: ffprobe
                )
            } catch let error as ProcessorError {
                retainCheckpoint = segmentResumeEnabled && Self.shouldRetainVideoCheckpoint(for: error)
                throw error
            } catch {
                retainCheckpoint = segmentResumeEnabled && Self.shouldRetainVideoCheckpoint(for: error)
                throw error
            }
            let committedOutput = try commitValidatedOutput(
                stagedOutput: finalTemporary,
                preferredDestination: output,
                input: input,
                recoveryCheckpointHandler: recoveryCheckpointHandler
            )
            retainCheckpoint = false
            applyPreservedFileDates(output: committedOutput, input: input, options: options, progress: progress)
            progress(ProgressUpdate(
                fraction: 1,
                stage: "已完成",
                detail: committedOutput.path,
                kind: .completedFile,
                input: input
            ))
            return committedOutput
        } catch {
            retainCheckpoint = segmentResumeEnabled && Self.shouldRetainVideoCheckpoint(for: error)
            if segmentResumeEnabled, !retainCheckpoint {
                progress(ProgressUpdate(
                    fraction: 0,
                    stage: "续做进度已清理",
                    detail: "成品没有通过验收。请重新运行任务，程序会从头重做分段",
                    kind: .log
                ))
            }
            throw error
        }
    }

    /// Writes each cover picture to its own file. A cover that cannot be read
    /// is left out and reported; it is not worth the whole video.
    private func extractCoverArts(
        _ covers: [VideoCoverArtInfo], from input: URL, to directory: URL, ffmpeg: URL,
        progress: @escaping ProgressHandler
    ) async throws -> [VideoCoverArtInfo] {
        var extracted: [VideoCoverArtInfo] = []
        for (index, cover) in covers.enumerated() {
            // The name in the source file is not ours to build a path from.
            let path = directory.appendingPathComponent("cover-\(index).\(cover.fileExtension)")
            let arguments = cover.isAttachment
                ? ["-hide_banner", "-loglevel", "error", "-y", "-dump_attachment:\(cover.streamIndex)", path.path, "-i", input.path]
                : ["-hide_banner", "-loglevel", "error", "-y", "-i", input.path, "-map", "0:\(cover.streamIndex)", "-frames:v", "1", "-c", "copy", "-f", "image2", "-update", "1", path.path]
            do {
                _ = try await runner.run(executable: ffmpeg, arguments: arguments, maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes)
            } catch ProcessorError.processFailed {}
            guard let size = try? path.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else {
                progress(ProgressUpdate(fraction: 0.004, stage: "封面图", detail: "第 \(index + 1) 张封面图无法读取，已略过", kind: .log))
                continue
            }
            var updated = cover
            updated.sourceURL = path
            extracted.append(updated)
        }
        return extracted
    }

    /// rife-ncnn-vulkan prints no percentages and, without `-v`, nothing per
    /// frame. `-v` adds one "<inputs> <t> -> <output> done" line per
    /// generated frame, the only signal of how far a chunk has come.
    package static func rifeArguments(
        input: URL,
        output: URL,
        generatedFrameCount: Int,
        model: URL,
        width: Int = 0, height: Int = 0,
        profile: EnginePerformanceProfile = .current
    ) -> [String] {
        [
            "-i", input.path,
            "-o", output.path,
            "-n", String(generatedFrameCount),
            "-m", model.path,
            "-j", profile.rifeJobs(width: width, height: height),
            "-g", "0",
            "-f", "%08d.png",
            "-v",
        ] + (EnginePerformanceProfile.usesUHD(width: width, height: height) ? ["-u"] : [])
    }

    /// Counts RIFE's per-frame "done" lines against the frames this chunk
    /// generates. Any other line, including a percentage, is passed on as
    /// it is, so test engines that print a marker still show it.
    package func rifeProgressForwarder(
        start: Double,
        end: Double,
        stage: String,
        generatedFrameCount: Int,
        progress: @escaping ProgressHandler
    ) -> @Sendable (String) -> Void {
        let tracker = RIFEFrameProgress(expectedFrameCount: generatedFrameCount)
        return { text in
            for lineSlice in text.split(whereSeparator: { $0.isNewline }) {
                let line = String(lineSlice)
                if line.contains("dlopen failed dlopen(libvulkan.1.dylib") { continue }
                if line.hasSuffix(" done"), line.contains(" -> ") {
                    guard let (percent, completed) = tracker.frameDone() else { continue }
                    progress(ProgressUpdate(
                        fraction: start + (end - start) * percent / 100,
                        stage: stage,
                        detail: String(format: "%.0f%% · 已生成 %d/%d 帧", percent, completed, generatedFrameCount)
                    ))
                } else if let reported = Self.lastPercent(in: line) {
                    guard let percent = tracker.reported(percent: reported) else { continue }
                    progress(ProgressUpdate(fraction: start + (end - start) * percent / 100, stage: stage, detail: line))
                } else if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    progress(ProgressUpdate(fraction: start, stage: stage, detail: line, kind: .log))
                }
            }
        }
    }

    /// FFmpeg shifts every input so its container start becomes zero. The
    /// rebuilt video starts at zero, so a source whose first video frame
    /// comes after its first audio sample (MPEG-TS/AVCHD, many MKV files)
    /// must have its video delayed by that gap, or the copied audio plays
    /// late by exactly that much.
    public static func muxVideoStartOffset(for probe: MediaProbe, preservesSubtitles: Bool = true) -> Double {
        guard probe.hasAudio || (preservesSubtitles && !probe.subtitleTracks.isEmpty) else { return 0 }
        let offset = probe.videoStartTime - probe.containerStartTime
        return offset.isFinite && offset > 0.0005 ? offset : 0
    }

    /// Writes only the file header with the streams that will be kept, so a
    /// track the container refuses is reported before hours of upscaling and
    /// not after them. Takes about 0.1 s whatever the length of the video.
    func rehearseSubtitleMux(
        _ input: URL,
        container: VideoOutputContainer,
        tracks: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        ffmpeg: URL
    ) async throws {
        func attempt(_ tracks: [VideoSubtitleTrack], _ attachments: [VideoAttachmentInfo]) async throws -> String? {
            do {
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", input.path]
                        + VideoContainerPlan.muxArguments(container: container, tracks: tracks, attachments: attachments, input: 0)
                        + ["-t", "0", "-f", container == .mkv ? "matroska" : "mp4", "/dev/null"],
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
                )
                return nil
            } catch is CancellationError {
                throw CancellationError()
            } catch ProcessorError.cancelled {
                throw ProcessorError.cancelled
            } catch {
                return error.localizedDescription
            }
        }
        guard !tracks.isEmpty || !attachments.isEmpty,
              var reason = try await attempt(tracks, attachments) else { return }
        var refused = "字幕或字体附件"
        for track in tracks {
            if let detail = try await attempt([track], []) { refused = "\(track.displayName)的字幕（\(track.codec)）"; reason = detail; break }
        }
        let name = container == .mkv ? "MKV" : "MP4"
        throw ProcessorError.invalidMedia("\(refused)无法写入 \(name)，处理没有开始。请换一种输出容器，或关闭“保留字幕”后再试。\n\(reason)")
    }

    /// `rangeCompanion` holds the sound, subtitles, fonts and chapters when
    /// only a part of the video was processed; the labels of the file itself
    /// still come from the original.
    package func videoMuxArguments(
        videoInputArguments: [String],
        originalInput: URL,
        rangeCompanion: URL? = nil,
        outputDuration: Double,
        videoStartOffset: Double = 0,
        audioPlan: [AudioMuxItem],
        preserveMetadata: Bool,
        preserveChapters: Bool = true,
        preserveSubtitles: Bool = true,
        outputContainer: VideoOutputContainer = .mp4,
        outputFrameRate: Double? = nil,
        videoCodec: VideoCodec = .automatic,
        subtitleTracks: [VideoSubtitleTrack] = [],
        attachments: [VideoAttachmentInfo] = [],
        coverArts: [VideoCoverArtInfo] = [],
        coverInput: Int? = nil,
        timecode: String? = nil,
        clearTimecode: Bool = false,
        includeAudio: Bool = true,
        output: URL
    ) -> [String] {
        let offset = videoStartOffset.isFinite && videoStartOffset > 0 ? videoStartOffset : 0
        var arguments = [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
        ]
        if offset > 0 {
            arguments += ["-itsoffset", formatDecimal(offset)]
        }
        arguments += videoInputArguments + ["-i", originalInput.path]
        if let rangeCompanion { arguments += ["-i", rangeCompanion.path] }
        let streams = rangeCompanion == nil ? 1 : 2
        // `streams` is the index of the original or range-companion input.
        // Cover files are appended after that input, so their first index is
        // one higher.
        let coverInputBase = streams + 1
        if outputContainer == .mp4 || outputContainer == .mov {
            for cover in coverArts {
                if let sourceURL = cover.sourceURL { arguments += ["-i", sourceURL.path] }
            }
        }
        arguments += ["-map", "0:v:0"]
        if includeAudio { arguments += ["-map", "\(streams):a?"] }
        arguments += [
            "-c:v", "copy",
            // -t counts from the output start, so the delayed video keeps
            // every frame.
            "-t", formatDecimal(offset + outputDuration),
        ]
        if outputContainer == .mkv, let outputFrameRate, outputFrameRate.isFinite, outputFrameRate > 0 {
            arguments += ["-r", Self.frameRateArgument(outputFrameRate)]
        }
        if outputContainer == .mp4 { arguments += ["-movflags", "+faststart"] }
        if outputContainer == .mov { arguments += ["-avoid_negative_ts", "disabled"] }
        for (index, item) in audioPlan.enumerated() {
            let outputAudioCodec = (videoCodec == .prores422 || videoCodec == .prores422HQ) && !item.copiesSource ? "pcm_s24le" : (item.copiesSource ? "copy" : item.outputCodec)
            arguments += ["-c:a:\(index)", outputAudioCodec]
            if !item.copiesSource && outputAudioCodec != "pcm_s24le" {
                arguments += ["-b:a:\(index)", item.bitrate]
            }
        }
        if preserveSubtitles || !coverArts.isEmpty {
            arguments += VideoContainerPlan.muxArguments(container: outputContainer, tracks: preserveSubtitles ? subtitleTracks : [], attachments: preserveSubtitles ? attachments : [], input: streams, coverArts: coverArts, coverInput: coverArts.contains(where: { $0.sourceURL != nil }) ? coverInputBase : coverInput)
        }
        if preserveMetadata {
            arguments += ["-map_metadata", "1", "-map_chapters", preserveChapters ? String(streams) : "-1"]
            if let timecode {
                arguments += ["-metadata:s:v:0", "timecode=\(timecode)"]
                if outputContainer == .mkv { arguments += ["-metadata", "timecode=\(timecode)"] }
            } else if clearTimecode {
                arguments += ["-metadata:s:v:0", "timecode=", "-metadata", "timecode="]
            }
        } else {
            arguments += ["-map_chapters", "-1"]
        }
        arguments.append(output.path)
        return arguments
    }

    package struct ChunkPlan {
        package let framesPerChunk: Int
        package let chunkCount: Int
        package let sourceFrameEstimate: Double
        package let estimatedChunkGB: Double
    }

    package func makeChunkPlan(
        probe: MediaProbe,
        mode: TaskMode,
        options: ProcessingOptions,
        outputDirectory: URL,
        streaming: Bool = false
    ) throws -> ChunkPlan {
        let basePixels = Double(probe.width) * Double(probe.height)
        let inferenceScale = options.currentModel.inferenceScale(for: options.scale)
        let upscaleMultiplier = mode.performsUpscale ? Double(options.scale * options.scale) : 1
        let inferenceMultiplier = mode.performsUpscale ? Double(inferenceScale * inferenceScale) : 1
        let interpolationEnabled = mode.performsInterpolation
        let interpolationMultiplier: Double
        if interpolationEnabled {
            let generatedFPS = options.interpolationSettings.isSlowMotion
                ? probe.fps * Double(options.interpolationSettings.slowMotionFactor)
                : options.interpolationSettings.effectiveTargetFPS(sourceFPS: probe.fps, interpolationFactor: options.interpolationFactor)
            interpolationMultiplier = max(1, generatedFPS / probe.fps)
        } else {
            interpolationMultiplier = 1
        }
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
        if interpolationEnabled { bytesPerSourceFrame += enhancedBytes * interpolationMultiplier }

        let requestedBudget = max(1, options.chunkStorageLimitGB) * 1_000_000_000
        let availableBytes = availableSpace(at: outputDirectory)
        let safeBudget = min(requestedBudget, Double(availableBytes) * 0.65)
        let minimumFrames = 8
        // Keep the old frame boundaries (including --chunk-gb and resume).
        // A stream needs space for the encoded segment, not eight sets of PNGs.
        let minimumRequired = streaming ? VideoOutputEstimate.bitsPerSecond(
            codec: options.videoCodec, width: probe.width * (mode.performsUpscale ? options.scale : 1),
            height: probe.height * (mode.performsUpscale ? options.scale : 1), fps: probe.fps * interpolationMultiplier
        ) / 8 * min(probe.duration, Double(minimumFrames) / probe.fps) : bytesPerSourceFrame * Double(minimumFrames)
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
        // The storage budget alone sets the length. A quarter-second floor,
        // left over from the earlier time-based chunking, only ever changed
        // the result when the budget allowed fewer frames than that, and then
        // raised the chunk past both the budget and the free-space check
        // above (frame-exact chunks need no minimum duration).
        let sourceFrameEstimate = Self.videoSourceFrameEstimate(for: probe)
        let chunkCount = Self.videoChunkCount(
            sourceFrameEstimate: sourceFrameEstimate,
            framesPerChunk: framesPerChunk
        )
        let estimateGB = bytesPerSourceFrame * Double(framesPerChunk) / 1_000_000_000
        return ChunkPlan(
            framesPerChunk: framesPerChunk,
            chunkCount: chunkCount,
            sourceFrameEstimate: sourceFrameEstimate,
            estimatedChunkGB: estimateGB
        )
    }

    package func interpolationSceneCutPairPositions(
        in directory: URL,
        frameCount: Int,
        leadingSignature: InterpolationSceneSignature?
    ) async throws -> (pairStartPositions: [Int], trailingSignature: InterpolationSceneSignature) {
        guard frameCount > 0 else { throw ProcessorError.noFrames }
        let workers = QueueExecutionPolicy.current.concurrency(min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        var previous = leadingSignature
        var cuts: [Int] = []
        // One small wave at a time also bounds retained 32x32 signatures.
        for first in stride(from: 0, to: frameCount, by: workers) {
            try checkCancellation()
            QueueExecutionPolicy.observe?(.sceneWave, min(workers, frameCount - first))
            try await withThrowingTaskGroup(of: (Int, InterpolationSceneSignature).self) { group in
                for index in first..<min(first + workers, frameCount) {
                    group.addTask { [self] in
                        try checkCancellation()
                        let url = try frame(numbered: index + 1, in: directory)
                        return try autoreleasepool { (index, try Self.interpolationSceneSignature(at: url)) }
                    }
                }
                var wave: [(Int, InterpolationSceneSignature)] = []
                for try await result in group { wave.append(result) }
                for (index, signature) in wave.sorted(by: { $0.0 < $1.0 }) {
                    if let previous, Self.isInterpolationSceneCut(previous, signature) {
                        cuts.append(leadingSignature == nil ? index - 1 : index)
                    }
                    previous = signature
                }
            }
        }
        guard let previous else { throw ProcessorError.noFrames }
        return (cuts, previous)
    }

    /// Positions of the pictures that differ from the one shown before them,
    /// judged on 8×8 blocks so that coding noise does not count as a change.
    /// The limits are strict: a slow pan, a fade or a small moving mouth must
    /// not be taken for a repeat.
    private func changedPictures(in directory: URL, count: Int, startNumber: Int, ffmpeg: URL) async throws -> Set<Int> {
        let markers = directory.deletingLastPathComponent().appendingPathComponent(".changed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: markers) }
        // One tiny file per picture that is kept, named after its position.
        _ = try await runner.run(
            executable: ffmpeg,
            arguments: [
                "-hide_banner", "-loglevel", "warning", "-nostats", "-y",
                "-start_number", String(startNumber), "-i", Self.frameSequencePattern(in: directory),
                "-vf", "mpdecimate=hi=128:lo=64:frac=0.1,scale=16:16",
                "-fps_mode", "passthrough", "-frame_pts", "1",
                markers.appendingPathComponent("%d.png").path,
            ],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
        let kept = Set(try FileManager.default.contentsOfDirectory(at: markers, includingPropertiesForKeys: nil)
            .compactMap { Int($0.deletingPathExtension().lastPathComponent) })
        guard kept.contains(0), kept.allSatisfy({ (0..<count).contains($0) }) else {
            throw ProcessorError.outputValidationFailed("重复画面分析结果异常：\(kept.count) 张，共 \(count) 张")
        }
        return kept
    }

    func replaceInterpolationFramesAtSceneCuts(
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

    func countFrames(in directory: URL) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        return names.reduce(into: 0) { count, name in
            if name.hasSuffix(".png") { count += 1 }
        }
    }

    func frame(numbered index: Int, in directory: URL) throws -> URL {
        let frame = directory.appendingPathComponent(String(format: "%08d.png", index))
        guard FileManager.default.fileExists(atPath: frame.path) else {
            throw ProcessorError.outputValidationFailed(
                "系统补帧关键画面缺失：\(frame.lastPathComponent)"
            )
        }
        return frame
    }

    func removeTrailingFrames(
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
}
