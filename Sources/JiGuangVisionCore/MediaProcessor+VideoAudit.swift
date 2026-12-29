import CoreGraphics
import Foundation
import ImageIO

private final class CSVTimeAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let packetTimesOnly: Bool
    private var values: [Double] = []
    private var textLines: [String] = []
    var lines: [String] { lock.withLock { textLines } }

    init(packetTimesOnly: Bool = false) { self.packetTimesOnly = packetTimesOnly }

    func append(_ text: String) {
        lock.lock(); defer { lock.unlock() }
        for line in text.split(whereSeparator: \.isNewline) {
            let clean = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if packetTimesOnly {
                if let value = Double(clean), value.isFinite { values.append(value) }
            } else { textLines.append(clean) }
        }
    }

    func sortedPacketTimes() -> [Double] {
        lock.withLock {
            values.sort()
            return values
        }
    }
}

// Checks a finished video against its source: size, timing, audio, black frames and freezes.
extension MediaProcessor {
    /// Audits an already-produced video without modifying it. Used by the CLI,
    /// regression fixtures, and support workflows to reproduce output validation.
    public func auditVideoOutput(
        input: URL,
        output: URL,
        expectedScale: Int,
        expectedFPS: Double,
        expectedFrameCount: Int? = nil,
        geometry settings: VideoGeometry = .init()
    ) async throws {
        guard (1...4).contains(expectedScale) else {
            throw ProcessorError.invalidOptions("视频验收倍率必须在 1–4 之间")
        }
        guard expectedFPS.isFinite, Self.videoFrameRateRange.contains(expectedFPS) else {
            throw ProcessorError.invalidOptions("视频验收帧率超出有效范围")
        }
        if let expectedFrameCount, !Self.videoFrameCountRange.contains(expectedFrameCount) {
            throw ProcessorError.invalidOptions("视频验收帧数必须在 1–\(Self.videoFrameCountRange.upperBound) 之间")
        }
        let tools = ToolLocator.discover()
        guard let ffmpeg = tools.ffmpeg, let ffprobe = tools.ffprobe else {
            throw ProcessorError.missingTools("缺少 FFmpeg/FFprobe")
        }
        let original = try await probe(input, ffprobe: ffprobe)
        let geometry = try await resolveVideoGeometry(input, probe: original, settings: settings, ffmpeg: ffmpeg)
        let inputProbe = original.applying(geometry)
        guard let expectedFrames = expectedFrameCount ?? Self.estimatedFrameCount(
            duration: inputProbe.duration, fps: expectedFPS
        ) else {
            throw ProcessorError.invalidOptions("视频时长与预期帧率算出的帧数超出有效范围")
        }
        try await validateVideoOutput(
            output,
            input: input,
            inputProbe: inputProbe,
            geometry: geometry,
            expectedScale: expectedScale,
            expectedFPS: expectedFPS,
            expectedFrameCount: expectedFrames,
            outputContainer: output.pathExtension.lowercased() == "mkv" ? .mkv : .mp4,
            expectedSubtitleTracks: nil,
            expectedChapterCount: nil,
            expectedAttachmentCount: nil,
            expectedTimecode: nil,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe
        )
    }

