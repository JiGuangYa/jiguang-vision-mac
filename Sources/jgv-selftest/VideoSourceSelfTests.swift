import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoSourceTests(into failures: inout [String]) {
        runOrientationTests(into: &failures)
        runVariableFrameRateTests(into: &failures)
        runVideoColorTests(into: &failures)
        runVideoExtractionTests(into: &failures)
        runVideoDedupePlanningTests(into: &failures)
    }

    /// Splitting a video must not move anything: every doubled picture lies
    /// between the same two drawings, equally far along, as without parts.
    private static func runVideoDedupePlanningTests(into failures: inout [String]) {
        /// `drawings` numbers the drawing that every frame shows.
        func places(_ drawings: [Int], splitAt borders: [Int]) -> [String]? {
            var handover: AnimationKeyframes.Handover?
            var result: [String] = []
            for (part, (start, end)) in zip([0] + borders, borders + [drawings.count]).enumerated() {
                let first = handover?.frame ?? 0
                let frames = (part > 0 ? [first] : []) + Array(start..<end)
                let changed = Set(frames.indices.filter { $0 == 0 || drawings[frames[$0]] != drawings[frames[$0 - 1]] })
                guard let keys = AnimationKeyframes(frames: frames, changed: changed, leadingRunStart: handover?.runStart) else { return nil }
                handover = keys.handover
                let last = end == drawings.count ? end : keys.handover.frame
                for output in (first * 5)..<(last * 5) where output % 2 == 0 {
                    let (key, phase) = keys.place(numerator: Int64(output), denominator: 5)
                    let here = drawings[keys.keyFrames[key]]
                    let next = key + 1 < keys.keyFrames.count ? drawings[keys.keyFrames[key + 1]] : here
                    // Between two equal pictures the way along does not matter.
                    result.append(here == next || phase == 0 ? "\(here)" : "\(here)→\(next) \(Int((phase * 1000).rounded()))")
                }
            }
            return result
        }
        func onTwos(_ count: Int, shift: Int) -> [Int] { (0..<count).map { ($0 + shift) / 2 } }
        func pause(_ length: Int, from start: Int) -> [Int] {
            (0..<80).map { $0 < start ? $0 / 2 : $0 < start + length ? 1000 : 1001 + ($0 - start - length) / 2 }
        }
        var cases: [(String, [Int])] = [
            ("一组画面从分段处开始", onTwos(80, shift: 0)), ("一组画面被分段切开", onTwos(80, shift: 1)),
            ("三张一组", (0..<80).map { $0 / 3 }), ("三张一组，错开一张", (0..<80).map { ($0 + 1) / 3 }),
            ("四张一组", (0..<80).map { ($0 + 2) / 4 }), ("没有重复", Array(0..<80)), ("整段静止", Array(repeating: 7, count: 80)),
        ]
        for start in [30, 34, 36, 38, 39] { cases.append(("停顿 \(start) 起", pause(9, from: start))) }
        for (name, drawings) in cases {
            let whole = places(drawings, splitAt: [])
            check(whole != nil && places(drawings, splitAt: [40]) == whole && places(drawings, splitAt: [25, 51]) == whole,
                  "动画去重复帧：\(name)，分段与不分段结果相同", into: &failures)
        }
        let twos = AnimationKeyframes(frames: Array(0..<20), changed: Set(stride(from: 0, to: 20, by: 2)), leadingRunStart: nil)
        check(twos?.keyFrames == Array(stride(from: 0, to: 20, by: 2)) && twos?.mergedCount == 10
              && twos?.place(numerator: 3, denominator: 1).phase == 0.5
              && twos?.pairs(cutAt: [7]) == [3], "动画去重复帧：关键画面、相位与切镜位置", into: &failures)
        let rare = AnimationKeyframes(frames: Array(0..<40), changed: Set(0..<40).subtracting([9]), leadingRunStart: nil)
        check(rare?.mergedCount == 0 && rare?.keyFrames.count == 40, "动画去重复帧：偶尔一次重复不合并", into: &failures)
    }

    private static func runOrientationTests(into failures: inout [String]) {
        // Rows of the display matrix as FFmpeg writes them for
        // `-display_rotation` 0/90/180/270 with and without `-display_hflip`.
        let one = 65_536.0
        let cases: [(name: String, matrix: [Double], expected: VideoOrientation, filter: String?)] = [
            ("无旋转", [one, 0, 0, 0, one], .upright, nil),
            ("水平镜像", [-one, 0, 0, 0, one], .mirroredHorizontally, "hflip"),
            ("垂直镜像", [one, 0, 0, 0, -one], .mirroredVertically, "vflip"),
            ("180°", [-one, 0, 0, 0, -one], .rotated180, "hflip,vflip"),
            ("顺时针 90°", [0, one, 0, -one, 0], .clockwise, "transpose=clock"),
            ("逆时针 90°", [0, -one, 0, one, 0], .counterclockwise, "transpose=cclock"),
            ("顺时针 90° 加镜像", [0, -one, 0, -one, 0], .clockwiseMirrored, "transpose=clock_flip"),
            ("逆时针 90° 加镜像", [0, one, 0, one, 0], .counterclockwiseMirrored, "transpose=cclock_flip"),
        ]
        for item in cases {
            let orientation = VideoOrientation(displayMatrix: item.matrix)
            check(orientation == item.expected && orientation.filter == item.filter
                  && orientation.swapsDimensions == (item.filter?.hasPrefix("transpose") ?? false),
                  "视频方向标记：\(item.name)", into: &failures)
        }
        let tilted = VideoOrientation(displayMatrix: [46_341, 46_341, 0, -46_341, 46_341])
        check(tilted == .arbitrary(degrees: 45) && !tilted.swapsDimensions
              && VideoOrientation(displayMatrix: []) == .upright
              && VideoOrientation(displayMatrix: [0, 0, 0, 0, 0]) == .upright
              && VideoOrientation(displayMatrix: [.nan, 0, 0, 0, 1]) == .upright,
              "视频方向标记：任意角度单列，残缺矩阵按无旋转处理", into: &failures)
        check(VideoSourceTraits.pixelAspect("16:11", swapped: false) == (16, 11)
              && VideoSourceTraits.pixelAspect("16:11", swapped: true) == (11, 16)
              && VideoSourceTraits.pixelAspect("0:1", swapped: false) == (1, 1)
              && VideoSourceTraits.pixelAspect(nil, swapped: true) == (1, 1),
              "像素比例随画面方向交换，未知比例按方形像素处理", into: &failures)
    }

    private static func runVariableFrameRateTests(into failures: inout [String]) {
        func times(_ rate: Double, _ count: Int, from start: Double = 0) -> [Double] {
            (0..<count).map { start + Double($0) / rate }
        }
        func rate(_ times: [Double], is expected: Double) -> Bool {
            VariableFrameTimeline.frameRate(for: times).map { abs($0 - expected) < 1e-9 } == true
        }
        let milliseconds = times(30, 300).map { ($0 * 1_000).rounded() / 1_000 }
        let recording = times(30, 60) + times(30, 60, from: 62)
        let jittered = times(30, 301).enumerated().map { $0.element + [0, 0.004, -0.003, 0.006][$0.offset % 4] }
        let dropping = times(60, 600).enumerated().filter { $0.offset % 5 != 0 }.map(\.element)
        check(rate(milliseconds, is: 30) && rate(times(25, 300), is: 25) && rate(times(24_000.0 / 1_001, 200), is: 24_000.0 / 1_001)
              && rate(times(30_000.0 / 1_001, 200), is: 30_000.0 / 1_001),
              "可变帧率重建：识别毫秒取整的 30 fps 与 NTSC 帧率", into: &failures)
        var irregular: [Double] = [0]
        for index in 0..<600 { irregular.append(irregular[index] + [0.017, 0.049, 0.018, 0.033, 0.026][index % 5]) }
        check(rate(irregular, is: 60),
              "可变帧率重建：快慢不均的录屏取能留住快动作的帧率", into: &failures)
        check(rate(recording, is: 30) && rate(jittered, is: 30) && rate(dropping, is: 60),
              "可变帧率重建：长静止、抖动和丢帧都不改变真实帧率", into: &failures)
        check(rate(times(14.4, 100), is: 15) && rate(times(5, 20), is: 10) && rate(times(40, 100), is: 48)
              && VariableFrameTimeline.frameRate(for: [1]) == nil,
              "可变帧率重建：非标准帧率取更高的常用档，不丢画面", into: &failures)
        check(VariableFrameTimeline.constantFrameRate(of: times(25, 100), reported: 50) == 25
              && VariableFrameTimeline.constantFrameRate(of: jittered, reported: 30) == 30
              && VariableFrameTimeline.constantFrameRate(of: recording, reported: 30) == nil,
              "时间戳均匀的视频仍按恒定帧率处理", into: &failures)

        guard let timeline = VariableFrameTimeline(timestamps: recording.reversed() + [recording[3]], endTime: 64) else {
            check(false, "可变帧率时间轴可以建立", into: &failures)
            return
        }
        // The pause runs from 59/30 s to 62 s: grid frames 60...1859 repeat it.
        check(timeline.frameCount == 1_920 && timeline.timestamps.count == 120
              && abs(timeline.seekTime(beforeFrame: 1_800) - (57.0 / 30 - 0.001)) < 1e-9
              && timeline.seekTime(beforeFrame: 0) == timeline.timestamps[0] - 0.001,
              "可变帧率时间轴：静止段从它真正显示的那一帧开始解码", into: &failures)
        check(abs(timeline.longestPause(from: 0, duration: 64) - (62 - 59.0 / 30)) < 1e-6
              && timeline.longestPause(from: 0, duration: 1) < 0.04
              && abs(timeline.longestPause(from: 10, duration: 20) - 20) < 1e-6,
              "可变帧率时间轴：给出源片自身的静止时长", into: &failures)
        check(VariableFrameTimeline(timestamps: [0, 0, 0], endTime: 1) == nil
              && VariableFrameTimeline(timestamps: [0, 1e12], endTime: 1e12) == nil,
              "可变帧率时间轴：拒绝重复或失控的时间戳", into: &failures)

        let packets = MediaProcessor.visibleFrameTimes(inPacketList: "0.000000,KD_\n0.033333,_D_\n0.066667,K__\n0.100000,___\n")
        let broken = MediaProcessor.visibleFrameTimes(inPacketList: "0.0,K__\nN/A,___\n")
        check(packets.times == [0.066667, 0.1] && packets.untimedCount == 0 && broken.untimedCount == 1,
              "裁剪视频只统计可见帧，缺时间戳的帧单独计数", into: &failures)
    }

    private static func runVideoColorTests(into failures: inout [String]) {
        func color(_ format: String = "yuv420p", _ matrix: String? = nil, _ primaries: String? = nil, _ transfer: String? = nil,
                   range: String? = nil, size: (Int, Int) = (1920, 1080), peak: Double? = nil) -> VideoColorTraits {
            VideoColorTraits(pixelFormat: format, bitDepth: 0, matrix: matrix, primaries: primaries, transfer: transfer,
                             range: range, width: size.0, height: size.1, peakNits: peak)
        }
        check(color("yuv420p", "bt709", "bt709", "bt709").extractionFilter == nil
              && color("yuv420p", "bt709").extractionFilter == nil
              && color("rgb24").extractionFilter == nil
              && color().extractionFilter == "setparams=colorspace=bt709"
              && color("yuv420p", "unknown", "reserved", "unknown").extractionFilter == "setparams=colorspace=bt709",
              "Rec.709 视频不做颜色换算，无标记的高清视频只补上矩阵", into: &failures)
        let small = color(size: (640, 480)), motionJPEG = color("yuvj420p", "bt470bg")
        check(small.extractionFilter == "setparams=colorspace=smpte170m"
              && color(size: (1080, 1920)).effectiveMatrix == "bt709"
              && color("yuv420p", "smpte170m").effectivePrimaries == "smpte170m"
              && color("yuv420p", "bt470bg").effectivePrimaries == "bt470bg"
              && motionJPEG.effectivePrimaries == "bt709" && motionJPEG.effectiveRange == "pc",
              "缺失的颜色标记按标清、高清与相机惯例补全", into: &failures)
        check(small.conversionSummary == nil && color("yuv420p", "smpte170m").conversionSummary == nil
              && color("yuv420p10le", "bt709", "bt709", "bt709").conversionSummary == "10-bit → 8-bit"
              && color("yuv420p", "bt709", "smpte432", "bt709").conversionSummary == "广色域 → Rec.709"
              && color("yuv420p10le", "bt2020nc", "bt2020", "smpte2084").conversionSummary == "HDR（PQ）→ SDR"
              && color("p010le", "bt2020nc", "bt2020", "arib-std-b67").conversionSummary == "HDR（HLG）→ SDR",
              "颜色转换说明区分位深、广色域与 HDR", into: &failures)
        let untagged = color("yuv420p10le", "bt2020nc", "bt2020")
        let stripped = color("yuv420p10le", "bt2020nc", "bt2020", "unknown", peak: 1_000)
        let stop = VideoInputHandling(hdr: .stop)
        check(untagged.dynamicRange == .sdr && untagged.conversionSummary?.contains("没有标明亮度曲线") == true
              && stop.rejection(of: VideoSourceTraits(color: untagged))?.contains("可能是 HDR") == true
              && VideoInputHandling().rejection(of: VideoSourceTraits(color: untagged)) == nil,
              "没有亮度曲线标记的 10-bit BT.2020 按 SDR 处理并说明，选择停止 HDR 时不处理", into: &failures)
        check(stripped.dynamicRange == .pq && stripped.effectiveTransfer == "smpte2084"
              && stripped.extractionFilter?.contains("color_trc=smpte2084") == true
              && stripped.conversionSummary == "HDR（PQ）→ SDR"
              && stop.rejection(of: VideoSourceTraits(color: stripped)) != nil,
              "保留 HDR10 亮度信息但丢了曲线标记的视频仍按 PQ 转换", into: &failures)
        check(["bt709", "bt2020-10"].allSatisfy { color("yuv420p10le", "bt2020nc", "bt2020", $0).conversionSummary == "广色域 → Rec.709" }
              && color("yuv420p", "bt2020nc", "bt2020").conversionSummary == "广色域 → Rec.709"
              && stop.rejection(of: VideoSourceTraits(color: color("yuv420p10le", "bt2020nc", "bt2020", "bt2020-10"))) == nil
              && color("yuv420p10le", "bt709", "bt709", nil, peak: 100).dynamicRange == .sdr,
              "标明 SDR 曲线的 BT.2020 和 10-bit Rec.709 不受影响", into: &failures)
        func turnNote(_ degrees: Double) -> String? {
            VideoSourceTraits(orientation: .arbitrary(degrees: degrees)).conversionSummaries(fieldOrder: nil).first
        }
        check(turnNote(45) == "旋转标记（顺时针 45°）→ 直接写入画面" && turnNote(315) == "旋转标记（逆时针 45°）→ 直接写入画面",
              "任意角度旋转说明方向", into: &failures)
        let bitDepths: [(String, Int)] = [
            ("yuv420p", 8), ("nv12", 8), ("yuv420p10le", 10), ("p010le", 10), ("yuv422p12be", 12),
            ("gbrp10le", 10), ("gray16le", 16), ("yuva444p10le", 10), ("rgb48le", 16), ("yuv410p", 8), ("p210le", 10),
        ]
        check(bitDepths.allSatisfy { color($0.0).bitDepth == $0.1 }, "从像素格式识别位深", into: &failures)
        let pq = color("yuv420p10le", "bt2020nc", "bt2020", "smpte2084", peak: 1_000).extractionFilter ?? ""
        check(pq.contains("transfer=linear:npl=203") && pq.contains("tonemap=mobius:desat=0:peak=4.9261")
              && pq.hasSuffix("format=gbrp")
              && color("yuv420p10le", "bt2020nc", "bt2020", "smpte2084", peak: 1e9).extractionFilter?.contains("peak=49.2611") == true,
              "HDR 以 203 尼特为基准白压缩高光，离谱的峰值会被限制", into: &failures)

        let text = """
        [Parsed_idet_0 @ 0x1] Single frame detection: TFF:    40 BFF:     0 Progressive:     0 Undetermined:    10
        [Parsed_idet_0 @ 0x1] Multi frame detection: TFF:    48 BFF:     1 Progressive:     2 Undetermined:     0
        """
        check(MediaProcessor.idetTotals(in: text) == (48, 1, 2) && MediaProcessor.idetTotals(in: "无") == (0, 0, 0)
              && VideoFieldOrder.detected(topFirst: 48, bottomFirst: 1, progressive: 2) == .topFirst
              && VideoFieldOrder.detected(topFirst: 0, bottomFirst: 9, progressive: 150) == .bottomFirst
              && VideoFieldOrder.detected(topFirst: 2, bottomFirst: 0, progressive: 0) == nil
              && VideoFieldOrder.detected(topFirst: 4, bottomFirst: 0, progressive: 250) == nil,
              "隔行判断以真实画面为准，误标的逐行视频保持原样", into: &failures)
    }

    private static func runVideoExtractionTests(into failures: inout [String]) {
        func probe(_ source: VideoSourceTraits, fps: Double = 30, frames: Int = 300) -> MediaProbe {
            MediaProbe(width: 96, height: 64, fps: fps, duration: Double(frames) / fps, frameCount: frames, audioStreamCount: 0, source: source)
        }
        func arguments(_ source: VideoSourceTraits, chunk index: Int = 0, of count: Int = 2, field: VideoFieldOrder? = nil, frames: Int = 300) -> [String] {
            guard let chunk = MediaProcessor.videoChunkFrameRange(index: index, chunkCount: count, framesPerChunk: 150) else { return [] }
            return MediaProcessor.videoChunkExtractionArguments(
                input: URL(fileURLWithPath: "/tmp/in.mp4"), chunk: chunk, probe: probe(source, frames: frames), fieldOrder: field,
                outputDirectory: URL(fileURLWithPath: "/tmp/out")
            )
        }
        func filter(_ arguments: [String]) -> String? {
            arguments.firstIndex(of: "-vf").map { arguments[$0 + 1] }
        }
        let plain = arguments(VideoSourceTraits(), of: 1)
        check(filter(plain) == nil && !plain.contains("-noautorotate") && !plain.contains("-frames:v")
              && filter(arguments(VideoSourceTraits()))?.hasPrefix("trim=end=") == true,
              "普通视频的提取参数不含任何转换", into: &failures)
        let rotated = VideoSourceTraits(orientation: .clockwise)
        let interlaced = arguments(rotated, field: .topFirst)
        check(filter(arguments(rotated, of: 1)) == nil && interlaced.contains("-noautorotate")
              && filter(interlaced)?.hasPrefix("bwdif=mode=send_frame:parity=tff:deint=all,trim=") == true
              && filter(interlaced)?.hasSuffix("transpose=clock") == true,
              "旋转由 FFmpeg 处理；隔行视频先合并场再转正", into: &failures)
        let coverFirst = arguments(VideoSourceTraits(streamOrdinal: 1))
        check(coverFirst.contains("0:v:1"), "封面图排在前面时提取真正的视频轨", into: &failures)

        let recording = (0..<60).map { Double($0) / 30 } + (0..<60).map { 8 + Double($0) / 30 }
        if let timeline = VariableFrameTimeline(timestamps: recording, endTime: 10) {
            let source = VideoSourceTraits(timeline: timeline)
            let first = arguments(source, chunk: 0), last = arguments(source, chunk: 1)
            check(filter(first)?.contains("fps=30:start_time=0") == true && filter(first)?.contains("tpad") == false
                  && first.contains("-frames:v") && first.contains("150") && !first.contains("-ss")
                  && filter(last)?.contains("start_time=5") == true && filter(last)?.contains("tpad=stop=-1:stop_mode=clone") == true
                  && last.contains("-ss") && filter(last)?.contains("trim") == false,
                  "可变帧率视频按统一网格分段，末段补足到片尾", into: &failures)
        } else {
            check(false, "可变帧率视频按统一网格分段，末段补足到片尾", into: &failures)
        }

        var traits = VideoSourceTraits(orientation: .clockwise, pixelAspectWidth: 11, pixelAspectHeight: 16, isFlaggedInterlaced: true)
        check(traits.conversionSummaries(fieldOrder: .topFirst) == ["旋转标记 → 直接写入画面", "像素比例 11:16 → 成品保持相同显示比例", "隔行 → 逐行"],
              "处理前列出当前素材的转换", into: &failures)
        traits = VideoSourceTraits()
        check(traits.conversionSummaries(fieldOrder: nil).isEmpty, "普通视频没有转换说明", into: &failures)
        let main: [String: Any] = ["codec_type": "video", "disposition": ["attached_pic": 0]]
        let cover: [String: Any] = ["codec_type": "video", "disposition": ["attached_pic": 1]]
        let phoneData: [String: Any] = ["codec_type": "data", "codec_tag_string": "mebx"]
        let timecode: [String: Any] = ["codec_type": "data", "codec_tag_string": "tmcd"]
        check(VideoSourceTraits.omittedStreams(in: [main, phoneData, ["codec_type": "audio"]]).isEmpty, "手机视频的数据轨不提示", into: &failures)
        check(VideoSourceTraits.omittedStreams(in: [cover, main, main, timecode]) == ["封面图", "另外 1 条视频轨", "时间码轨"], "说明成品不带的轨道", into: &failures)

        var options = ProcessingOptions()
        options.videoInputHandling = VideoInputHandling(deinterlace: .off, hdr: .stop)
        let restored = (try? JSONEncoder().encode(options)).flatMap { try? JSONDecoder().decode(ProcessingOptions.self, from: $0) }
        let older = try? JSONDecoder().decode(ProcessingOptions.self, from: Data("{}".utf8))
        let partial = try? JSONDecoder().decode(VideoInputHandling.self, from: Data(#"{"hdr":"stop"}"#.utf8))
        check(restored?.videoInputHandling == options.videoInputHandling
              && older?.videoInputHandling == VideoInputHandling()
              && partial == VideoInputHandling(deinterlace: .automatic, hdr: .stop),
              "隔行与 HDR 设置可保存，旧设置使用默认值", into: &failures)
    }
}
