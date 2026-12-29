import Foundation

/// A file without pictures that holds the sound, subtitles, fonts and
/// chapters of a range, all counted from its first picture. Muxing and the
/// final audit use it the way they use the source for a whole video, so a
/// range needs no second set of rules there.
struct VideoRangeCompanion: Sendable {
    let url: URL
    let probe: MediaProbe
}

/// Where the pictures of a finished range are found in the source.
struct VideoRangePictures: Sendable {
    let source: URL
    /// Seconds from the start of the container, which is what `-ss` counts.
    let seek: Double
    /// Seconds from the first picture of the source.
    let start: Double
}

package struct VideoChapter: Sendable, Equatable {
    package let start: Double
    package let end: Double
    package let tags: [String: String]

    package init(start: Double, end: Double, tags: [String: String] = [:]) {
        self.start = start
        self.end = end
        self.tags = tags
    }

    /// The part inside `start..<end`, counted from `start`.
    package func cut(from start: Double, to end: Double) -> VideoChapter? {
        let lower = max(start, self.start), upper = min(end, self.end)
        guard upper - lower >= 0.001 else { return nil }
        return VideoChapter(start: lower - start, end: upper - start, tags: tags)
    }

    package static func ffmetadata(_ chapters: [VideoChapter]) -> String {
        func escaped(_ text: String) -> String {
            text.reduce(into: "") { result, character in
                if "=;#\\\n".contains(character) { result.append("\\") }
                result.append(character)
            }
        }
        var lines = [";FFMETADATA1"]
        for chapter in chapters {
            lines += ["[CHAPTER]", "TIMEBASE=1/1000",
                      "START=\(Int((chapter.start * 1000).rounded()))", "END=\(Int((chapter.end * 1000).rounded()))"]
            lines += chapter.tags.sorted { $0.key < $1.key }.map { "\(escaped($0.key))=\(escaped($0.value))" }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

extension MediaProcessor {
    /// Resolve the whole selection on the same picture grid before the first
    /// output. Each pass below is the unmodified single-range media pipeline.
    func processVideoRanges(
        _ input: URL, completions: inout [BatchProcessingCompletion], videoQueue: RunningQueue?,
        mode: TaskMode, options: ProcessingOptions, tools: ToolchainStatus,
        encoderSelections: EncoderSelectionCache, encoderFallbackHandler: EncoderFallbackHandler?,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?, progress: @escaping ProgressHandler
    ) async throws {
        let ranges = options.videoRanges(for: input)
        let session = videoQueue?.session
        if let session, session.options.videoRanges(for: input) != ranges {
            throw ProcessorError.invalidOptions("队列中的区间标记已变化，请重新读取任务")
        }
        guard ranges.count > 1 else {
            let output = try await processVideo(input, mode: mode, options: options, tools: tools,
                encoderSelections: encoderSelections, encoderFallbackHandler: encoderFallbackHandler,
                recoveryCheckpointHandler: recoveryCheckpointHandler, videoQueue: videoQueue, progress: progress)
            completions.append(.init(input: input, output: output))
            return
        }
        guard let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else { throw ProcessorError.missingTools(tools.missingSummary) }
        let fingerprint = try VideoSegmentTaskSignature.fingerprint(of: input)
        let source = try await probe(input, ffprobe: ffprobe)
        if let issue = VideoRangeSelection.issue(ranges, duration: source.duration) { throw ProcessorError.invalidOptions(issue) }
        for range in ranges { _ = try range.window(in: source) }
        let geometry = try await resolveVideoGeometry(input, probe: source, settings: options.videoInputHandling.geometry, ffmpeg: ffmpeg)
        try checkCancellation()
        let publication: VideoRangePublication?
        if options.resumeVideoSegments {
            let directory = try prepareOutputDirectory(for: input, override: options.outputDirectory, options: options)
            publication = try VideoRangePublication(input: input, mode: mode, options: options, geometry: geometry?.identity,
                                                    directory: directory, session: session) { root in
                try checkpointWorkingDirectory(root, input: input, handler: recoveryCheckpointHandler, progress: progress)
            }
        } else {
            publication = nil
        }
        let offset = session?.publishedRanges(for: input).count ?? 0
        for index in ranges.indices.dropFirst(offset) {
            try checkCancellation()
            guard try VideoSegmentTaskSignature.fingerprint(of: input) == fingerprint else {
                throw ProcessorError.invalidMedia("源视频在处理期间发生变化，已停止后续区间")
            }
            var pass = options
            pass.setVideoRange(ranges[index], for: input)
            let position = VideoRangePosition(range: ranges[index], index: index, count: ranges.count)
            let mapped: ProgressHandler = { update in
                progress(ProgressUpdate(
                    fraction: (Double(index - offset) + update.fraction) / Double(ranges.count - offset),
                    stage: "\(position.title) · \(update.stage)", detail: update.detail, kind: update.kind,
                    input: input, aiCostSample: update.aiCostSample, videoRange: position, videoSegments: update.videoSegments
                ))
            }
            let output: URL
            if let published = try publication?.committed(at: index) {
                try persistRecoveryCheckpoint(.completed(input: input, output: published), handler: recoveryCheckpointHandler)
                mapped(.init(fraction: 1, stage: "已发布，跳过", detail: published.path, kind: .completedFile, input: input))
                output = published
            } else {
                do {
                    output = try await processVideo(input, mode: mode, options: pass, tools: tools,
                        encoderSelections: encoderSelections, encoderFallbackHandler: encoderFallbackHandler,
                        recoveryCheckpointHandler: recoveryCheckpointHandler, videoQueue: videoQueue, sourceProbe: source,
                        resolvedGeometry: geometry, position: position, publication: publication, progress: mapped)
                } catch {
                    try rethrowIfCancelled(error)
                    if let error = error as? ProcessorError, error.requiresBatchAbort { throw error }
                    throw ProcessorError.invalidMedia("\(position.title)（\(position.range.displayString())）未完成，\(error.localizedDescription)")
                }
            }
            completions.append(.init(input: input, output: output, videoRange: position))
            if session == nil { try publication?.confirm(at: index) }
        }
        do { try publication?.finish() } catch {
            progress(.init(fraction: 1, stage: "区间已发布", detail: "未能清除区间记录，\(error.localizedDescription)", kind: .log))
        }
    }
}

extension MediaProcessor {
    /// The sound of a range is decoded to this and encoded once at the end.
    /// Neither output container copies it, so it always becomes AAC.
    static let rangeAudioCodec = "pcm_f32le"

    /// Text is one packet per line and can be cut. A picture subtitle has no
    /// length of its own, so there is nothing to shorten or move.
    package static func canCutSubtitle(_ track: VideoSubtitleTrack) -> Bool {
        track.isMP4Text || ["ass", "ssa"].contains(track.codec.lowercased())
    }

    package static func uncutSubtitleNotices(_ tracks: [VideoSubtitleTrack]) -> [String] {
        tracks.filter { !canCutSubtitle($0) }.map { "\($0.displayName)是图形字幕，不能按处理范围裁剪，成品不带这条字幕" }
    }

    /// When the first picture of the range is shown, on the source's clock.
    func rangeStartTime(_ window: VideoRangeWindow, in probe: MediaProbe) -> Double {
        (probe.source.timeline?.timestamps.first ?? probe.videoStartTime) + Double(window.firstFrame) / probe.fps
    }

    private func chapters(of input: URL, ffprobe: URL) async throws -> [VideoChapter] {
        let text = try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-show_chapters", "-of", "json", input.path],
            separatesStandardError: true
        )
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        return (object?["chapters"] as? [[String: Any]] ?? []).compactMap { chapter in
            guard let start = (chapter["start_time"] as? String).flatMap(Double.init),
                  let end = (chapter["end_time"] as? String).flatMap(Double.init) else { return nil }
            return VideoChapter(start: start, end: end, tags: chapter["tags"] as? [String: String] ?? [:])
        }
    }

    /// Cuts what accompanies the pictures of `window`. `duration` is the
    /// length of the pictures that were really extracted. Returns `nil` when
    /// nothing accompanies them.
    func makeVideoRangeCompanion(
        input: URL,
        probe: MediaProbe,
        window: VideoRangeWindow,
        duration: Double,
        subtitleTracks: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        keepsChapters: Bool,
        workRoot: URL,
        ffmpeg: URL,
        ffprobe: URL,
        progress: @escaping ProgressHandler
    ) async throws -> VideoRangeCompanion? {
        let start = rangeStartTime(window, in: probe), end = start + duration
        let chapters = keepsChapters && probe.chapterCount > 0
            ? try await chapters(of: input, ffprobe: ffprobe).compactMap { $0.cut(from: start, to: end) } : []
        let chapterFile = workRoot.appendingPathComponent("range-chapters.txt")
        try VideoChapter.ffmetadata(chapters).write(to: chapterFile, atomically: true, encoding: .utf8)
        guard probe.hasAudio || !subtitleTracks.isEmpty || !attachments.isEmpty else {
            guard !chapters.isEmpty else { return nil }
            return VideoRangeCompanion(url: chapterFile, probe: probe.cut(
                to: window, duration: duration, subtitleTracks: [], attachments: [], chapterCount: chapters.count
            ))
        }

        let s = formatDecimal(start), e = formatDecimal(end), d = formatDecimal(duration)
        // Decoding begins a little early because some codecs need a run-up.
        // `-ss` counts from the start of the container, while the filters see
        // the source's own clock (`-copyts`), which may begin at any time.
        var arguments = ["-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y", "-copyts",
                         "-ss", formatDecimal(max(0, start - probe.containerStartTime - 5)), "-i", input.path,
                         // Subtitles are read from the beginning: a line may
                         // have appeared long before the range and still show.
                         "-t", formatDecimal(max(duration, end - probe.containerStartTime + 1)), "-i", input.path,
                         "-i", chapterFile.path]
        if probe.hasAudio {
            for index in 0..<probe.audioStreamCount {
                arguments += ["-map", "0:a:\(index)", "-filter:a:\(index)",
                              "atrim=start=\(s):end=\(e),asetpts=PTS-\(s)/TB,aresample=async=1:first_pts=0,"
                                + "apad=whole_dur=\(d),atrim=end=\(d)"]
            }
        } else {
            // Without sound the file would begin at its first subtitle and
            // every line would move forward by that much.
            arguments += ["-f", "lavfi", "-t", d, "-i", "anullsrc=r=8000:cl=mono", "-map", "3:a"]
        }
        arguments += ["-c:a", Self.rangeAudioCodec]
        arguments += VideoContainerPlan.muxArguments(container: .mkv, tracks: subtitleTracks, attachments: attachments, input: 1)
        for index in subtitleTracks.indices {
            arguments += ["-bsf:s:\(index)",
                          "noise=drop='gte(pts*tb,\(e))+lte((pts+duration)*tb,\(s))',"
                            + "setts=pts='max(PTS,\(s)/TB)-\(s)/TB':dts='max(PTS,\(s)/TB)-\(s)/TB'"
                            + ":duration='min(PTS+DURATION,\(e)/TB)-max(PTS,\(s)/TB)'"]
        }
        let companion = workRoot.appendingPathComponent("range-companion.mkv")
        arguments += ["-map_chapters", "2", "-avoid_negative_ts", "disabled", companion.path]
        let stage = "裁剪声音与字幕"
        progress(ProgressUpdate(fraction: 0.92, stage: stage, detail: "与处理范围的画面对齐"))
        _ = try await runner.run(
            executable: ffmpeg, arguments: arguments,
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
            onOutput: ffmpegProgressForwarder(start: 0.92, end: 0.93, stage: stage, expectedDuration: duration, progress: progress)
        )

        // MP4 cannot store a subtitle track without a single line.
        let firstSubtitle = max(1, probe.audioStreamCount)
        let indices = subtitleTracks.isEmpty ? [] : Set(try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-select_streams", "s", "-show_entries", "packet=stream_index", "-of", "csv=p=0", companion.path],
            separatesStandardError: true
        ).split(whereSeparator: \.isNewline).compactMap { Int($0.prefix { $0.isNumber }) })
        var kept: [VideoSubtitleTrack] = []
        for (index, track) in subtitleTracks.enumerated() {
            guard indices.contains(firstSubtitle + index) else {
                progress(ProgressUpdate(fraction: 0.93, stage: "字幕轨道", detail: "\(track.displayName) 在处理范围内没有字幕，已略过", kind: .log))
                continue
            }
            kept.append(VideoSubtitleTrack(
                streamIndex: firstSubtitle + index, ordinal: index,
                codec: VideoContainerPlan.outputCodec(of: track, container: .mkv),
                language: track.language, title: track.title, isDefault: track.isDefault, isForced: track.isForced
            ))
        }
        let fonts = attachments.enumerated().map { index, font in
            VideoAttachmentInfo(streamIndex: firstSubtitle + subtitleTracks.count + index, filename: font.filename, mimeType: font.mimeType)
        }
        return VideoRangeCompanion(url: companion, probe: probe.cut(
            to: window, duration: duration, subtitleTracks: kept, attachments: fonts, chapterCount: chapters.count
        ))
    }
}
