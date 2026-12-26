import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoChunkTests(into failures: inout [String]) {
        func range(_ index: Int, of chunkCount: Int, framesPerChunk: Int) -> VideoChunkFrameRange? {
            MediaProcessor.videoChunkFrameRange(index: index, chunkCount: chunkCount, framesPerChunk: framesPerChunk)
        }

        let reproductionChunks = (0..<12).compactMap { range($0, of: 12, framesPerChunk: 8) }
        check(
            MediaProcessor.videoChunkCount(sourceFrameEstimate: 90, framesPerChunk: 8) == 12
                && reproductionChunks.count == 12
                && reproductionChunks.allSatisfy { $0.firstFrame == $0.index * 8 }
                && reproductionChunks.dropLast().allSatisfy { $0.frameCount == 8 && !$0.isFinal }
                && reproductionChunks.last?.firstFrame == 88
                && reproductionChunks.last?.isFinal == true,
            "视频按帧序号分段：非末段恰好 8 帧且首尾相接，末段读到流末尾",
            into: &failures
        )
        check(
            range(12, of: 12, framesPerChunk: 8) == nil
                && range(-1, of: 12, framesPerChunk: 8) == nil
                && range(0, of: 1, framesPerChunk: 0) == nil
                && range(2, of: 3, framesPerChunk: Int.max / 2 + 1) == nil
                && range(1, of: 2, framesPerChunk: Int.max) == nil,
            "越界或溢出的视频分段请求被拒绝",
            into: &failures
        )

        // Matroska and WebM store millisecond timestamps. Every frame must
        // land in exactly the chunk its index belongs to, while a cut placed
        // on the frame grid itself misplaces some of those rounded frames.
        func chunkOwners(
            fps: Double,
            frameCount: Int,
            framesPerChunk: Int,
            videoStartTime: Double,
            boundaryOffset: Double?
        ) -> [[Int]] {
            let chunkCount = MediaProcessor.videoChunkCount(
                sourceFrameEstimate: Double(frameCount),
                framesPerChunk: framesPerChunk
            )
            let chunks = (0..<chunkCount).compactMap { range($0, of: chunkCount, framesPerChunk: framesPerChunk) }
            func boundary(_ frame: Int) -> Double {
                guard let boundaryOffset else {
                    return MediaProcessor.videoChunkBoundaryTime(
                        beforeFrame: frame,
                        fps: fps,
                        videoStartTime: videoStartTime
                    )
                }
                return videoStartTime + (Double(frame) + boundaryOffset) / fps
            }
            return (0..<frameCount).map { frame in
                let timestamp = ((videoStartTime + Double(frame) / fps) * 1_000).rounded() / 1_000
                return chunks.filter { chunk in
                    let opens = chunk.firstFrame == 0 || timestamp >= boundary(chunk.firstFrame)
                    let closes = chunk.frameCount.map { timestamp < boundary(chunk.firstFrame + $0) } ?? true
                    return opens && closes
                }.map(\.index)
            }
        }
        var halfFrameBoundariesHold = true
        var gridBoundariesMisplaceFrames = true
        for fps in [24_000.0 / 1_001, 30_000.0 / 1_001, 30] {
            for (frameCount, framesPerChunk) in [(90, 8), (600, 8), (600, 137)] {
                for videoStartTime in [0, 0.007] {
                    let owners = chunkOwners(
                        fps: fps,
                        frameCount: frameCount,
                        framesPerChunk: framesPerChunk,
                        videoStartTime: videoStartTime,
                        boundaryOffset: nil
                    )
                    halfFrameBoundariesHold = halfFrameBoundariesHold
                        && owners.enumerated().allSatisfy { $0.element == [$0.offset / framesPerChunk] }
                }
            }
            let gridOwners = chunkOwners(
                fps: fps,
                frameCount: 600,
                framesPerChunk: 8,
                videoStartTime: 0,
                boundaryOffset: 0
            )
            gridBoundariesMisplaceFrames = gridBoundariesMisplaceFrames
                && gridOwners.enumerated().contains { $0.element != [$0.offset / 8] }
        }
        check(
            halfFrameBoundariesHold && gridBoundariesMisplaceFrames,
            "毫秒时间戳下 23.976/29.97/30 FPS 每帧恰好落入所属分段，整帧切点会错分",
            into: &failures
        )

        let input = URL(fileURLWithPath: "/tmp/clip.mkv")
        let frames = URL(fileURLWithPath: "/tmp/50%off/source", isDirectory: true)
        // AAC priming starts this Matroska container 21 ms before its video.
        let matroska = MediaProbe(
            width: 96, height: 64, fps: 30, duration: 20, frameCount: 600, audioStreamCount: 1,
            frameCountIsReported: false, videoStartTime: 0, containerStartTime: -0.021
        )
        func arguments(_ index: Int, of chunkCount: Int, framesPerChunk: Int, probe: MediaProbe) -> [String] {
            guard let chunk = range(index, of: chunkCount, framesPerChunk: framesPerChunk) else { return [] }
            return MediaProcessor.videoChunkExtractionArguments(
                input: input,
                chunk: chunk,
                probe: probe,
                outputDirectory: frames
            )
        }
        func value(after option: String, in arguments: [String]) -> String? {
            guard let index = arguments.firstIndex(of: option), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        func isInputSeek(_ arguments: [String]) -> Bool {
            guard let copyts = arguments.firstIndex(of: "-copyts"),
                  let seek = arguments.firstIndex(of: "-ss"),
                  let input = arguments.firstIndex(of: "-i") else { return false }
            return copyts < input && seek < input
        }
        let chunkArguments = (0..<5).map { arguments($0, of: 5, framesPerChunk: 137, probe: matroska) }
        check(
            chunkArguments.allSatisfy {
                $0.contains("-copyts")
                    && !$0.contains("-t") && !$0.contains("-frames:v")
                    && value(after: "-map", in: $0) == "0:v:0"
                    && value(after: "-fps_mode", in: $0) == "passthrough"
                    && $0.last == "/tmp/50%%off/source/%08d.png"
            },
            "视频分段提取保留源时间戳，不再用 -t 或 -frames:v 截断",
            into: &failures
        )
        check(
            !chunkArguments[0].contains("-ss")
                && value(after: "-vf", in: chunkArguments[0]) == "trim=end=4.550000"
                && isInputSeek(chunkArguments[2])
                && value(after: "-ss", in: chunkArguments[2]) == "6.137667"
                && value(after: "-vf", in: chunkArguments[2]) == "trim=start=9.116667:end=13.683333"
                && value(after: "-ss", in: chunkArguments[4]) == "15.271000"
                && value(after: "-vf", in: chunkArguments[4]) == "trim=start=18.250000",
            "分段窗口落在半帧边界，按容器起点预读定位，末段只设起点",
            into: &failures
        )
        let single = arguments(0, of: 1, framesPerChunk: 600, probe: matroska)
        let earlyChunk = arguments(1, of: 12, framesPerChunk: 8, probe: matroska)
        check(
            !single.contains("-ss") && !single.contains("-vf")
                && !earlyChunk.contains("-ss")
                && value(after: "-vf", in: earlyChunk) == "trim=start=0.250000:end=0.516667",
            "单段完整读取；预读越过开头时从头解码并按窗口取帧",
            into: &failures
        )
        let transportStream = MediaProbe(
            width: 96, height: 64, fps: 30_000.0 / 1_001, duration: 10, frameCount: 300, audioStreamCount: 1,
            frameCountIsReported: false, videoStartTime: 1.466733, containerStartTime: 1.4454
        )
        let transportChunk = arguments(1, of: 3, framesPerChunk: 137, probe: transportStream)
        check(
            isInputSeek(transportChunk)
                && value(after: "-ss", in: transportChunk) == "1.575883"
                && value(after: "-vf", in: transportChunk) == "trim=start=6.021283:end=10.592516",
            "非零视频起点按绝对时间戳切分，-ss 扣除容器起点",
            into: &failures
        )

        let middle = range(1, of: 5, framesPerChunk: 137)
        let final = range(4, of: 5, framesPerChunk: 137)
        func issue(_ chunk: VideoChunkFrameRange?, extracted: Int, before: Int, reported: Int?) -> String? {
            guard let chunk else { return "missing chunk" }
            return MediaProcessor.videoChunkExtractionIssue(
                chunk: chunk,
                extractedFrameCount: extracted,
                previouslyExtractedFrameCount: before,
                reportedSourceFrameCount: reported
            )
        }
        check(
            issue(middle, extracted: 137, before: 137, reported: 600) == nil
                && issue(middle, extracted: 136, before: 137, reported: nil)?
                    .contains("第 2 段应为 137 帧，实际为 136 帧") == true
                && issue(middle, extracted: 138, before: 137, reported: nil)?
                    .contains("实际为 138 帧") == true,
            "非末段提取帧数必须与计划完全一致，缺帧或多帧都会中止",
            into: &failures
        )
        check(
            issue(final, extracted: 52, before: 548, reported: 600) == nil
                && issue(final, extracted: 53, before: 548, reported: 600)?
                    .contains("源视频共 600 帧，各分段合计 601 帧") == true
                && issue(final, extracted: 51, before: 548, reported: 600) != nil
                && issue(final, extracted: 53, before: 548, reported: nil) == nil
                && issue(final, extracted: 1, before: Int.max, reported: 600) != nil,
            "容器报告帧数时各段提取合计必须等于源帧数",
            into: &failures
        )
        check(
            MediaProcessor.videoSourceFrameEstimate(for: MediaProbe(
                width: 96, height: 64, fps: 30, duration: 20.02, frameCount: 600, audioStreamCount: 0
            )) == 600
                && MediaProcessor.videoSourceFrameEstimate(for: matroska) == 600,
            "分段计划优先使用容器帧数，否则按视频轨时长估算",
            into: &failures
        )
    }

    /// Extracts every chunk of a real video with the production FFmpeg
    /// arguments and renumbers the frames into one sequence, so
    /// `scripts/video-chunk-boundary-test.sh` can compare it frame by frame
    /// with an uninterrupted decode, or with one single chunk where frames are
    /// converted on the way. Needs FFmpeg, so `main` never runs it.
    static func runVideoChunkFixture(input: URL, framesPerChunk: Int, outputDirectory: URL) async -> Int32 {
        do {
            guard let ffmpeg = ToolLocator.discover().ffmpeg else { throw FixtureError("缺少 FFmpeg") }
            let processor = MediaProcessor()
            let probe = try await processor.probe(input)
            let fieldOrder = try await processor.detectedFieldOrder(input, probe: probe, ffmpeg: ffmpeg)
            let chunkCount = MediaProcessor.videoChunkCount(
                sourceFrameEstimate: MediaProcessor.videoSourceFrameEstimate(for: probe),
                framesPerChunk: framesPerChunk
            )
            let combined = outputDirectory.appendingPathComponent("frames", isDirectory: true)
            try FileManager.default.createDirectory(at: combined, withIntermediateDirectories: true)
            let runner = ProcessRunner()
            var extracted = 0
            var chunkCounts: [Int] = []
            for index in 0..<chunkCount {
                guard let chunk = MediaProcessor.videoChunkFrameRange(
                    index: index,
                    chunkCount: chunkCount,
                    framesPerChunk: framesPerChunk
                ) else { throw FixtureError("无法建立第 \(index + 1) 段") }
                let chunkDirectory = outputDirectory.appendingPathComponent("chunk", isDirectory: true)
                try? FileManager.default.removeItem(at: chunkDirectory)
                try FileManager.default.createDirectory(at: chunkDirectory, withIntermediateDirectories: true)
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: MediaProcessor.videoChunkExtractionArguments(
                        input: input,
                        chunk: chunk,
                        probe: probe,
                        fieldOrder: fieldOrder,
                        outputDirectory: chunkDirectory
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
                )
                let frames = try FileManager.default.contentsOfDirectory(atPath: chunkDirectory.path)
                    .filter { $0.hasSuffix(".png") }
                    .sorted()
                if let issue = MediaProcessor.videoChunkExtractionIssue(
                    chunk: chunk,
                    extractedFrameCount: frames.count,
                    previouslyExtractedFrameCount: extracted,
                    reportedSourceFrameCount: probe.frameCountIsReported ? probe.frameCount : nil
                ) {
                    throw FixtureError(issue)
                }
                for (offset, name) in frames.enumerated() {
                    try FileManager.default.moveItem(
                        at: chunkDirectory.appendingPathComponent(name),
                        to: combined.appendingPathComponent(String(format: "%08d.png", extracted + offset + 1))
                    )
                }
                extracted += frames.count
                chunkCounts.append(frames.count)
            }
            try? FileManager.default.removeItem(at: outputDirectory.appendingPathComponent("chunk", isDirectory: true))
            print("分段 \(chunkCount) · 每段 \(framesPerChunk) 帧 · 提取 \(extracted) 帧 · 各段 \(chunkCounts.map(String.init).joined(separator: " "))")
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private struct FixtureError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
