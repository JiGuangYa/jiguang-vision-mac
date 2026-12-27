import CoreGraphics
import Foundation
import ImageIO

// Reading media metadata with ffprobe and rejecting inputs the pipeline cannot process safely.
extension MediaProcessor {
    // The pipeline formats FFmpeg timestamps to microseconds and reports
    // frame counts with signed 32-bit counters in its diagnostics.
    package static let videoFrameRateRange = 0.000_001...1_000_000.0
    package static let videoFrameCountRange = 1...Int(Int32.max)
    // Matroska DURATION tags carry nanosecond precision.
    static let maximumDuration = Double(Int64.max / 1_000_000_000)

    static func estimatedFrameCount(duration: Double, fps: Double) -> Int? {
        guard duration.isFinite, duration > 0, videoFrameRateRange.contains(fps) else { return nil }
        return roundedFrameCount(duration * fps)
    }

    private static func roundedFrameCount(_ estimate: Double) -> Int? {
        guard let frames = Int(exactly: estimate.rounded()),
              frames <= videoFrameCountRange.upperBound else { return nil }
        return max(1, frames)
    }

    private static func invalidVideoNumbers(_ reason: String) -> ProcessorError {
        // DiagnosticPrivacy uses this phrase to suggest converting the video.
        .invalidMedia("视频的分辨率、帧率或时长无效：\(reason)")
    }

    private static func checkedDuration(_ seconds: Double) throws -> Double {
        guard seconds.isFinite, seconds <= maximumDuration else {
            throw invalidVideoNumbers("时长超出可处理范围")
        }
        return seconds
    }

    public func probe(_ input: URL) async throws -> MediaProbe {
        let tools = ToolLocator.discover()
        guard let ffprobe = tools.ffprobe else { throw ProcessorError.missingTools("缺少 FFprobe") }
        return try await probe(input, ffprobe: ffprobe)
    }