    func validateVideoOutput(
        _ output: URL,
        input: URL,
        inputProbe: MediaProbe,
        geometry: VideoGeometryPlan? = nil,
        expectedScale: Int,
        expectedFPS: Double,
        expectedFrameCount: Int,
        slowMotionFactor: Int = 1,
        outputContainer: VideoOutputContainer = .mp4,
        expectedSubtitleTracks: [VideoSubtitleTrack]? = nil,
        expectedChapterCount: Int? = nil,
        expectedAttachmentCount: Int? = nil,
        expectedCoverCount: Int? = nil,
        expectedVideoCodec: VideoCodec = .automatic,
        keepsColor: Bool = false,
        expectedTimecode: String? = nil,
        preservesSubtitles: Bool = true,
        expectedVideoDuration: Double? = nil,
        rangePictures: VideoRangePictures? = nil,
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
        guard result.source.orientation == .upright else {
            throw ProcessorError.outputValidationFailed("成品仍带有旋转标记，播放时画面会再转一次")
        }
        if let codecIssue = Self.videoCodecIssue(source: result.source, expected: expectedVideoCodec, container: outputContainer, keptColor: keepsColor ? inputProbe.source.color : nil) {
            throw ProcessorError.outputValidationFailed(codecIssue)
        }
        if let expectedTimecode {
            guard result.source.timecode == expectedTimecode else {
                throw ProcessorError.outputValidationFailed("时间码应为 \(expectedTimecode)，实际为 \(result.source.timecode ?? "无")")
            }
        }
        guard abs(result.source.pixelAspect / inputProbe.source.pixelAspect - 1) <= 0.01 else {
            throw ProcessorError.outputValidationFailed(
                "像素比例应为 \(inputProbe.source.pixelAspectWidth):\(inputProbe.source.pixelAspectHeight)，"
                    + "实际为 \(result.source.pixelAspectWidth):\(result.source.pixelAspectHeight)"
            )
        }
        let fpsTolerance = max(0.01, expectedFPS * 0.001)
        let mkvFrameAudit = outputContainer == .mkv
            ? try await auditMatroskaFrameTimeline(output, expectedFPS: expectedFPS, expectedFrameCount: expectedFrameCount, ffprobe: ffprobe)
            : nil
        guard outputContainer == .mkv || abs(result.fps - expectedFPS) <= fpsTolerance else {
            throw ProcessorError.outputValidationFailed(
                String(format: "视频帧率应为 %.3f，实际为 %.3f（时长 %.3f 秒，帧数 %d）", expectedFPS, result.fps, result.duration, result.frameCount)
            )
        }
        let slowMotion = slowMotionFactor > 1
        let expectedOutputDuration = expectedVideoDuration ?? inputProbe.duration * Double(slowMotionFactor)
        let durationTolerance = max(0.5, 2 / max(1, expectedFPS))
        guard abs(result.duration - expectedOutputDuration) <= durationTolerance else {
            throw ProcessorError.outputValidationFailed(
                String(format: "视频时长应约为 %.3f 秒，实际为 %.3f 秒", expectedOutputDuration, result.duration)
            )
        }
        if !slowMotion && result.audioStreamCount != inputProbe.audioStreamCount {
            throw ProcessorError.outputValidationFailed(
                "输入含 \(inputProbe.audioStreamCount) 条音轨，输出只有 \(result.audioStreamCount) 条"
            )
        }
        if !slowMotion, let expectedSubtitleTracks {
            if result.subtitleTracks.count != expectedSubtitleTracks.count {
                throw ProcessorError.outputValidationFailed(
                    "字幕轨数量应为 \(expectedSubtitleTracks.count)，实际为 \(result.subtitleTracks.count)"
                )
            }
            for (index, expected) in expectedSubtitleTracks.enumerated() {
                guard result.subtitleTracks.indices.contains(index) else { break }
                let actual = result.subtitleTracks[index]
                let expectedCodec = VideoContainerPlan.outputCodec(of: expected, container: outputContainer)
                if actual.codec.lowercased() != expectedCodec {
                    throw ProcessorError.outputValidationFailed("第 \(index + 1) 条字幕编码应为 \(expectedCodec)，实际为 \(actual.codec)")
                }
            }
            if !expectedSubtitleTracks.isEmpty {
                try await auditSubtitleTimings(
                    input: input,
                    output: output,
                    tracks: expectedSubtitleTracks,
                    outputDuration: expectedOutputDuration,
                    ffprobe: ffprobe
                )
            }
        }
        if let expectedChapterCount, result.chapterCount != expectedChapterCount {
            throw ProcessorError.outputValidationFailed(
                "章节数量应为 \(expectedChapterCount)，实际为 \(result.chapterCount)"
            )
        }
        if let expectedChapterCount, expectedChapterCount > 0 {
            try await auditChapterTimes(input: input, output: output, expectedCount: expectedChapterCount, ffprobe: ffprobe)
        }
        if let expectedCoverCount, result.coverArts.count != expectedCoverCount {
            throw ProcessorError.outputValidationFailed(
                "封面图数量应为 \(expectedCoverCount)，实际为 \(result.coverArts.count)"
            )
        }
        if let expectedAttachmentCount, result.attachments.count != expectedAttachmentCount {
            throw ProcessorError.outputValidationFailed(
                "字体附件数量应为 \(expectedAttachmentCount)，实际为 \(result.attachments.count)"
            )
        }
        if !slowMotion, let codecIssue = Self.audioCodecIssue(input: inputProbe, output: result, container: outputContainer, videoCodec: expectedVideoCodec) {
            throw ProcessorError.outputValidationFailed(codecIssue)
        }
        if let mkvFrameAudit, mkvFrameAudit.frameCount != expectedFrameCount {
            throw ProcessorError.outputValidationFailed(
                "MKV 视频包数量应为 \(expectedFrameCount)，实际为 \(mkvFrameAudit.frameCount)"
            )
        }
        if outputContainer != .mkv, result.frameCountIsReported && abs(result.frameCount - expectedFrameCount) > 1 {
            throw ProcessorError.outputValidationFailed(
                "视频应包含约 \(expectedFrameCount) 帧，实际编码 \(result.frameCount) 帧"
            )
        }
        if !slowMotion, let timelineIssue = Self.audioTimelineIssue(input: inputProbe, output: result) {
            throw ProcessorError.outputValidationFailed(timelineIssue)
        }
        guard result.frameCount > 0, fileSize(of: output) > 0 else {
            throw ProcessorError.outputValidationFailed("视频没有有效画面或文件为空")
        }
        let duration = min(expectedOutputDuration, result.duration)
        let windows = Self.temporalSampleStarts(duration: duration).map { start in
            TemporalSampleWindow(start: start, duration: min(3, max(0, duration - start)))
        }.filter { $0.duration > 0 }
        let outputAnalysis = try await analyzeTemporalWindows(
            in: output,
            windows: windows,
            includesLumaSamples: true,
            largeFrames: max(result.width, result.height) >= 3840,
            videoDelay: Self.muxVideoStartOffset(for: result, preservesSubtitles: preservesSubtitles),
            ffmpeg: ffmpeg
        )
        if Self.hasAlternatingBlackPattern(outputAnalysis.lumaSamples) {
            throw ProcessorError.outputValidationFailed("检测到交替黑帧，已阻止保存异常视频")
        }
        try await validateTemporalContinuity(
            input: rangePictures?.source ?? input,
            windows: windows,
            outputFreezeDurations: outputAnalysis.freezeDurations,
            largeFrames: max(geometry?.canvasWidth ?? inputProbe.width, geometry?.canvasHeight ?? inputProbe.height) >= 3840,
            timeline: inputProbe.source.timeline,
            timelineStart: rangePictures?.start ?? 0,
            videoStreamOrdinal: inputProbe.source.streamOrdinal,
            videoDelay: rangePictures?.seek ?? Self.muxVideoStartOffset(for: inputProbe, preservesSubtitles: preservesSubtitles),
            slowMotionFactor: slowMotionFactor, geometry: geometry,
            ffmpeg: ffmpeg
        )
    }

