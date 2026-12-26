import Foundation
import JiGuangVisionCore

/// The rules of a processing range. That pictures, sound, subtitles and
/// chapters are cut alike is checked by `scripts/video-range-test.py`.
extension SelfTest {
    static func runVideoRangeTests(into failures: inout [String]) {
        checkRangeTimes(into: &failures)
        checkRangeWindows(into: &failures)
        checkRangeSelections(into: &failures)
        checkRangeChapters(into: &failures)
        let work = VideoWorkload(frameCount: 240, width: 64, height: 64, duration: 10)
        check(work.limited(to: VideoRange(start: 2, end: 7)).frameCount == 120 && work.limited(to: VideoRange(start: 9, end: 99)).frameCount == 24
              && work.limited(to: nil) == work && work.limited(to: VideoRange(start: 11)) == work, "预计时间只算范围内的画面", into: &failures)
        check(["mp4", "mkv"].compactMap(VideoOutputContainer.init).allSatisfy { container in
            guard let window = try? VideoRange(start: 1).window(in: probe()) else { return false }
            let cut = probe().cut(to: window, subtitleTracks: [], attachments: [])
            return MediaProcessor.audioMuxPlan(for: cut, bitrate: "", container: container).map(\.outputCodec) == ["aac"]
        }, "按范围裁剪的声音在 MP4 和 MKV 中都编码为 AAC", into: &failures)
    }

    private static func probe(
        fps: Double = 24, duration: Double = 10, frames: Int = 240, reported: Bool = true
    ) -> MediaProbe {
        MediaProbe(width: 64, height: 64, fps: fps, duration: duration, frameCount: frames, audioStreamCount: 1,
                   frameCountIsReported: reported, audioStreamCodecs: ["ac3"])
    }

    private static func checkRangeTimes(into failures: inout [String]) {
        for (text, seconds) in [("12.5", 12.5), (" 0 ", 0), ("02:03.5", 123.5), ("90:00", 5_400), ("01:02:03.250", 3_723.25), (".5", 0.5)] {
            check((try? VideoRange.parse(text, field: "起点")) == seconds, "范围时间“\(text)”读作 \(seconds) 秒", into: &failures)
        }
        for text in ["", "abc", "-1", "nan", "inf", "0x10", "1e300", "1:75", "1:60:00", "1:2:3:4", "1:", ":", "-0:05", "1:-5", "99999999999999999999:00"] {
            check((try? VideoRange.parse(text, field: "起点")) == nil, "范围时间“\(text)”应被拒绝", into: &failures)
        }
        for (seconds, text) in [(0.0, "00:00"), (5, "00:05"), (65.25, "01:05.250"), (3_723.25, "01:02:03.250"), (59.9996, "01:00")] {
            check(VideoRange.display(seconds) == text, "\(seconds) 秒显示为 \(text)", into: &failures)
        }
        check(VideoRange.display(1e300) == VideoRange.display(1_000_000) && VideoRange.display(-1) == "00:00" && VideoRange.display(.nan) == "00:00",
              "异常时间也能显示", into: &failures)
        for (range, reason) in [(VideoRange(start: -1), "负数"), (VideoRange(start: 1, end: .nan), "负数"), (VideoRange(start: 2, end: 1), "晚于起点"),
                                (VideoRange(start: 1, end: 1), "晚于起点"), (VideoRange(start: 0, end: 0), "晚于起点"), (VideoRange(start: 3), "超过视频长度")] {
            check(range.issue(forDuration: 3)?.contains(reason) == true, "范围 \(range) 应因“\(reason)”被拒绝", into: &failures)
        }
        check(VideoRange(start: 2, end: 99).issue(forDuration: 3) == nil, "终点超过片尾时处理到片尾", into: &failures)
    }