    package func probe(_ input: URL, ffprobe: URL) async throws -> MediaProbe {
        let output = try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-show_streams", "-show_format", "-show_chapters", "-of", "json", input.path],
            separatesStandardError: true
        )
        guard let data = output.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let (streamOrdinal, video) = streams
                  .filter({ ($0["codec_type"] as? String) == "video" }).enumerated()
                  .first(where: { numberInt(($0.element["disposition"] as? [String: Any])?["attached_pic"]) == 0 })
                  .map({ ($0.offset, $0.element) }) else {
            throw ProcessorError.invalidMedia(input.lastPathComponent)
        }
        let format = json["format"] as? [String: Any]
        let encodedWidth = numberInt(video["width"])
        let encodedHeight = numberInt(video["height"])
        let sideData = (video["side_data_list"] as? [[String: Any]]) ?? []
        let orientation = VideoOrientation(displayMatrix: Self.displayMatrix(in: sideData))
        let width = orientation.swapsDimensions ? encodedHeight : encodedWidth
        let height = orientation.swapsDimensions ? encodedWidth : encodedHeight
        let averageFrameRate = (video["avg_frame_rate"] as? String) ?? "0/1"
        let realFrameRate = (video["r_frame_rate"] as? String) ?? averageFrameRate
        let averageFPS = Self.parseRate(averageFrameRate)
        let realFPS = Self.parseRate(realFrameRate)
        // Keep finite nonpositive metadata for probe callers. Processing
        // checks usability separately, before multiplying dimensions by up to 4.
        guard !width.multipliedReportingOverflow(by: 4).overflow,
              !height.multipliedReportingOverflow(by: 4).overflow else {
            throw Self.invalidVideoNumbers("放大后的尺寸超出可处理范围")
        }
        guard averageFPS.isFinite, realFPS.isFinite else {
            throw Self.invalidVideoNumbers("帧率必须为有限数值")
        }
        var fps = averageFPS > 0 ? averageFPS : realFPS
        let audioStreams = streams.filter { ($0["codec_type"] as? String) == "audio" }
        let formatDuration = try numberDouble(format?["duration"]).map(Self.checkedDuration)
        // Matroska/WebM keep the length of a track only in a tag, and some
        // files lack even that. The container duration also covers a longer
        // audio track, which overstated the frame estimate and planned video
        // chunks past the last frame. The tag itself counts from the zero of
        // the clock or from the first packet, depending on the writing
        // program, which matters once the track starts late.
        func taggedDuration(_ stream: [String: Any]) throws -> Double? {
            try ((stream["tags"] as? [String: Any])?["DURATION"] as? String).flatMap(Self.checkedClockDuration)
        }
        func needsMeasuring(_ stream: [String: Any], lateness: Double) throws -> Bool {
            guard numberDouble(stream["duration"]) == nil, numberInt(stream["nb_frames"]) == 0 else { return false }
            return try taggedDuration(stream) == nil || abs(numberDouble(stream["start_time"]) ?? 0) > lateness
        }
        var unclear: Set<Int> = []
        if try needsMeasuring(video, lateness: 0.5 / max(fps, 1)) { unclear.insert(numberInt(video["index"])) }
        for stream in audioStreams where try needsMeasuring(stream, lateness: 0.1) { unclear.insert(numberInt(stream["index"])) }
        let trackEnds = unclear.isEmpty ? [:] : try await trackEnds(input, ffprobe: ffprobe, streams: unclear)
        func streamDuration(_ stream: [String: Any]) throws -> Double? {
            if let duration = numberDouble(stream["duration"]) { return try Self.checkedDuration(duration) }
            if let end = trackEnds[numberInt(stream["index"])] {
                let length = end - (numberDouble(stream["start_time"]) ?? 0)
                if length > 0 { return try Self.checkedDuration(length) }
            }
            return try taggedDuration(stream)
        }
        let duration = try streamDuration(video) ?? formatDuration ?? 0
        let reportedFrames = numberInt(video["nb_frames"])
        var frameCount: Int
        let frameCountWasReported = reportedFrames > 0
        if reportedFrames > 0 {
            frameCount = reportedFrames
        } else if let estimate = Self.roundedFrameCount(duration * fps) {
            frameCount = estimate
        } else {
            throw Self.invalidVideoNumbers("估算帧数超出可处理范围")
        }
        let audioStreamCount = audioStreams.count
        let videoStartTime = numberDouble(video["start_time"]) ?? 0
        let containerStartTime = numberDouble(format?["start_time"]) ?? 0
        let reportedAudioDurations = try audioStreams.map(streamDuration)
        let audioStartTimes = audioStreams.map { numberDouble($0["start_time"]) ?? videoStartTime }
        guard videoStartTime.isFinite, containerStartTime.isFinite, audioStartTimes.allSatisfy(\.isFinite) else {
            throw Self.invalidVideoNumbers("音视频起点必须为有限数值")
        }
        let audioCodecs = audioStreams.map { ($0["codec_name"] as? String) ?? "" }
        let subtitleEntries = streams.enumerated().filter { ($0.element["codec_type"] as? String) == "subtitle" }
        let subtitleTracks = subtitleEntries.enumerated().map { ordinal, pair in
            let (index, stream) = pair
            let tags = stream["tags"] as? [String: Any]
            let disposition = stream["disposition"] as? [String: Any]
            let language = (tags?["language"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let title = ((tags?["title"] as? String) ?? (tags?["handler_name"] as? String)).flatMap { value in
                let lowered = value.lowercased()
                return ["subtitlehandler", "subtitlehandler", "subtitles"].contains(lowered) ? nil : value
            }
            return VideoSubtitleTrack(
                streamIndex: index,
                ordinal: ordinal,
                codec: (stream["codec_name"] as? String) ?? "",
                language: language,
                title: title,
                isDefault: numberInt(disposition?["default"]) != 0,
                isForced: numberInt(disposition?["forced"]) != 0,
                hasClosedCaptions: false
            )
        }
        let attachmentEntries = streams.enumerated().filter { ($0.element["codec_type"] as? String) == "attachment" }
        let attachments = attachmentEntries.map { index, stream in
            let tags = stream["tags"] as? [String: Any]
            return VideoAttachmentInfo(
                streamIndex: index,
                filename: tags?["filename"] as? String,
                mimeType: (tags?["mimetype"] as? String) ?? (tags?["mime_type"] as? String)
            )
        }
        let attachedPictureCovers = streams.enumerated().filter {
            ($0.element["codec_type"] as? String) == "video"
                && numberInt(($0.element["disposition"] as? [String: Any])?["attached_pic"]) == 1
        }.map { index, stream in
            let codec = (stream["codec_name"] as? String)?.lowercased() ?? "mjpeg"
            let ext = codec == "png" ? "png" : (codec == "webp" ? "webp" : "jpg")
            let mime = codec == "png" ? "image/png" : (codec == "webp" ? "image/webp" : "image/jpeg")
            let tags = stream["tags"] as? [String: Any]
            return VideoCoverArtInfo(streamIndex: index, mimeType: mime, filename: (tags?["filename"] as? String) ?? "cover-\(index).\(ext)")
        }
        let attachmentCovers = attachmentEntries.compactMap { index, stream -> VideoCoverArtInfo? in
            let tags = stream["tags"] as? [String: Any]
            let mime = (tags?["mimetype"] as? String ?? tags?["mime_type"] as? String ?? "").lowercased()
            guard mime.hasPrefix("image/") else { return nil }
            let filename = (tags?["filename"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "cover-\(index)"
            return VideoCoverArtInfo(streamIndex: index, mimeType: mime, filename: filename, isAttachment: true)
        }
        let coverArts = attachedPictureCovers + attachmentCovers
        let sourceTimecode = ((video["tags"] as? [String: Any])?["timecode"] as? String)
            ?? streams.first(where: { ($0["codec_tag_string"] as? String)?.lowercased() == "tmcd" })
                .flatMap { ($0["tags"] as? [String: Any])?["timecode"] as? String }
            ?? ((format?["tags"] as? [String: Any])?["timecode"] as? String)
            ?? ((format?["tags"] as? [String: Any])?["TIMECODE"] as? String)
        let subtitleStreamCount = subtitleTracks.count
        let metadataReportsVFR = Self.isVariableFrameRate(
            averageFrameRate: averageFrameRate,
            realFrameRate: realFrameRate
        )
        if let issue = Self.videoInputRejection(lacksViewableBaseLayer: Self.lacksViewableBaseLayer(in: sideData), subtitleStreamCount: subtitleStreamCount) {
            throw ProcessorError.invalidMedia(issue)
        }
        var timeline: VariableFrameTimeline?
        let looksVariable = if metadataReportsVFR { true } else {
            try await sampledVideoHasVariableFrameRate(
                input,
                ffprobe: ffprobe,
                nominalFrameRate: fps,
                duration: duration,
                expectedFrameCount: frameCount,
                streamOrdinal: streamOrdinal
            )
        }
        // MP4 and MOV count stored frames, including those an edit list hides
        // in a trimmed clip. The duration covers visible frames only.
        let hidesFrames = reportedFrames > 0 && duration > 0 && abs(duration * fps - Double(reportedFrames)) > 0.5
        if looksVariable || hidesFrames {
            let (timestamps, untimedCount) = try await visibleFrameTimes(input, ffprobe: ffprobe, streamOrdinal: streamOrdinal)
            let isComplete = untimedCount == 0 && !timestamps.isEmpty
            if !looksVariable {
                if isComplete { frameCount = timestamps.count }
            } else if !isComplete {
                throw ProcessorError.invalidMedia("视频缺少完整的时间戳，无法重建恒定帧率。请先导出恒定帧率（CFR）副本后再处理。")
            } else if let constant = VariableFrameTimeline.constantFrameRate(of: timestamps, reported: fps) {
                fps = constant
                frameCount = timestamps.count
            } else if let rebuilt = VariableFrameTimeline(timestamps: timestamps, endTime: videoStartTime + duration) {
                timeline = rebuilt
                fps = rebuilt.frameRate
                frameCount = rebuilt.frameCount
            } else {
                throw ProcessorError.invalidMedia("视频的时间戳无效，无法重建恒定帧率。请先导出恒定帧率（CFR）副本后再处理。")
            }
        }
        let pixelAspect = VideoSourceTraits.pixelAspect(
            video["sample_aspect_ratio"] as? String, swapped: orientation.swapsDimensions
        )
        var source = VideoSourceTraits(
            streamOrdinal: streamOrdinal,
            orientation: orientation,
            pixelAspectWidth: pixelAspect.width,
            pixelAspectHeight: pixelAspect.height,
            isFlaggedInterlaced: ["tt", "bb", "tb", "bt"].contains((video["field_order"] as? String) ?? ""),
            color: VideoColorTraits(
                pixelFormat: (video["pix_fmt"] as? String) ?? "",
                bitDepth: max(numberInt(video["bits_per_raw_sample"]), numberInt(video["bits_per_component"])),
                matrix: video["color_space"] as? String,
                primaries: video["color_primaries"] as? String,
                transfer: video["color_transfer"] as? String,
                range: video["color_range"] as? String,
                width: encodedWidth,
                height: encodedHeight,
                peakNits: peakNits(in: sideData)
            ),
            timeline: timeline,
            timecode: sourceTimecode,
            omittedStreams: VideoSourceTraits.omittedStreams(in: streams, includeCover: false, includeTimecode: false),
            codecName: (video["codec_name"] as? String) ?? "",
            codecTag: (video["codec_tag_string"] as? String) ?? "",
            profile: (video["profile"] as? String) ?? ""
        )
        source.hasDolbyVision = sideData.contains { $0["dv_profile"] != nil }
        return MediaProbe(
            width: width,
            height: height,
            fps: fps,
            duration: duration,
            frameCount: frameCount,
            audioStreamCount: audioStreamCount,
            frameCountIsReported: frameCountWasReported || timeline != nil,
            videoStartTime: videoStartTime,
            containerStartTime: containerStartTime,
            audioStreamDurations: reportedAudioDurations.map { $0 ?? formatDuration ?? duration },
            audioStreamStartTimes: audioStartTimes,
            audioStreamCodecs: audioCodecs,
            subtitleTracks: subtitleTracks,
            attachments: attachments,
            coverArts: coverArts,
            chapterCount: (json["chapters"] as? [[String: Any]])?.count ?? 0,
            videoHasClosedCaptions: numberInt(video["closed_captions"]) != 0,
            estimatedAudioDurationIndices: Set(reportedAudioDurations.indices.filter { reportedAudioDurations[$0] == nil }),
            source: source
        )
    }

    /// Where the last packet of each track ends, on the clock of the file.
    /// Reading from the last seek point is enough for tracks that go on to the
    /// end; the file is read through only when one of them stopped earlier.
    private func trackEnds(_ input: URL, ffprobe: URL, streams: Set<Int>) async throws -> [Int: Double] {
        for interval in [["-read_intervals", "100000000%"], []] {
            let output = try? await runner.run(
                executable: ffprobe,
                arguments: ["-v", "error"] + interval + [
                    "-show_entries", "packet=stream_index,pts_time,duration_time,flags", "-of", "csv=p=0", input.path,
                ],
                maximumCapturedOutputBytes: 256 * 1_048_576,
                separatesStandardError: true
            )
            try checkCancellation()
            let ends = Self.trackEnds(inPacketList: output ?? "")
            if streams.isSubset(of: ends.keys) || interval.isEmpty { return ends }
        }
        return [:]
    }

    /// Lines of `stream,time,duration,flags`. Hidden packets do not count, and
    /// a packet without a duration lasts as long as the one shown before it;
    /// packets are stored in decoding order, not in the order they are shown.
    package static func trackEnds(inPacketList text: String) -> [Int: Double] {
        var last: [Int: (time: Double, length: Double?, before: Double?)] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count >= 4, !fields[3].contains("D"), let stream = Int(fields[0]),
                  let time = Double(fields[1]), time.isFinite else { continue }
            let length = Double(fields[2]).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            if let latest = last[stream], time <= latest.time {
                if time < latest.time { last[stream]?.before = max(time, latest.before ?? time) }
            } else {
                last[stream] = (time, length, last[stream]?.time)
            }
        }
        return last.mapValues { $0.time + ($0.length ?? ($0.time - ($0.before ?? $0.time))) }
    }

    /// Sources the pipeline cannot reproduce even after conversion. Everything
    /// else that differs from plain 8-bit Rec.709 is described by
    /// `VideoSourceTraits` and converted during frame extraction.
    public static func videoInputRejection(lacksViewableBaseLayer: Bool, subtitleStreamCount: Int) -> String? {
        if lacksViewableBaseLayer {
            return "检测到杜比视界（Dolby Vision）Profile 5 视频。它没有可以单独观看的基础画面，直接处理会得到错误的颜色。请先导出 HDR10、HLG 或 SDR 副本后再处理。"
        }
        return nil
    }

    /// ffprobe prints the matrix as three rows of raw integers, each after a
    /// hexadecimal offset and a colon.
    static func displayMatrix(in sideData: [[String: Any]]) -> [Double] {
        guard let text = sideData.lazy.compactMap({ $0["displaymatrix"] as? String }).first else { return [] }
        return text.split(whereSeparator: \.isNewline).flatMap { line in
            (line.split(separator: ":").last ?? "").split(separator: " ").compactMap { Double($0) }
        }
    }

    static func lacksViewableBaseLayer(in sideData: [[String: Any]]) -> Bool {
        sideData.contains { entry in
            guard let profile = entry["dv_profile"] as? NSNumber else { return false }
            let compatibility = (entry["dv_bl_signal_compatibility_id"] as? NSNumber)?.intValue ?? 0
            return profile.intValue == 5 || (compatibility == 0 && profile.intValue != 4 && profile.intValue != 7)
        }
    }

    func peakNits(in sideData: [[String: Any]]) -> Double? {
        if let content = sideData.lazy.compactMap({ self.numberDouble($0["max_content"]) }).first, content > 0 { return content }
        return sideData.lazy.compactMap { ($0["max_luminance"] as? String).map(Self.parseRate) }.first { $0 > 0 }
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
        expectedFrameCount: Int,
        streamOrdinal: Int = 0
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
                    "-select_streams", "v:\(streamOrdinal)",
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
        try? checkedClockDuration(value)
    }

    private static func checkedClockDuration(_ value: String) throws -> Double? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]) else { return nil }
        guard hours.isFinite, minutes.isFinite, seconds.isFinite, hours <= maximumDuration / 3_600 else {
            throw invalidVideoNumbers("时长标签超出可处理范围")
        }
        guard hours >= 0, minutes >= 0, minutes < 60, seconds >= 0, seconds < 60 else {
            return nil
        }
        return try checkedDuration(hours * 3_600 + minutes * 60 + seconds)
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