    private struct MatroskaFrameAudit {
        let frameCount: Int
    }

    private func auditSubtitleTimings(
        input: URL,
        output: URL,
        tracks: [VideoSubtitleTrack],
        outputDuration: Double,
        ffprobe: URL
    ) async throws {
        func firstPacketTime(_ file: URL, selector: String) async throws -> Double? {
            let accumulator = CSVTimeAccumulator()
            _ = try await runner.run(
                executable: ffprobe,
                // The first pictures in decoding order hold the earliest one.
                arguments: ["-v", "error", "-select_streams", selector, "-read_intervals", "%+#64", "-show_packets",
                            "-show_entries", "packet=pts_time", "-of", "csv=p=0", file.path],
                maximumCapturedOutputBytes: 4_096,
                separatesStandardError: true
            ) { accumulator.append($0) }
            return accumulator.lines.compactMap { line in
                Double(line.split(separator: ",", maxSplits: 1).first.map(String.init) ?? "")
            }.filter(\.isFinite).min()
        }
        func bounds(_ file: URL, ordinal: Int, skipEmptyPackets: Bool) async throws -> (Double, Double)? {
            let accumulator = CSVTimeAccumulator()
            _ = try await runner.run(
                executable: ffprobe,
                arguments: ["-v", "error", "-select_streams", "s:\(ordinal)", "-show_packets",
                            "-show_entries", "packet=pts_time,duration_time,size", "-of", "csv=p=0", file.path],
                maximumCapturedOutputBytes: 8_192,
                separatesStandardError: true
            ) { accumulator.append($0) }
            let times = accumulator.lines.compactMap { line -> (Double, Double)? in
                let fields = line.split(separator: ",", omittingEmptySubsequences: false)
                guard let pts = Double(fields.first.map(String.init) ?? ""), pts.isFinite else { return nil }
                let duration = fields.count > 1 ? Double(fields[1]) ?? 0 : 0
                let size = fields.count > 2 ? Int(fields[2]) ?? 0 : 0
                if skipEmptyPackets && size > 0 && size <= 2 { return nil }
                return (pts, duration.isFinite ? duration : 0)
            }.sorted { $0.0 < $1.0 }
            guard let first = times.first, let last = times.last else { return nil }
            return (first.0, last.0 + max(0, last.1))
        }
        let inputOrigin = try await firstPacketTime(input, selector: "v:0") ?? 0
        let outputOrigin = try await firstPacketTime(output, selector: "v:0") ?? 0
        for (index, track) in tracks.enumerated() {
            guard let sourceRaw = try await bounds(input, ordinal: track.ordinal, skipEmptyPackets: track.codec.lowercased() == "mov_text") else { continue }
            guard let outputRaw = try await bounds(output, ordinal: index, skipEmptyPackets: ["mp4", "mov"].contains(output.pathExtension.lowercased())) else {
                throw ProcessorError.outputValidationFailed("第 \(index + 1) 条字幕包缺失")
            }
            let source = (sourceRaw.0 - inputOrigin, sourceRaw.1 - inputOrigin)
            let outputBounds = (outputRaw.0 - outputOrigin, outputRaw.1 - outputOrigin)
            let sourceEnd = min(source.1, outputDuration)
            let endWasClipped = source.1 > outputDuration - 0.05
            let endMismatch = endWasClipped
                ? (outputBounds.1 > source.1 + 0.05)
                : abs(outputBounds.1 - sourceEnd) > 0.05
            if abs(outputBounds.0 - source.0) > 0.05 || endMismatch {
                throw ProcessorError.outputValidationFailed(
                    String(format: "第 %d 条字幕首末时间偏差超过 50 ms（输入 %.3f–%.3f，输出 %.3f–%.3f）", index + 1, source.0, source.1, outputBounds.0, outputBounds.1)
                )
            }
        }
    }