    private static func checkRangeWindows(into failures: inout [String]) {
        func window(_ start: Double, _ end: Double?, _ source: MediaProbe) -> VideoRangeWindow? {
            (try? VideoRange(start: start, end: end).window(in: source)) ?? nil
        }
        check(window(1.01, 1.2, probe()) == VideoRangeWindow(firstFrame: 25, frameCount: 4, reachesEnd: false),
              "范围只含起点到终点之间出现的画面", into: &failures)
        // 1000/24 s is shown as 41.667, slightly later than the picture.
        check(window(41.667, 41.75, probe(duration: 60, frames: 1_440))?.firstFrame == 1_000, "按毫秒显示的时间仍指向同一帧", into: &failures)
        check(window(1, 1.1, probe(fps: 60_000 / 1_001.0, frames: 600)) == VideoRangeWindow(firstFrame: 60, frameCount: 6, reachesEnd: false),
              "59.94 帧的范围按画面时间计算", into: &failures)
        check(window(0, 99, probe()) == nil && window(0, nil, probe()) == nil, "包含全部画面的范围等于整段处理", into: &failures)
        check((try? VideoRange(start: 1.001, end: 1.002).window(in: probe())) == nil, "没有画面的范围应被拒绝", into: &failures)

        let tail = window(4, nil, probe(frames: 239, reported: false))
        check(tail == VideoRangeWindow(firstFrame: 96, frameCount: 144, reachesEnd: true), "没有帧数记录时按时长估计", into: &failures)
        let chunks = (0..<2).compactMap { MediaProcessor.videoChunkFrameRange(index: $0, chunkCount: 2, framesPerChunk: 100) }
        let open = chunks.compactMap { tail?.sourceChunk(for: $0) }
        check(open.map(\.firstFrame) == [96, 196] && open.map(\.frameCount) == [100, nil], "到片尾的范围最后一段读到片尾", into: &failures)
        let closed = chunks.compactMap { window(1, 7, probe())?.sourceChunk(for: $0) }
        check(closed.map(\.firstFrame) == [24, 124] && closed.map(\.frameCount) == [100, 44], "中间的范围最后一段只读到终点", into: &failures)

        guard let tail else { return }
        let cut = probe(frames: 239, reported: false).cut(to: tail, subtitleTracks: [], attachments: [])
        check(cut.duration == 6 && !cut.frameCountIsReported && MediaProcessor.videoSourceFrameEstimate(for: cut) == 144
              && cut.videoStartTime == 0 && cut.audioStreamDurations == [6], "范围按一个更短的视频规划", into: &failures)
    }

    private static func checkRangeSelections(into failures: inout [String]) {
        let a = URL(fileURLWithPath: "/tmp/a.mp4"), b = URL(fileURLWithPath: "/tmp/b.mp4")
        var options = ProcessingOptions()
        options.setVideoRange(VideoRange(start: 1, end: 2), for: a)
        options.setVideoRange(VideoRange(start: 3), for: b)
        options.setVideoRange(VideoRange(start: 2, end: 4), for: URL(fileURLWithPath: "/tmp/x/../a.mp4"))
        check(options.videoRange(for: a) == VideoRange(start: 2, end: 4) && options.videoRange(for: b) == VideoRange(start: 3)
              && options.videoRangeSelections.count == 2, "每个文件只记一个范围", into: &failures)
        check(options.processingOptions(for: [b]).videoRangeSelections.map(\.input) == [b], "任务只带自己素材的范围", into: &failures)
        check(options.validationIssue(for: .imageUpscale) == nil, "图片任务不受视频范围影响", into: &failures)
        check(ProcessingPreset(name: "范围", mode: .videoUpscale, options: options).options.videoRangeSelections.isEmpty, "预设不含范围", into: &failures)
        check(ProcessingPreset(name: "范围", mode: .videoUpscale, options: ProcessingOptions()).applying(to: options).videoRangeSelections == options.videoRangeSelections,
              "套用预设不改变各文件的范围", into: &failures)
        options.setVideoRange(VideoRange(), for: a)
        options.setVideoRange(nil, for: b)
        check(options.videoRangeSelections.isEmpty, "从头到片尾等于没有范围", into: &failures)

        for index in 0..<130 { options.setVideoRange(VideoRange(start: Double(index + 1)), for: URL(fileURLWithPath: "/tmp/\(index).mp4")) }
        check(options.videoRangeSelections.count == 128 && options.videoRangeSelections.first?.range.start == 3, "范围最多记 128 个文件，先丢最旧的", into: &failures)
        let copy = (try? JSONEncoder().encode(options)).flatMap { try? JSONDecoder().decode(ProcessingOptions.self, from: $0) }
        check(copy?.videoRangeSelections == options.videoRangeSelections, "范围随设置保存", into: &failures)
        check((try? JSONDecoder().decode(ProcessingOptions.self, from: Data("{\"scale\":2}".utf8)))?.videoRangeSelections == [], "旧设置没有范围", into: &failures)
    }

    private static func checkRangeChapters(into failures: inout [String]) {
        let chapters = [(0.0, 2.0, "前"), (2, 5, "中"), (5, 8, "后")].map { VideoChapter(start: $0.0, end: $0.1, tags: ["title": $0.2]) }
        let cut = chapters.compactMap { $0.cut(from: 2, to: 6) }
        check(cut == [VideoChapter(start: 0, end: 3, tags: ["title": "中"]), VideoChapter(start: 3, end: 4, tags: ["title": "后"])],
              "章节只留范围内的部分并从零计时", into: &failures)
        check(VideoChapter.ffmetadata([VideoChapter(start: 0.5, end: 1, tags: ["title": "a=b;#\\c\nd"])])
              == ";FFMETADATA1\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=500\nEND=1000\ntitle=a\\=b\\;\\#\\\\c\\\nd\n", "章节标题中的特殊字符会转义", into: &failures)
    }
}
