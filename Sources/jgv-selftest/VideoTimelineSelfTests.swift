import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoTimelineTests(into failures: inout [String]) async {
        func probe(video: Double, container: Double = 0, starts: [Double], durations: [Double],
                   estimated: Set<Int> = []) -> MediaProbe {
            MediaProbe(
                width: 64, height: 48, fps: 24, duration: 10, frameCount: 240, audioStreamCount: starts.count,
                videoStartTime: video, containerStartTime: container,
                audioStreamDurations: durations, audioStreamStartTimes: starts, estimatedAudioDurationIndices: estimated
            )
        }

        let early = probe(video: 1, starts: [0], durations: [11])
        let clipped = probe(video: 1, starts: [0], durations: [10])
        check(MediaProcessor.audioTimelineIssue(input: early, output: early) == nil,
              "视频 1 秒起、音轨 0 秒起，完整 11 秒音轨通过验收", into: &failures)
        check(MediaProcessor.audioTimelineIssue(input: early, output: clipped)?.contains("时长漂移") == true,
              "视频延后 1 秒时识别被误截到 10 秒的音轨", into: &failures)
        let estimated = probe(video: 1, starts: [0], durations: [11], estimated: [0])
        check(MediaProcessor.audioTimelineIssue(input: estimated, output: clipped) == nil
              && MediaProcessor.audioTimelineIssue(input: estimated, output: early) == nil,
              "R2-02 画面晚 1 秒，容器兜底 11 秒时接受 10 秒或 11 秒音轨", into: &failures)
        let between = probe(video: 1, starts: [0], durations: [10.5])
        let moved = probe(video: 1, starts: [0.3], durations: [10])
        check(MediaProcessor.audioTimelineIssue(input: estimated, output: between)?.contains("时长漂移") == true
              && MediaProcessor.audioTimelineIssue(input: estimated, output: moved)?.contains("起点漂移") == true,
              "R2-02 拒绝同时超出两种时长容差的结果，起点漂移仍单独检查", into: &failures)
        let mixed = probe(video: 1, starts: [0, 0], durations: [11, 11], estimated: [0])
        let bothTen = probe(video: 1, starts: [0, 0], durations: [10, 10])
        check(MediaProcessor.audioTimelineIssue(input: mixed, output: bothTen)?.contains("第 2 条音轨时长漂移") == true,
              "R2-02 第一轨兜底不放宽第二轨明确的 11 秒时长", into: &failures)
        let overrun = probe(video: 1, starts: [0], durations: [13])
        check(MediaProcessor.audioTimelineIssue(input: overrun, output: early) == nil,
              "提前开始的长音轨按视频尾部裁切", into: &failures)
        let late = probe(video: 0, starts: [2], durations: [10])
        let trimmed = probe(video: 0, starts: [2], durations: [8])
        check(MediaProcessor.audioTimelineIssue(input: late, output: trimmed) == nil
              && MediaProcessor.audioTimelineIssue(input: late, output: late)?.contains("时长漂移") == true,
              "晚两秒开始的音轨只能占用剩余八秒", into: &failures)
        let normal = probe(video: 0, starts: [0], durations: [10])
        let short = probe(video: 0, starts: [0], durations: [4])
        check(MediaProcessor.audioTimelineIssue(input: normal, output: normal) == nil
              && MediaProcessor.audioTimelineIssue(input: normal, output: short)?.contains("时长漂移") == true
              && MediaProcessor.audioTimelineIssue(input: short, output: short) == nil,
              "无偏移时保留普通音轨、短音轨和真实截断的判定", into: &failures)
        let multi = probe(video: 1, starts: [0, 3, 0.5], durations: [11, 12, 4])
        let shifted = probe(video: 6, container: 5, starts: [5, 8, 5.5], durations: [11, 8, 4])
        let drifted = probe(video: 6, container: 5, starts: [5, 8, 5.5], durations: [11, 7, 4])
        check(MediaProcessor.audioTimelineIssue(input: multi, output: shifted) == nil
              && MediaProcessor.audioTimelineIssue(input: multi, output: drifted)?.contains("第 2 条音轨时长漂移") == true,
              "非零容器起点下逐条验收提前、延后和短音轨", into: &failures)
        let onBoundary = probe(video: 0, starts: [0.25], durations: [4])
        let offBoundary = probe(video: 0, starts: [0.251], durations: [4])
        check(MediaProcessor.audioTimelineIssue(input: short, output: onBoundary) == nil
              && MediaProcessor.audioTimelineIssue(input: short, output: offBoundary)?.contains("起点漂移") == true,
              "音轨相对起点漂移超过 0.25 秒才拒绝", into: &failures)

        for clock in ["inf:00:00", "1e300:00:00", "999999999999:59:59"] {
            check(MediaProcessor.parseClockDuration(clock) == nil, "拒绝异常时长 \(clock)", into: &failures)
        }
        let ends = MediaProcessor.trackEnds(inPacketList: """
        0,4.875000,0.041000,K__
        0,4.958000,0.041000,___
        0,4.917000,0.041000,___
        0,5.000000,0.041000,_D_
        1,9.750000,N/A,K__
        1,9.950000,N/A,___
        1,9.850000,N/A,___
        1,9.900000,N/A,___
        2,N/A,N/A,K__
        3,1.000000,0.500000,K__,
        """)
        check(ends.count == 3 && abs((ends[0] ?? 0) - 4.999) < 1e-9 && abs((ends[1] ?? 0) - 10) < 1e-9 && ends[3] == 1.5,
              "各轨终点取显示时间最晚的可见数据包，缺少时长时沿用前一间隔", into: &failures)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-audit-\(UUID())")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let missing = directory.appendingPathComponent("missing.mp4")
            for (fps, frames, name) in [(Double.infinity, nil, "无穷帧率"), (1e300, 1, "超大帧率"), (24, Int.min, "极小帧数")] {
                let rejected: Bool
                do {
                    try await MediaProcessor().auditVideoOutput(
                        input: missing, output: missing, expectedScale: 1, expectedFPS: fps, expectedFrameCount: frames
                    )
                    rejected = false
                } catch ProcessorError.invalidOptions {
                    rejected = true
                } catch {
                    rejected = false
                }
                check(rejected, "核心验收在读文件前拒绝\(name)", into: &failures)
            }
            let ffprobe = directory.appendingPathComponent("stub-ffprobe")
            try "#!/bin/sh\nexec /bin/cat \"$0.json\"\n".write(to: ffprobe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ffprobe.path)
            try await checkProbeNumbers(ffprobe: ffprobe, into: &failures)
            try await checkVideoEstimateWorkloads(ffprobe: ffprobe, into: &failures)
            try await checkVideoCLI(in: directory, into: &failures)
        } catch {
            check(false, "视频验收自检夹具：\(error.localizedDescription)", into: &failures)
        }
    }

    private static func checkProbeNumbers(ffprobe: URL, into failures: inout [String]) async throws {
        let processor = MediaProcessor()
        let input = ffprobe.deletingLastPathComponent().appendingPathComponent("stub.mp4")
        func read(_ video: [String: Any], audio: [String: Any] = [:], format: [String: Any] = [:]) async throws -> MediaProbe {
            var streams = [video.merging(["codec_type": "video"]) { _, new in new }]
            if !audio.isEmpty { streams.append(audio.merging(["codec_type": "audio"]) { _, new in new }) }
            let json = try JSONSerialization.data(withJSONObject: ["streams": streams, "format": format])
            try json.write(to: ffprobe.appendingPathExtension("json"))
            return try await processor.probe(input, ffprobe: ffprobe)
        }

        // Keep the fixtures under four frames so no timestamp sample is needed.
        let base: [String: Any] = ["width": 64, "height": 48, "avg_frame_rate": "24", "duration": "0.125"]
        let delayedVideo: [String: Any] = ["duration": "10", "start_time": "1", "nb_frames": "3"]
        let container = ["duration": "11"]
        let estimated = try await read(delayedVideo, audio: ["start_time": "0"], format: container)
        let tagged = try await read(delayedVideo, audio: ["start_time": "0", "tags": ["DURATION": "00:00:11.000"]])
        let ten = try await read(delayedVideo, audio: ["start_time": "0", "duration": "10"])
        let eleven = try await read(delayedVideo, audio: ["start_time": "0", "duration": "11"])
        check(estimated.audioStreamDurations == [11]
              && MediaProcessor.audioTimelineIssue(input: estimated, output: ten) == nil
              && MediaProcessor.audioTimelineIssue(input: eleven, output: ten)?.contains("时长漂移") == true
              && MediaProcessor.audioTimelineIssue(input: tagged, output: ten)?.contains("时长漂移") == true,
              "R2-02 探针区分容器兜底与 duration、DURATION 标签明确报告的 11 秒时长", into: &failures)
        let late = try await read(["duration": "10", "nb_frames": "3"], audio: ["start_time": "2"])
        let trimmed = try await read(["duration": "10", "nb_frames": "3"], audio: ["start_time": "2", "duration": "8"])
        check(MediaProcessor.audioTimelineIssue(input: late, output: late) == nil
              && MediaProcessor.audioTimelineIssue(input: late, output: trimmed) == nil,
              "R2-02 晚起音轨用视频时长兜底时兼容两种截止点", into: &failures)

        let finite: [(String, [String: Any], Int, Bool)] = [
            ("零时长", ["duration": "0"], 1, false),
            ("零帧率", ["avg_frame_rate": "0/1"], 1, false),
            ("零宽和负高", ["width": 0, "height": -1], 3, false),
            ("负时长", ["duration": "-2"], 1, false),
            ("负帧率", ["avg_frame_rate": "-24"], 1, false),
            ("低于验收参数下限的有限帧率", ["avg_frame_rate": "1e-7"], 1, false),
            ("不可解析的帧数", ["nb_frames": "bad"], 3, false),
            ("负帧数", ["nb_frames": "-1"], 3, false),
            ("超出 Int 的帧数字符串", ["nb_frames": "9223372036854775808"], 3, false),
            ("超过验收参数上限的报告帧数", ["duration": "0", "nb_frames": "2147483648"], 2_147_483_648, true),
            ("明确报告的帧数优先于越界估算", ["duration": "100000000", "nb_frames": "2"], 2, true),
        ]
        for (name, fields, frames, reported) in finite {
            let video = base.merging(fields) { _, new in new }
            do {
                let result = try await read(video)
                check(result.frameCount == frames && result.frameCountIsReported == reported
                      && result.width == video["width"] as? Int && result.height == video["height"] as? Int
                      && result.duration == Double(video["duration"] as? String ?? "")
                      && result.fps == MediaProcessor.parseRate(video["avg_frame_rate"] as? String ?? ""),
                      "探针保留\(name)，帧数 \(frames)，报告值 \(reported)", into: &failures)
            } catch {
                check(false, "探针保留\(name)：\(error.localizedDescription)", into: &failures)
            }
        }
        let missing = try? await read([:])
        check(missing?.width == 0 && missing?.height == 0 && missing?.duration == 0 && missing?.fps == 0
              && missing?.frameCount == 1 && missing?.frameCountIsReported == false,
              "探针保留缺失宽高、帧率和时长的零值，估算为 1 帧", into: &failures)

        let unsafe: [(String, [String: Any], [String: Any], [String: Any])] = [
            ("非有限帧率", ["avg_frame_rate": "inf"], [:], [:]),
            ("放大后将溢出的宽度", ["width": Int.max], [:], [:]),
            ("非有限时长", ["duration": "nan"], [:], [:]),
            ("超大时长", ["duration": "1e300"], [:], [:]),
            ("超大时长标签", ["duration": "N/A", "tags": ["DURATION": "1e300:00:00"]], [:], [:]),
            ("超出范围的估算帧数", ["duration": "100000000"], [:], [:]),
            ("非有限画面起点", ["start_time": "nan"], [:], [:]),
            ("非有限音轨起点", [:], ["start_time": "inf"], [:]),
            ("非有限容器起点", [:], [:], ["start_time": "-inf"]),
            ("非有限音轨时长", [:], ["duration": "nan"], [:]),
            ("超大音轨时长", [:], ["duration": "1e300"], [:]),
            ("超大容器时长", [:], [:], ["duration": "1e300"]),
        ]
        for (name, video, audio, format) in unsafe {
            do {
                _ = try await read(base.merging(video) { _, new in new }, audio: audio, format: format)
                check(false, "探针未拒绝\(name)", into: &failures)
            } catch {
                let message = error.localizedDescription
                let summary = DiagnosticPrivacy.safeFailureSummary(message)
                check(message.contains("分辨率、帧率或时长无效") && summary.contains("请先转换为常规视频格式"),
                      "探针拒绝\(name)：\(message) → \(summary)", into: &failures)
            }
        }
    }

    private static func checkVideoCLI(in directory: URL, into failures: inout [String]) async throws {
        let cli = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("jgv-cli")
        guard FileManager.default.isExecutableFile(atPath: cli.path) else {
            print("跳过 CLI 参数和视频验收自检：同目录未构建 jgv-cli")
            return
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin"
        environment["JGV_RESOURCES_DIR"] = directory.path
        func run(_ arguments: [String], expectingError: String? = nil) throws {
            let child = Process()
            child.executableURL = cli
            child.currentDirectoryURL = directory
            child.environment = environment
            child.arguments = arguments
            let pipe = Pipe()
            child.standardError = pipe
            child.standardOutput = pipe
            try child.run()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            child.waitUntilExit()
            let passed = if let expectingError {
                child.terminationStatus != 0 && text.contains("错误：\(expectingError)")
            } else {
                child.terminationStatus == 0 && text.contains("视频审计通过")
            }
            let exited = child.terminationReason == .exit
            let detail = exited && passed ? "" : " [\(exited ? "退出" : "信号") \(child.terminationStatus)] \(text.prefix(160))"
            check(exited && passed, "CLI \(arguments.joined(separator: " "))\(detail)", into: &failures)
        }

        for (flag, value) in [("--fps-factor", "abc"), ("--chunk-gb", "abc"), ("--chunk-gb", "inf"),
                              ("--tile", "abc"), ("--tile", String(Int.max)), ("--scale", "0")] {
            try run(["enhance", "missing.mp4", flag, value], expectingError: "\(flag) 必须")
        }
        try run(["image", "missing.png", "--ai-strength", "nan"], expectingError: "--ai-strength 必须")
        try run(["image", "missing.png", "--engine", "generative", "--seed", "abc"], expectingError: "--seed 必须")
        try run(["compare-engines", "missing.png", "--seed", "abc", "--seed", "42"], expectingError: "--seed 必须")
        for command in [
            ["image", "missing.png"], ["image", "missing.png", "--engine", "generative"],
            ["batch-image", "missing.png", "--"], ["compare", "missing.png"],
            ["compare-engines", "missing.png"], ["audit-image", "missing.png", "output.png"],
        ] {
            try run(command + ["--strip-metadata"], expectingError: "图片任务暂不支持 --strip-metadata")
        }

        let source = directory.appendingPathComponent("source.mp4")
        let output = directory.appendingPathComponent("muxed.mp4")
        let audit = ["audit-video", source.lastPathComponent, output.lastPathComponent, "--expected-fps"]
        let tools = ToolLocator.discover()
        if let ffmpeg = tools.ffmpeg, let ffprobe = tools.ffprobe {
            // The two parent tools may come from different directories.
            // Present that exact pair as an isolated resource root for the CLI.
            let bin = directory.appendingPathComponent("tools", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("ffmpeg"), withDestinationURL: ffmpeg)
            try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("ffprobe"), withDestinationURL: ffprobe)
            try await makeAuditFixture(ffmpeg: ffmpeg, source: source, output: output, into: &failures)
            try run(audit + ["24"])
        } else {
            print("跳过 CLI 音画验收自检：本机未安装 FFmpeg / FFprobe")
        }
        for fps in ["inf", "1e300", "nan", "0"] {
            try run(audit + [fps], expectingError: "--expected-fps 必须")
        }
        for frames in [String(Int.min), "abc", "0", String(Int.max)] {
            try run(audit + ["24", "--expected-frames", frames], expectingError: "--expected-frames 必须")
        }
    }

    private static func makeAuditFixture(ffmpeg: URL, source: URL, output: URL, into failures: inout [String]) async throws {
        let segment = source.deletingLastPathComponent().appendingPathComponent("segment.mp4")
        let runner = ProcessRunner()
        let quiet = ["-hide_banner", "-loglevel", "error", "-y"]
        _ = try await runner.run(executable: ffmpeg, arguments: quiet + [
            "-itsoffset", "1", "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=24:duration=10",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=11",
            "-map", "0:v", "-map", "1:a", "-fps_mode", "passthrough",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", source.path,
        ])
        _ = try await runner.run(executable: ffmpeg, arguments: quiet + [
            "-i", source.path, "-an", "-vf", "setpts=PTS-STARTPTS", "-r", "24", "-fps_mode", "cfr",
            "-c:v", "libx264", "-bf", "0", "-pix_fmt", "yuv420p", segment.path,
        ])
        let processor = MediaProcessor()
        let input = try await processor.probe(source)
        _ = try await runner.run(executable: ffmpeg, arguments: processor.videoMuxArguments(
            videoInputArguments: ["-i", segment.path], originalInput: source, outputDuration: 10,
            videoStartOffset: MediaProcessor.muxVideoStartOffset(for: input),
            audioPlan: MediaProcessor.audioMuxPlan(for: input, bitrate: "128k"), preserveMetadata: true, output: output
        ))
        let result = try await processor.probe(output)
        check(abs(result.videoStartTime - 1) < 0.001 && abs(result.audioStreamStartTimes.first ?? -1) < 0.001
              && abs((result.audioStreamDurations.first ?? 0) - 11) < 0.05 && result.frameCount == 240,
              "封装夹具含延后 1 秒的 240 帧画面和完整 11 秒音轨", into: &failures)
    }
}
