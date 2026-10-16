import CoreGraphics
import Foundation
import ImageIO

// Reading media metadata with ffprobe and rejecting inputs the pipeline cannot process safely.
extension MediaProcessor {
    public func probe(_ input: URL) async throws -> MediaProbe {
        let tools = ToolLocator.discover()
        guard let ffprobe = tools.ffprobe else { throw ProcessorError.missingTools("缺少 FFprobe") }
        return try await probe(input, ffprobe: ffprobe)
    }

    func probe(_ input: URL, ffprobe: URL) async throws -> MediaProbe {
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

    func sampledVideoHasVariableFrameRate(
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

    func numberInt(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) ?? 0 }
        return 0
    }

    func numberDouble(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}