    private func auditChapterTimes(
        input: URL,
        output: URL,
        expectedCount: Int,
        ffprobe: URL
    ) async throws {
        func read(_ file: URL) async throws -> [(Double, Double)] {
            let text = try await runner.run(
                executable: ffprobe,
                arguments: ["-v", "error", "-show_chapters", "-of", "json", file.path],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                separatesStandardError: true
            )
            guard let data = text.data(using: .utf8),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let chapters = object["chapters"] as? [[String: Any]] else { return [] }
            return chapters.compactMap { chapter in
                guard let start = Double((chapter["start_time"] as? String) ?? ""),
                      let end = Double((chapter["end_time"] as? String) ?? "") else { return nil }
                return (start, end)
            }
        }
        let source = try await read(input)
        let result = try await read(output)
        guard source.count == expectedCount, result.count == expectedCount else { return }
        for (index, (sourcePair, resultPair)) in zip(source, result).enumerated() {
            if abs(resultPair.0 - sourcePair.0) > 0.05 || abs(resultPair.1 - sourcePair.1) > 0.05 {
                throw ProcessorError.outputValidationFailed("第 \(index + 1) 章时间偏差超过 50 ms")
            }
        }
    }

    private func auditMatroskaFrameTimeline(
        _ output: URL,
        expectedFPS: Double,
        expectedFrameCount: Int,
        ffprobe: URL
    ) async throws -> MatroskaFrameAudit {
        // Preserve the full packet audit without retaining one string per
        // frame and a second copy of the timestamp array on long videos.
        let accumulator = CSVTimeAccumulator(packetTimesOnly: true)
        _ = try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-select_streams", "v:0", "-show_packets",
                        "-show_entries", "packet=pts_time", "-of", "csv=p=0", output.path],
            maximumCapturedOutputBytes: 4_096,
            separatesStandardError: true
        ) { accumulator.append($0) }
        let times = accumulator.sortedPacketTimes()
        guard times.count == expectedFrameCount, let first = times.first else {
            return MatroskaFrameAudit(frameCount: times.count)
        }
        let interval = 1 / expectedFPS
        for (index, time) in times.enumerated() {
            let expected = first + Double(index) * interval
            if abs(time - expected) > 0.0011 {
                throw ProcessorError.outputValidationFailed(
                    String(format: "MKV 第 %d 个视频包时间戳偏差 %.3f ms", index + 1, abs(time - expected) * 1000)
                )
            }
        }
        return MatroskaFrameAudit(frameCount: times.count)
    }

    struct TemporalSampleWindow {
        let start: Double
        let duration: Double
    }

    struct TemporalWindowAnalysis {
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
        // Like the muxer's -t, the cutoff is relative to the container start.
        // The video stream duration alone excludes any leading audio.
        let cutoff = muxVideoStartOffset(for: output) + output.duration
        for index in 0..<input.audioStreamCount {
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

            let inputDuration = input.audioStreamDurations.indices.contains(index)
                ? input.audioStreamDurations[index] : 0
            let outputDuration = output.audioStreamDurations.indices.contains(index)
                ? output.audioStreamDurations[index] : 0
            if inputDuration > 0, outputDuration > 0 {
                let start = max(0, outputStart - output.containerStartTime)
                let expectedDuration = min(inputDuration, max(0, cutoff - start))
                func matches(_ expected: Double) -> Bool {
                    abs(outputDuration - expected) <= max(0.35, expected * 0.01)
                }
                // A container duration cannot tell us whether leading audio
                // reached the mux cutoff. Also accept the old video-only cap
                // for that track, with each expectation's own tolerance.
                let matchesEstimate = input.estimatedAudioDurationIndices.contains(index)
                    && matches(min(inputDuration, output.duration))
                if !matches(expectedDuration) && !matchesEstimate {
                    return String(
                        format: "第 %d 条音轨时长漂移：应约 %.3f 秒，实际 %.3f 秒",
                        index + 1, expectedDuration, outputDuration
                    )
                }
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
    public static func audioMuxPlan(for input: MediaProbe, bitrate: String, container: VideoOutputContainer = .mp4, videoCodec: VideoCodec = .automatic) -> [AudioMuxItem] {
        let copyableCodecs: Set<String> = switch container {
        case .mkv:
            ["aac", "alac", "ac3", "eac3", "mp3", "flac", "opus", "vorbis", "dts", "truehd", "pcm_s16le", "pcm_s24le", "pcm_s32le"]
        case .mov:
            ["aac", "alac", "ac3", "eac3", "mp3", "pcm_s16le", "pcm_s24le", "pcm_s32le"]
        case .mp4, .auto:
            ["aac", "alac", "ac3", "eac3", "mp3"]
        }
        return (0..<input.audioStreamCount).map { index in
            let source = input.audioStreamCodecs.indices.contains(index)
                ? input.audioStreamCodecs[index].lowercased()
                : ""
            let copiesSource = copyableCodecs.contains(source)
            return AudioMuxItem(
                sourceCodec: source,
                outputCodec: copiesSource ? source : ((videoCodec == .prores422 || videoCodec == .prores422HQ) ? "pcm_s24le" : "aac"),
                copiesSource: copiesSource,
                bitrate: bitrate
            )
        }
    }

    public static func audioCodecIssue(input: MediaProbe, output: MediaProbe, container: VideoOutputContainer = .mp4, videoCodec: VideoCodec = .automatic) -> String? {
        let expected = audioMuxPlan(for: input, bitrate: "", container: container, videoCodec: videoCodec).map(\.outputCodec)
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

    /// Checks the stream identity that the selected new codec promises. The
    /// legacy automatic, HEVC and H.264 paths keep their existing acceptance
    /// rules, while 10-bit and ProRes outputs fail closed on profile, format,
    /// tag or colour metadata drift.
    public static func videoCodecIssue(source: VideoSourceTraits, expected: VideoCodec, container: VideoOutputContainer, keptColor: VideoColorTraits? = nil) -> String? {
        let format = source.color.pixelFormat.lowercased()
        let codec = source.codecName.lowercased()
        let profile = source.profile.lowercased()
        let tag = source.codecTag.lowercased()
        switch expected {
        case .hevc10:
            guard codec == "hevc", profile.contains("main 10"), tag == "hvc1" || container == .mkv,
                  ["yuv420p10le", "p010le"].contains(format) else {
                return "HEVC 10 位输出验收失败：编码器、Main10、hvc1 或像素格式不符合要求"
            }
        case .prores422, .prores422HQ:
            let profileMatches = expected == .prores422
                ? (profile.contains("standard") || profile.contains("422"))
                : (profile.contains("hq") || profile.contains("422 hq"))
            let expectedTag = expected == .prores422 ? "apcn" : "apch"
            guard codec == "prores", profileMatches, format == "yuv422p10le",
                  container == .mkv || tag == expectedTag else {
                return "ProRes 输出验收失败：编码器、profile、标签或 10 位 4:2:2 像素格式不符合要求"
            }
        case .automatic, .hevc, .h264:
            return nil
        }
        if let keptColor {
            let kept = keptColor.keptTags(isProRes: expected != .hevc10)
            // BT.2020 and BT.709 define the same SDR curve, and VideoToolbox
            // writes the older name for both.
            guard source.color.matrix == kept.matrix, source.color.primaries == kept.primaries,
                  source.color.transfer != nil, source.color.effectiveTransfer == keptColor.effectiveTransfer,
                  (source.color.range ?? "tv") == kept.range else {
                return "HDR 颜色标记验收失败：应为 \(kept.matrix)/\(kept.primaries)/\(kept.transfer)/\(kept.range)（实际 \(source.color.matrix ?? "无")/\(source.color.primaries ?? "无")/\(source.color.transfer ?? "无")/\(source.color.range ?? "无")）"
            }
            return nil
        }
        guard source.color.matrix == "bt709", source.color.primaries == "bt709",
              source.color.transfer == "bt709", (source.color.range == nil || source.color.range == "tv") else {
            return "视频颜色标记验收失败：应为 BT.709、有限范围（实际 \(source.color.matrix ?? "无")/\(source.color.primaries ?? "无")/\(source.color.transfer ?? "无")/\(source.color.range ?? "无")）"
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

    static func freezeWindowIndex(in line: String) -> Int? {
        guard let range = line.range(of: "[freezedetect@jgv") else { return nil }
        let digits = line[range.upperBound...].prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : Int(digits)
    }

    static func freezeValue(in line: String, marker: String) -> Double? {
        guard let range = line.range(of: marker) else { return nil }
        let tail = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = tail.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
        return Double(token)
    }

    func validateTemporalContinuity(
        input: URL,
        windows: [TemporalSampleWindow],
        outputFreezeDurations: [Double],
        largeFrames: Bool,
        timeline: VariableFrameTimeline? = nil,
        timelineStart: Double = 0,
        videoStreamOrdinal: Int = 0,
        videoDelay: Double = 0,
        slowMotionFactor: Int = 1,
        geometry: VideoGeometryPlan? = nil,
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
            largeFrames: largeFrames,
            slowMotionFactor: slowMotionFactor,
            videoStreamOrdinal: videoStreamOrdinal,
            videoDelay: videoDelay, geometry: geometry,
            ffmpeg: ffmpeg
        )
        for (position, outputIndex) in suspiciousIndices.enumerated() {
            let outputFreeze = outputFreezeDurations[outputIndex]
            var inputFreeze = inputAnalysis.freezeDurations.indices.contains(position)
                ? inputAnalysis.freezeDurations[position] : 0
            // A variable frame rate source stores nothing while it stands
            // still, so its decoded frames never look frozen.
            if let timeline {
                let window = windows[outputIndex], factor = Double(slowMotionFactor)
                inputFreeze = max(inputFreeze, factor * timeline.longestPause(
                    from: timelineStart + window.start / factor, duration: window.duration / factor
                ))
            }
            if outputFreeze > inputFreeze + 0.75 {
                throw ProcessorError.outputValidationFailed(String(
                    format: "在 %.1f 秒附近检测到新增长冻结：输出 %.2f 秒，原片 %.2f 秒",
                    windows[outputIndex].start, outputFreeze, inputFreeze
                ))
            }
        }
    }

    /// `windows` are in output time. A source shown `slowMotionFactor` times
    /// slower is read at the matching source time and stretched the same way.
    /// Windows count from the first picture, which may follow the audio by
    /// `videoDelay`; `-ss` counts from the start of the container.
    func analyzeTemporalWindows(
        in video: URL,
        windows: [TemporalSampleWindow],
        includesLumaSamples: Bool,
        largeFrames: Bool,
        slowMotionFactor: Int = 1,
        videoStreamOrdinal: Int = 0,
        videoDelay: Double = 0,
        geometry: VideoGeometryPlan? = nil,
        ffmpeg: URL
    ) async throws -> TemporalWindowAnalysis {
        guard !windows.isEmpty else { return TemporalWindowAnalysis(lumaSamples: [], freezeDurations: []) }
        // A long video normally opens up to five decoders at once. At 4K
        // and above keep just one reference-frame pool. Sample exactly the
        // same windows, including full-resolution luma on the first one.
        if (largeFrames || !QueueExecutionPolicy.current.allowsOverlap) && windows.count > 1 {
            var samples: [Double] = [], freezes: [Double] = []
            for (index, window) in windows.enumerated() {
                try checkCancellation()
                let single = try await analyzeTemporalWindows(
                    in: video, windows: [window], includesLumaSamples: includesLumaSamples && index == 0,
                    largeFrames: true, slowMotionFactor: slowMotionFactor, videoStreamOrdinal: videoStreamOrdinal,
                    videoDelay: videoDelay, geometry: geometry, ffmpeg: ffmpeg
                )
                samples += single.lumaSamples
                freezes += single.freezeDurations
            }
            return TemporalWindowAnalysis(lumaSamples: samples, freezeDurations: freezes)
        }
        var arguments = ["-hide_banner", "-loglevel", "info", "-nostats"]
        for window in windows {
            if largeFrames { arguments += ["-threads:v", "2"] }
            if geometry != nil { arguments.append("-noautorotate") }
            arguments += [
                "-ss", formatDecimal(videoDelay + window.start / Double(slowMotionFactor)),
                "-t", formatDecimal(window.duration / Double(slowMotionFactor)),
                "-i", video.path,
            ]
        }

        var filters: [String] = []
        var outputLabels: [String] = []
        let transform = geometry.map { $0.filters.joined(separator: ",") + "," } ?? ""
        for index in windows.indices {
            let freezeInput: String
            if index == 0, includesLumaSamples {
                filters.append("[0:v]split=2[jgv_luma_input][jgv_freeze_input]")
                filters.append("[jgv_luma_input]select=lt(n\\,16),signalstats,metadata=print:file=-[jgv_luma]")
                outputLabels.append("jgv_luma")
                freezeInput = "jgv_freeze_input"
            } else {
                freezeInput = "\(index):v:\(videoStreamOrdinal)"
            }
            let outputLabel = "jgv_freeze_\(index)"
            filters.append(
                "[\(freezeInput)]\(transform)\(slowMotionFactor > 1 ? "setpts=\(slowMotionFactor)*PTS," : "")scale=320:-2:force_original_aspect_ratio=decrease," +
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
                    in: video, windows: [window], includesLumaSamples: false, largeFrames: largeFrames,
                    slowMotionFactor: slowMotionFactor, videoStreamOrdinal: videoStreamOrdinal, videoDelay: videoDelay,
                    geometry: geometry, ffmpeg: ffmpeg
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
}
