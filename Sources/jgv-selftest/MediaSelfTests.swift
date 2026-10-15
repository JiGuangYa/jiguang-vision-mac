import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runMediaTests(into failures: inout [String]) {
        // Upstream prints "(yi * xtiles + xi) / (ytiles * xtiles) * 100" per
        // tile and, with -v, "<in> -> <out> done" after saving each image.
        func tileLines(_ tileCount: Int) -> [String] {
            (0..<tileCount).map { String(format: "%.2f%%", Double($0) / Double(tileCount) * 100) }
        }
        func savedLine(_ index: Int) -> String {
            String(format: "/w/src/%08d.png -> /w/out/%08d.png done", index, index)
        }
        var tiledBatch = RealESRGANProgressTracker(expectedItemCount: 3)
        let firstImagePercents = tileLines(28).compactMap { tiledBatch.consume(line: $0) }
        check(
            firstImagePercents.count == 28
                && (firstImagePercents.max() ?? 100) < 100.0 / 3
                && tiledBatch.completedItemCount == 0,
            "Real-ESRGAN 每个分块的百分比不再被当成一帧完成",
            into: &failures
        )
        let afterFirstSave = tiledBatch.consume(line: savedLine(1))
        // Two GPU workers interleave the tile lines of images 2 and 3.
        let interleavedLines = zip(tileLines(28), tileLines(28)).flatMap { [$0.0, $0.1] }
        var interleavedStayedWithinOneImage = true
        for line in interleavedLines {
            let overall = tiledBatch.consume(line: line) ?? 100
            interleavedStayedWithinOneImage = interleavedStayedWithinOneImage
                && overall < Double(tiledBatch.completedItemCount + 1) / 3 * 100
        }
        let afterSecondSave = tiledBatch.consume(line: savedLine(2))
        let afterThirdSave = tiledBatch.consume(line: savedLine(3))
        check(
            afterFirstSave.map { abs($0 - 100.0 / 3) < 0.001 } == true
                && interleavedStayedWithinOneImage
                && afterSecondSave.map { abs($0 - 200.0 / 3) < 0.001 } == true
                && afterThirdSave == 100
                && tiledBatch.completedItemCount == 3
                && tiledBatch.consume(line: savedLine(4)) == 100
                && tiledBatch.completedItemCount == 3,
            "Real-ESRGAN 只按保存完成行计帧，双路交错的分块进度不会多计",
            into: &failures
        )
        var singleImage = RealESRGANProgressTracker(expectedItemCount: 1)
        let singleImagePercents = tileLines(4).compactMap { singleImage.consume(line: $0) }
        check(
            singleImagePercents == [0, 25, 50, 75]
                && singleImage.consume(line: savedLine(0)) == 100
                && singleImage.consume(line: "[0 Apple M5]  queueC=0[2]  buglssc=0") == nil,
            "单图按分块显示进度、保存后到 100%，设备日志不计入进度",
            into: &failures
        )
        // A 514-frame chunk where each frame takes several seconds: tile
        // percentages stay coalesced, but every saved frame updates the count.
        var slowChunk = RealESRGANProgressReporter(expectedItemCount: 514)
        var slowChunkUpdates: [RealESRGANProgressReporter.Update] = []
        var savedFrameUpdates: [RealESRGANProgressReporter.Update] = []
        for frame in 1...6 {
            slowChunkUpdates += tileLines(8).map { slowChunk.consume(line: $0) }
            let saved = slowChunk.consume(line: savedLine(frame))
            savedFrameUpdates.append(saved)
            slowChunkUpdates.append(saved)
        }
        let reportedCounts = slowChunkUpdates.compactMap { update -> Int? in
            if case .progress(_, let completed) = update { return completed }
            return nil
        }
        let reportedPercents = slowChunkUpdates.compactMap { update -> Double? in
            if case .progress(let percent, _) = update { return percent }
            return nil
        }
        let savedFramesAllReported = savedFrameUpdates.enumerated().allSatisfy { index, update in
            if case .progress(_, let completed) = update { return completed == index + 1 }
            return false
        }
        check(
            savedFramesAllReported
                && reportedCounts.first == 0
                && zip(reportedCounts, reportedCounts.dropFirst()).allSatisfy { $0.0 <= $0.1 }
                && zip(reportedPercents, reportedPercents.dropFirst()).allSatisfy { $0.0 <= $0.1 }
                && reportedCounts.count < slowChunkUpdates.count / 4
                && slowChunk.consume(line: "[0 Apple M5]  queueC=0[2]") == .other,
            "慢速 GPU 逐帧刷新已处理帧数，分块百分比仍按 1% 合并",
            into: &failures
        )
        var timedChunk = RealESRGANProgressReporter(expectedItemCount: 574)
        let launch = Date(timeIntervalSinceReferenceDate: 0)
        _ = timedChunk.consume(line: "0.00%", now: launch)
        _ = timedChunk.consume(line: savedLine(1), now: launch.addingTimeInterval(10))
        let speedAfterOneFrame = timedChunk.secondsPerItem
        _ = timedChunk.consume(line: savedLine(2), now: launch.addingTimeInterval(18))
        _ = timedChunk.consume(line: savedLine(3), now: launch.addingTimeInterval(26))
        check(
            speedAfterOneFrame == nil
                && timedChunk.secondsPerItem == 8
                && MediaProcessor.frameRateDescription(secondsPerItem: 8) == " · 约 8.0 秒/帧"
                && MediaProcessor.frameRateDescription(secondsPerItem: 0.08) == " · 约 12.5 帧/秒",
            "AI 超分速度从首帧完成起计时，不计模型加载",
            into: &failures
        )
        var reportedProgress = PercentProgressCoalescer()
        let coalescedReportedPercents = [0.0, 0, 25, 25, 50, 100, 100].compactMap {
            reportedProgress.consume(reportedPercent: $0)
        }
        check(coalescedReportedPercents == [0, 25, 50, 100], "重复工具百分比不会重复刷新", into: &failures)
        check(
            MediaProcessor.realESRGANDiagnosticIssue(
                in: "parse magic failed\nnetwork graph not ready\n0.00%"
            )?.contains("模型加载失败") == true,
            "Real-ESRGAN 退出码为零时仍拒绝模型加载伪成功",
            into: &failures
        )
        check(
            MediaProcessor.realESRGANDiagnosticIssue(
                in: "[0 Apple M5] queueC=0\n0.00%\n100.00%"
            ) == nil,
            "Real-ESRGAN 正常设备与进度日志不会被误判",
            into: &failures
        )
        check(
            MediaProcessor.intermediatePNGCompressionLevel == 1,
            "视频中间 PNG 使用快速无损压缩且不影响最终图片策略",
            into: &failures
        )
        check(
            MediaProcessor.maximumVideoChunkFrames == 600,
            "视频分段上限减少低分辨率重复初始化且保持目录有界",
            into: &failures
        )
        check(
            MediaProcessor.videoChunkFrameCount(
                storageBudgetBytes: 1_000_000,
                estimatedBytesPerSourceFrame: 1_000
            ) == 600,
            "视频空间充足时使用 600 帧分段上限",
            into: &failures
        )
        check(
            MediaProcessor.videoChunkFrameCount(
                storageBudgetBytes: 37_000,
                estimatedBytesPerSourceFrame: 1_000
            ) == 37,
            "视频分段继续服从可用空间预算",
            into: &failures
        )
        check(
            MediaProcessor.videoChunkFrameCount(
                storageBudgetBytes: 1_000,
                estimatedBytesPerSourceFrame: 1_000
            ) == 8,
            "极低视频分段预算仍保持最小前进量",
            into: &failures
        )
        // ffprobe reports 32 frames at 24000/1001 fps as 1.334667 s.
        let roundedUpFrameEstimate = 1.334667 * 24_000 / 1_001
        check(
            MediaProcessor.videoChunkCount(sourceFrameEstimate: roundedUpFrameEstimate, framesPerChunk: 16) == 2
                && MediaProcessor.videoChunkCount(sourceFrameEstimate: 600, framesPerChunk: 600) == 1
                && MediaProcessor.videoChunkCount(sourceFrameEstimate: 600.4, framesPerChunk: 600) == 1,
            "帧数恰为分段整数倍且时长向上取整时不会规划空的末尾分段",
            into: &failures
        )
        check(
            MediaProcessor.videoChunkCount(sourceFrameEstimate: 601, framesPerChunk: 600) == 2
                && MediaProcessor.videoChunkCount(sourceFrameEstimate: 1_201, framesPerChunk: 600) == 3
                && MediaProcessor.videoChunkCount(sourceFrameEstimate: 0.2, framesPerChunk: 600) == 1
                && MediaProcessor.videoChunkCount(sourceFrameEstimate: .nan, framesPerChunk: 600) == 1,
            "超出分段的真实帧仍获得独立分段，异常时长至少保留一个分段",
            into: &failures
        )
        check(
            MediaProcessor.frameSequencePattern(in: URL(fileURLWithPath: "/tmp/50%off/a%dd", isDirectory: true))
                == "/tmp/50%%off/a%%dd/%08d.png"
                && MediaProcessor.frameSequencePattern(in: URL(fileURLWithPath: "/tmp/frames", isDirectory: true))
                == "/tmp/frames/%08d.png",
            "输出目录中的 % 在 FFmpeg 帧序列路径里按字面转义",
            into: &failures
        )
        check(
            MediaProcessor.frameRateArgument(30_000.0 / 1_001) == "30000/1001"
                && MediaProcessor.frameRateArgument(30_000.0 / 1_001 * 2) == "60000/1001"
                && MediaProcessor.frameRateArgument(24_000.0 / 1_001 * 4) == "96000/1001"
                && MediaProcessor.frameRateArgument(25) == "25"
                && MediaProcessor.frameRateArgument(12.5) == "25/2"
                && MediaProcessor.frameRateArgument(2_997.0 / 100) == "2997/100",
            "视频帧率以标准分数传给 FFmpeg，NTSC 帧率保持 1001 分母",
            into: &failures
        )
        check(
            MediaProcessor.frameRateArgument(1_234_567.0 / 41_152) == "30.000170"
                && MediaProcessor.frameRateArgument(.nan) == "NaN",
            "无法精确还原的帧率保留小数形式",
            into: &failures
        )
        let uninterruptedInterpolation = MediaProcessor.interpolationChunkFramePlan(
            sourceFrameCount: 608,
            interpolationFactor: 2,
            hasLeadingContext: false,
            hasFollowingChunk: false
        )
        check(
            uninterruptedInterpolation?.inputFrameCount == 608
                && uninterruptedInterpolation?.generatedFrameCount == 1_216
                && uninterruptedInterpolation?.discardedTrailingFrameCount == 0
                && uninterruptedInterpolation?.retainedFrameCount == 1_216,
            "单分段 RIFE 保持原有目标帧数",
            into: &failures
        )
        let firstInterpolationChunk = MediaProcessor.interpolationChunkFramePlan(
            sourceFrameCount: 600,
            interpolationFactor: 2,
            hasLeadingContext: false,
            hasFollowingChunk: true
        )
        let finalInterpolationChunk = MediaProcessor.interpolationChunkFramePlan(
            sourceFrameCount: 8,
            interpolationFactor: 2,
            hasLeadingContext: true,
            hasFollowingChunk: false
        )
        check(
            firstInterpolationChunk?.generatedFrameCount == 1_200
                && firstInterpolationChunk?.discardedTrailingFrameCount == 2
                && firstInterpolationChunk?.retainedFrameCount == 1_198
                && finalInterpolationChunk?.inputFrameCount == 9
                && finalInterpolationChunk?.retainedFrameCount == 18,
            "相邻 RIFE 分段用上一段末帧替换填充停顿",
            into: &failures
        )
        check(
            (firstInterpolationChunk?.retainedFrameCount ?? 0)
                + (finalInterpolationChunk?.retainedFrameCount ?? 0) == 608 * 2,
            "跨分段 RIFE 连续性不改变总帧数",
            into: &failures
        )
        let fourTimesPlans = [
            MediaProcessor.interpolationChunkFramePlan(
                sourceFrameCount: 600,
                interpolationFactor: 4,
                hasLeadingContext: false,
                hasFollowingChunk: true
            ),
            MediaProcessor.interpolationChunkFramePlan(
                sourceFrameCount: 600,
                interpolationFactor: 4,
                hasLeadingContext: true,
                hasFollowingChunk: true
            ),
            MediaProcessor.interpolationChunkFramePlan(
                sourceFrameCount: 20,
                interpolationFactor: 4,
                hasLeadingContext: true,
                hasFollowingChunk: false
            ),
        ]
        check(
            fourTimesPlans.allSatisfy { $0 != nil }
                && fourTimesPlans.compactMap { $0?.retainedFrameCount }.reduce(0, +) == 1_220 * 4,
            "多段 4x RIFE 也保持完整连续时间轴",
            into: &failures
        )
        check(
            MediaProcessor.interpolationChunkFramePlan(
                sourceFrameCount: 0,
                interpolationFactor: 2,
                hasLeadingContext: false,
                hasFollowingChunk: true
            ) == nil,
            "空分段不会生成无效 RIFE 连续性计划",
            into: &failures
        )
        check(
            MediaProcessor.interpolationSceneCutReplacementFrameRange(
                pairStartPosition: 0,
                interpolationFactor: 2
            ) == (2...2),
            "2x RIFE 切镜仅替换两个源帧之间的一张帧",
            into: &failures
        )
        check(
            MediaProcessor.interpolationSceneCutReplacementFrameRange(
                pairStartPosition: 0,
                interpolationFactor: 4
            ) == (2...4)
                && MediaProcessor.interpolationSceneCutReplacementFrameRange(
                    pairStartPosition: 7,
                    interpolationFactor: 4
                ) == (30...32),
            "4x RIFE 切镜保护不覆盖前后源帧锚点",
            into: &failures
        )
        let finalFirstChunkPairRange = MediaProcessor.interpolationSceneCutReplacementFrameRange(
            pairStartPosition: 598,
            interpolationFactor: 4
        )
        check(
            finalFirstChunkPairRange == (2_394...2_396)
                && finalFirstChunkPairRange?.upperBound
                    == (fourTimesPlans[0]?.generatedFrameCount ?? 0) - 4,
            "非末 RIFE 分段的切镜替换区与尾部填充裁剪严格分离",
            into: &failures
        )
        check(
            MediaProcessor.interpolationSceneCutReplacementFrameRange(
                pairStartPosition: -1,
                interpolationFactor: 4
            ) == nil
                && MediaProcessor.interpolationSceneCutReplacementFrameRange(
                    pairStartPosition: 0,
                    interpolationFactor: 1
                ) == nil
                && MediaProcessor.interpolationSceneCutReplacementFrameRange(
                    pairStartPosition: Int.max,
                    interpolationFactor: 4
                ) == nil,
            "RIFE 切镜保护拒绝无效帧位置与倍率",
            into: &failures
        )

        let sceneCutFixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-scene-cut-selftest-\(UUID().uuidString)", isDirectory: true)
        let redFrame = sceneCutFixtureRoot.appendingPathComponent("red.png")
        let blueFrame = sceneCutFixtureRoot.appendingPathComponent("blue.png")
        try? FileManager.default.createDirectory(at: sceneCutFixtureRoot, withIntermediateDirectories: true)
        let wroteSceneCutFixtures = writeSceneCutFixture(to: redFrame, red: 0.95, green: 0.08, blue: 0.06)
            && writeSceneCutFixture(to: blueFrame, red: 0.05, green: 0.12, blue: 0.95)
        let unchangedFrameIsCut = try? MediaProcessor.interpolationSceneCutDetected(
            between: redFrame,
            and: redFrame
        )
        let abruptColorChangeIsCut = try? MediaProcessor.interpolationSceneCutDetected(
            between: redFrame,
            and: blueFrame
        )
        check(
            wroteSceneCutFixtures && unchangedFrameIsCut == false,
            "RIFE 切镜分析不误判完全相同的相邻帧",
            into: &failures
        )
        check(
            wroteSceneCutFixtures && abruptColorChangeIsCut == true,
            "RIFE 切镜分析识别大范围突发颜色变化",
            into: &failures
        )
        try? FileManager.default.removeItem(at: sceneCutFixtureRoot)

        let placeholderTool = URL(fileURLWithPath: "/tmp/jgv-tool")
        let placeholderModels = URL(fileURLWithPath: "/tmp/jgv-models", isDirectory: true)
        let imageOnlyToolchain = ToolchainStatus(
            ffmpeg: placeholderTool,
            ffprobe: nil,
            realESRGAN: placeholderTool,
            realESRGANModels: placeholderModels,
            rife: nil,
            rifeModel: nil
        )
        check(
            imageOnlyToolchain.imageReady,
            "图片流水线不再依赖未使用的 FFprobe",
            into: &failures
        )
        check(
            !imageOnlyToolchain.videoUpscaleReady,
            "视频流水线仍要求 FFprobe",
            into: &failures
        )
        check(
            imageOnlyToolchain.missingSummary(for: .videoUpscale, options: ProcessingOptions()) == "缺少：FFprobe",
            "工具缺失提示只列出当前任务所需组件",
            into: &failures
        )
        let missingImageDecoderToolchain = ToolchainStatus(
            ffmpeg: nil,
            ffprobe: nil,
            realESRGAN: placeholderTool,
            realESRGANModels: placeholderModels,
            rife: nil,
            rifeModel: nil
        )
        check(
            missingImageDecoderToolchain.missingSummary(for: .imageUpscale, options: ProcessingOptions()) == "缺少：FFmpeg",
            "图片环境错误不再混入视频工具",
            into: &failures
        )

        let durationProgressParser = FFmpegProgressParser(expectedDuration: 10, minimumStep: 0.1)
        let partialProgressEvents = durationProgressParser.consume(
            "frame=12\nout_time_us=2500000\npro"
        ) + durationProgressParser.consume(
            "gress=continue\nframe=24\nout_time=00:00:03.000000\nprogress=continue\n"
        ) + durationProgressParser.consume(
            "frame=80\nout_time_ms=8000000\nprogress=end\n"
        )
        let durationSamples = partialProgressEvents.compactMap { event -> FFmpegProgressSample? in
            if case .progress(let sample) = event { return sample }
            return nil
        }
        check(
            durationSamples.map(\.fraction) == [0.25, 1]
                && durationSamples.last?.isFinished == true,
            "FFmpeg 时长进度支持任意分块、步长合并与强制完成",
            into: &failures
        )
        let frameProgressParser = FFmpegProgressParser(expectedFrameCount: 240, minimumStep: 0.01)
        let frameProgressEvents = frameProgressParser.consume(
            "frame=1\nprogress=continue\nframe=2\nprogress=continue\nwarning without key\nframe=4\nprogress=continue\nframe=240\nprogress=end\n"
        )
        let parsedFrameSamples = frameProgressEvents.compactMap { event -> FFmpegProgressSample? in
            if case .progress(let sample) = event { return sample }
            return nil
        }
        let parsedWarnings = frameProgressEvents.compactMap { event -> String? in
            if case .log(let line) = event { return line }
            return nil
        }
        check(
            parsedFrameSamples.map(\.frame) == [1, 4, 240]
                && parsedFrameSamples.last?.fraction == 1
                && parsedWarnings == ["warning without key"],
            "FFmpeg 帧进度单调合并且保留非结构化警告",
            into: &failures
        )
        check(
            MediaProcessor.imageQualityAuditConcurrency(activeProcessorCount: 1) == 1
                && MediaProcessor.imageQualityAuditConcurrency(activeProcessorCount: 4) == 2
                && MediaProcessor.imageQualityAuditConcurrency(activeProcessorCount: 8) == 4
                && MediaProcessor.imageQualityAuditConcurrency(activeProcessorCount: 64) == 4
                && MediaProcessor.imageQualityAuditExecutionWaves(
                    pixelCounts: [90_000_000, 90_000_000, 90_000_000, 90_000_000],
                    maximumConcurrentTasks: 4
                ) == [[0], [1], [2], [3]]
                && MediaProcessor.imageQualityAuditExecutionWaves(
                    pixelCounts: [30_000_000, 30_000_000, 30_000_000, 30_000_000],
                    maximumConcurrentTasks: 4
                ) == [[0, 1, 2], [3]],
            "图片质量审计同时服从 CPU 四路上限与 96 MP 解码预算",
            into: &failures
        )
        let sixteenGiB = UInt64(16) * 1_024 * 1_024 * 1_024
        let thirtyTwoGiB = UInt64(32) * 1_024 * 1_024 * 1_024
        check(
            MediaProcessor.faithfulImageInferenceConcurrency(
                activeProcessorCount: 12,
                physicalMemoryBytes: sixteenGiB
            ) == 1
                && MediaProcessor.faithfulImageInferenceConcurrency(
                    activeProcessorCount: 8,
                    physicalMemoryBytes: thirtyTwoGiB
                ) == 2
                && MediaProcessor.faithfulImageInferenceConcurrency(
                    activeProcessorCount: 4,
                    physicalMemoryBytes: UInt64.max
                ) == 1,
            "忠实图片推理在 16 GB/低 CPU 设备保持单进程且仅高容量设备开放两路",
            into: &failures
        )
        let scheduledJobs = [
            FaithfulImageSchedulingJob(
                inputRange: 0..<1,
                outputDirectory: URL(fileURLWithPath: "/tmp/jgv-schedule-a"),
                estimatedOutputPixels: 30_000_000
            ),
            FaithfulImageSchedulingJob(
                inputRange: 1..<2,
                outputDirectory: URL(fileURLWithPath: "/tmp/jgv-schedule-b"),
                estimatedOutputPixels: 30_000_000
            ),
            FaithfulImageSchedulingJob(
                inputRange: 2..<3,
                outputDirectory: URL(fileURLWithPath: "/tmp/jgv-schedule-a"),
                estimatedOutputPixels: 30_000_000
            ),
        ]
        let destinationSafeWaves = MediaProcessor.faithfulImageExecutionWaves(
            jobs: scheduledJobs,
            maximumConcurrentTasks: 3
        )
        let pixelBoundedWaves = MediaProcessor.faithfulImageExecutionWaves(
            jobs: [
                FaithfulImageSchedulingJob(
                    inputRange: 0..<1,
                    outputDirectory: URL(fileURLWithPath: "/tmp/jgv-pixels-a"),
                    estimatedOutputPixels: 60_000_000
                ),
                FaithfulImageSchedulingJob(
                    inputRange: 1..<2,
                    outputDirectory: URL(fileURLWithPath: "/tmp/jgv-pixels-b"),
                    estimatedOutputPixels: 50_000_000
                ),
                FaithfulImageSchedulingJob(
                    inputRange: 2..<3,
                    outputDirectory: URL(fileURLWithPath: "/tmp/jgv-pixels-c"),
                    estimatedOutputPixels: 20_000_000
                ),
            ],
            maximumConcurrentTasks: 2
        )
        let oversizedWaves = MediaProcessor.faithfulImageExecutionWaves(
            jobs: [
                FaithfulImageSchedulingJob(
                    inputRange: 0..<1,
                    outputDirectory: URL(fileURLWithPath: "/tmp/jgv-oversized-a"),
                    estimatedOutputPixels: 200_000_000
                ),
                FaithfulImageSchedulingJob(
                    inputRange: 1..<2,
                    outputDirectory: URL(fileURLWithPath: "/tmp/jgv-oversized-b"),
                    estimatedOutputPixels: 1
                ),
            ],
            maximumConcurrentTasks: 2
        )
        check(
            destinationSafeWaves.map { $0.map(\.inputRange) }
                == [[0..<1, 1..<2], [2..<3]]
                && pixelBoundedWaves.map { $0.map(\.inputRange) }
                    == [[0..<1], [1..<2, 2..<3]]
                && pixelBoundedWaves.allSatisfy { wave in
                    wave.count <= 2
                        && wave.reduce(Int64(0)) { $0 + $1.estimatedOutputPixels }
                            <= MediaProcessor.maximumConcurrentFaithfulImagePixels
                }
                && oversizedWaves.map { $0.map(\.inputRange) } == [[0..<1], [1..<2]],
            "忠实图片调度同时限制任务数、96 MP 总预算和同目录单写者且顺序确定",
            into: &failures
        )
        check(
            MediaProcessor.faithfulImageConcurrentPixelCost(
                pixelCounts: [60_000_000, 50_000_000]
            ) == MediaProcessor.maximumConcurrentFaithfulImagePixels
                && MediaProcessor.faithfulImageConcurrentPixelCost(
                    pixelCounts: [200_000_000, 1]
                ) == 200_000_000
                && MediaProcessor.faithfulImageConcurrentPixelCost(pixelCounts: []) == 1
                && MediaProcessor.faithfulImageConcurrentPixelCost(
                    pixelCounts: [Int64.max, Int64.max]
                ) == Int64.max,
            "目录任务按最坏 FFmpeg 子批计入全局 96 MP 预算且超大单图独占",
            into: &failures
        )
        let aliasFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-writer-alias-\(UUID().uuidString)", isDirectory: true)
        let realWriterParent = aliasFixture.appendingPathComponent("real", isDirectory: true)
        let aliasWriterParent = aliasFixture.appendingPathComponent("alias", isDirectory: true)
        var missingAliasResolvesToRealParent = false
        do {
            try FileManager.default.createDirectory(
                at: realWriterParent,
                withIntermediateDirectories: true
            )
            try FileManager.default.createSymbolicLink(
                at: aliasWriterParent,
                withDestinationURL: realWriterParent
            )
            missingAliasResolvesToRealParent = MediaProcessor.faithfulImageOutputDirectoryKey(
                aliasWriterParent.appendingPathComponent("not-yet-created", isDirectory: true)
            ) == MediaProcessor.faithfulImageOutputDirectoryKey(
                realWriterParent.appendingPathComponent("not-yet-created", isDirectory: true)
            )
        } catch {
            missingAliasResolvesToRealParent = false
        }
        try? FileManager.default.removeItem(at: aliasFixture)
        check(
            MediaProcessor.faithfulImageOutputDirectoryKey(
                URL(fileURLWithPath: "/tmp/JGV-Shared-Writer", isDirectory: true)
            ) == MediaProcessor.faithfulImageOutputDirectoryKey(
                URL(fileURLWithPath: "/tmp/jgv-shared-writer", isDirectory: true)
            ) && missingAliasResolvesToRealParent,
            "输出目录单写者键折叠大小写与路径别名以保持确定性",
            into: &failures
        )
        let crossFolderInputs = [
            URL(fileURLWithPath: "/tmp/jgv-group-a/01.png"),
            URL(fileURLWithPath: "/tmp/jgv-group-a/02.png"),
            URL(fileURLWithPath: "/tmp/jgv-group-b/03.png"),
            URL(fileURLWithPath: "/tmp/jgv-group-b/04.png"),
            URL(fileURLWithPath: "/tmp/jgv-group-a/05.png"),
        ]
        let crossFolderGroups = MediaProcessor.faithfulImageBatchRanges(
            inputs: crossFolderInputs,
            outputDirectory: nil
        )
        let overriddenGroups = MediaProcessor.faithfulImageBatchRanges(
            inputs: crossFolderInputs,
            outputDirectory: URL(fileURLWithPath: "/tmp/jgv-shared-output", isDirectory: true)
        )
        check(
            crossFolderGroups.map(\.count) == [2, 2, 1]
                && overriddenGroups.map(\.count) == [5],
            "跨文件夹图片按相邻输出目录稳定分组且显式目录保持单组",
            into: &failures
        )
        let smallImageGroups = MediaProcessor.imageSubprocessBatchRanges(
            pixelCounts: Array(repeating: 2_000_000, count: 33)
        )
        let largeImageGroups = MediaProcessor.imageSubprocessBatchRanges(
            pixelCounts: Array(repeating: 25_200_000, count: 8)
        )
        let oversizedImageGroups = MediaProcessor.imageSubprocessBatchRanges(
            pixelCounts: [200_000_000, 1]
        )
        check(
            smallImageGroups.map(\.count) == [32, 1]
                && largeImageGroups.map(\.count) == [3, 3, 2]
                && oversizedImageGroups.map(\.count) == [1, 1],
            "图片子进程按数量与 96 MP 像素预算稳定分组",
            into: &failures
        )

        let progressMailbox = ProgressUpdateMailbox()
        let scheduledDrainCount = (0..<10_000).reduce(into: 0) { count, index in
            if progressMailbox.submit(ProgressUpdate(
                fraction: Double(index) / 10_000,
                stage: "高频进度",
                detail: "\(index)"
            )) {
                count += 1
            }
        }
        let coalescedUpdates = progressMailbox.drain()
        check(
            scheduledDrainCount == 1
                && coalescedUpdates.count == 1
                && coalescedUpdates[0].detail == "9999",
            "高频阶段回调只调度一次并保留最新状态",
            into: &failures
        )
        let orderedMailbox = ProgressUpdateMailbox()
        _ = orderedMailbox.submit(ProgressUpdate(fraction: 0.1, stage: "阶段", detail: "旧"))
        _ = orderedMailbox.submit(ProgressUpdate(fraction: 0.2, stage: "阶段", detail: "新"))
        _ = orderedMailbox.submit(ProgressUpdate(fraction: 0, stage: "工具", detail: "日志", kind: .log))
        _ = orderedMailbox.submit(ProgressUpdate(fraction: 0.3, stage: "下一阶段", detail: "旧"))
        _ = orderedMailbox.submit(ProgressUpdate(fraction: 0.4, stage: "下一阶段", detail: "新"))
        let orderedUpdates = orderedMailbox.drain()
        check(
            orderedUpdates.count == 3
                && orderedUpdates[0].detail == "新"
                && orderedUpdates[1].kind.isLogForSelfTest
                && orderedUpdates[2].detail == "新",
            "日志与生命周期边界保持顺序且只合并相邻阶段",
            into: &failures
        )

        check(abs(MediaProcessor.parseRate("24000/1001") - 23.976023976) < 0.000001, "解析 24000/1001 帧率", into: &failures)
        check(MediaProcessor.parseRate("60/1") == 60, "解析整数帧率", into: &failures)
        check(MediaProcessor.parseRate("0/0") == 0, "处理无效帧率", into: &failures)
        check(
            MediaProcessor.videoInputCompatibilityIssue(
                pixelFormat: "yuv420p",
                bitsPerRawSample: 8,
                colorTransfer: "bt709",
                colorPrimaries: "bt709",
                averageFrameRate: "24000/1001",
                realFrameRate: "24000/1001",
                subtitleStreamCount: 0
            ) == nil,
            "媒体能力预检接受 8-bit SDR 恒定帧率且无字幕的视频",
            into: &failures
        )
        check(
            MediaProcessor.videoInputCompatibilityIssue(
                pixelFormat: "yuv420p10le",
                bitsPerRawSample: 10,
                colorTransfer: "smpte2084",
                colorPrimaries: "bt2020",
                averageFrameRate: "30/1",
                realFrameRate: "30/1",
                subtitleStreamCount: 0
            )?.contains("8-bit SDR") == true,
            "媒体能力预检拒绝会被静默降级的 HDR/10-bit 视频并给出 SDR 转换提示",
            into: &failures
        )
        check(
            MediaProcessor.videoInputCompatibilityIssue(
                pixelFormat: "yuv420p",
                bitsPerRawSample: 8,
                colorTransfer: "bt709",
                colorPrimaries: "bt709",
                averageFrameRate: "30/1",
                realFrameRate: "30/1",
                subtitleStreamCount: 2
            )?.contains("2 条字幕轨") == true,
            "媒体能力预检拒绝当前合成无法保留的字幕轨",
            into: &failures
        )
        check(
            MediaProcessor.isVariableFrameRate(
                averageFrameRate: "24000/1001",
                realFrameRate: "30/1"
            )
                && !MediaProcessor.isVariableFrameRate(
                    averageFrameRate: "30000/1001",
                    realFrameRate: "30/1"
                )
                && MediaProcessor.videoInputCompatibilityIssue(
                    pixelFormat: "yuv420p",
                    bitsPerRawSample: 8,
                    colorTransfer: "bt709",
                    colorPrimaries: "bt709",
                    averageFrameRate: "24000/1001",
                    realFrameRate: "30/1",
                    subtitleStreamCount: 0
                )?.contains("可变帧率") == true,
            "媒体能力预检识别显著 VFR 且容忍常见 29.97/30 名义帧率差",
            into: &failures
        )
        check(
            !MediaProcessor.hasVariableFrameTimestamps(
                [0, 1.0 / 30, 2.0 / 30, 3.0 / 30, 4.0 / 30],
                nominalFrameRate: 30
            )
                && !MediaProcessor.hasVariableFrameTimestamps(
                    [0, 1, 2, 3, 4],
                    nominalFrameRate: 1
                )
                && MediaProcessor.hasVariableFrameTimestamps(
                    [0, 1.0 / 30, 2.0 / 30, 2.0 / 30 + 0.1, 2.0 / 30 + 0.2],
                    nominalFrameRate: 30
                )
                && MediaProcessor.hasVariableFrameTimestamps(
                    [0, 0, 2.0 / 30, 2.0 / 30],
                    nominalFrameRate: 30
                )
                && MediaProcessor.hasVariableFrameTimestamps(
                    [0, 1.0 / 30, 2.0 / 30, 32.0 / 30, 33.0 / 30],
                    nominalFrameRate: 30
                )
                && MediaProcessor.videoInputCompatibilityIssue(
                    pixelFormat: "yuv420p",
                    bitsPerRawSample: 8,
                    colorTransfer: "bt709",
                    colorPrimaries: "bt709",
                    averageFrameRate: "30/1",
                    realFrameRate: "30/1",
                    subtitleStreamCount: 0,
                    hasVariableFrameTimestamps: true
                )?.contains("可变帧率") == true,
            "时间戳抽样可识别元数据伪装为恒定帧率的 VFR",
            into: &failures
        )
        check(abs((MediaProcessor.parseClockDuration("00:01:02.125000000") ?? 0) - 62.125) < 0.000001, "解析 Matroska 音轨时长", into: &failures)
        check(SupportedMedia.accepts(URL(fileURLWithPath: "/tmp/a.HEIC"), for: .imageUpscale), "识别 HEIC 图片", into: &failures)
        check(!SupportedMedia.accepts(URL(fileURLWithPath: "/tmp/a.HEIC"), for: .videoUpscale), "拒绝把图片作为视频", into: &failures)
        let imageFailures = [
            BatchProcessingFailure(input: URL(fileURLWithPath: "/tmp/a.png"), message: "失败"),
            BatchProcessingFailure(input: URL(fileURLWithPath: "/tmp/b.HEIC"), message: "失败"),
        ]
        let videoFailures = [BatchProcessingFailure(input: URL(fileURLWithPath: "/tmp/c.mov"), message: "失败")]
        check(
            BatchProcessingFailure.retryableInputs(imageFailures, for: .imageUpscale) == imageFailures.map(\.input)
                && BatchProcessingFailure.retryableInputs(videoFailures, for: .videoInterpolate) == videoFailures.map(\.input),
            "当前任务类型可处理的失败项可以原序重试",
            into: &failures
        )
        check(
            BatchProcessingFailure.retryableInputs(imageFailures, for: .videoUpscale) == nil
                && BatchProcessingFailure.retryableInputs(videoFailures, for: .imageUpscale) == nil
                && BatchProcessingFailure.retryableInputs(imageFailures + videoFailures, for: .imageUpscale) == nil
                && BatchProcessingFailure.retryableInputs([], for: .imageUpscale) == nil,
            "切换图片/视频任务后不会把失败项交给不兼容的流水线",
            into: &failures
        )
        check(SupportedMedia.accepts(URL(fileURLWithPath: "/tmp/a.MKV"), for: .videoEnhance), "识别 MKV 视频", into: &failures)
        let discoveryFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-discovery-selftest-\(UUID().uuidString)", isDirectory: true)
        let nestedDiscoveryDirectory = discoveryFixture.appendingPathComponent("nested", isDirectory: true)
        let hiddenDiscoveryDirectory = discoveryFixture.appendingPathComponent(".hidden", isDirectory: true)
        let packageDirectory = discoveryFixture.appendingPathComponent("Ignored.app", isDirectory: true)
        let fakeImageDirectory = discoveryFixture.appendingPathComponent("fake.jpg", isDirectory: true)
        let generatedOutputDirectory = discoveryFixture.appendingPathComponent(
            "JiGuang Vision Output",
            isDirectory: true
        )
        let legacyOutputDirectory = nestedDiscoveryDirectory.appendingPathComponent(
            "SnowLeopard Output",
            isDirectory: true
        )
        let customOutputDirectory = discoveryFixture.appendingPathComponent("custom-output", isDirectory: true)
        let similarlyNamedDirectory = discoveryFixture.appendingPathComponent(
            "custom-output-archive",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: nestedDiscoveryDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: hiddenDiscoveryDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: fakeImageDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: generatedOutputDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: legacyOutputDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: customOutputDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: similarlyNamedDirectory, withIntermediateDirectories: true)
        let firstImage = discoveryFixture.appendingPathComponent("01.JPG")
        let secondImage = nestedDiscoveryDirectory.appendingPathComponent("02.png")
        try? Data("image-one".utf8).write(to: firstImage)
        try? Data("image-two".utf8).write(to: secondImage)
        try? Data("video".utf8).write(to: discoveryFixture.appendingPathComponent("03.MKV"))
        try? Data("hidden".utf8).write(to: hiddenDiscoveryDirectory.appendingPathComponent("hidden.png"))
        try? Data("package".utf8).write(to: packageDirectory.appendingPathComponent("inside.png"))
        try? Data("generated".utf8).write(to: generatedOutputDirectory.appendingPathComponent("source-AI-2x.png"))
        try? Data("legacy".utf8).write(to: legacyOutputDirectory.appendingPathComponent("source-AI-4x.png"))
        try? Data("custom".utf8).write(to: customOutputDirectory.appendingPathComponent("custom-result.png"))
        let similarlyNamedImage = similarlyNamedDirectory.appendingPathComponent("kept.png")
        try? Data("kept".utf8).write(to: similarlyNamedImage)
        try? Data("text".utf8).write(to: discoveryFixture.appendingPathComponent("notes.txt"))
        try? FileManager.default.createSymbolicLink(
            at: discoveryFixture.appendingPathComponent("linked.png"),
            withDestinationURL: firstImage
        )
        try? FileManager.default.createSymbolicLink(
            at: discoveryFixture.appendingPathComponent("linked-folder"),
            withDestinationURL: nestedDiscoveryDirectory
        )
        let customOutputAlias = discoveryFixture.appendingPathComponent("aliased-custom-output", isDirectory: true)
        try? FileManager.default.createSymbolicLink(
            at: customOutputAlias,
            withDestinationURL: customOutputDirectory
        )
        let imageDiscovery = try? MediaFileDiscovery.discover(
            in: [discoveryFixture, discoveryFixture, discoveryFixture.appendingPathComponent("missing")],
            mode: .imageUpscale,
            excludingSubtrees: [customOutputDirectory]
        )
        check(
            Set(imageDiscovery?.files ?? []) == Set([firstImage, secondImage, similarlyNamedImage].map {
                $0.standardizedFileURL
            }),
            "文件夹扫描排除当前/旧版/自定义输出子树且不误伤同前缀目录",
            into: &failures
        )
        check(
            (imageDiscovery?.skippedEntryCount ?? 0) >= 6,
            "文件夹扫描统计输出子树、目录伪装、符号链接和缺失目录",
            into: &failures
        )
        let directOutputDiscovery = try? MediaFileDiscovery.discover(
            in: [generatedOutputDirectory, customOutputDirectory, customOutputAlias],
            mode: .imageUpscale,
            excludingSubtrees: [customOutputDirectory]
        )
        check(
            directOutputDiscovery?.files.isEmpty == true
                && directOutputDiscovery?.skippedEntryCount == 3,
            "直接选择当前、自定义或其符号链接输出目录时也不会回扫成新素材",
            into: &failures
        )
        let customGeneratedImage = customOutputDirectory.appendingPathComponent("custom-result.png")
        let scannedBoundary = MediaFileDiscovery.excludingDiscoveredInputs(
            [customGeneratedImage, similarlyNamedImage],
            discoveredPaths: Set([customGeneratedImage, similarlyNamedImage].map {
                $0.standardizedFileURL.path
            }),
            excludedSubtrees: [customOutputDirectory]
        )
        let explicitlyReselectedBoundary = MediaFileDiscovery.excludingDiscoveredInputs(
            [customGeneratedImage, similarlyNamedImage],
            discoveredPaths: [similarlyNamedImage.standardizedFileURL.path],
            excludedSubtrees: [customOutputDirectory]
        )
        check(
            scannedBoundary.removed == [customGeneratedImage]
                && scannedBoundary.kept == [similarlyNamedImage]
                && explicitlyReselectedBoundary.removed.isEmpty
                && explicitlyReselectedBoundary.kept == [customGeneratedImage, similarlyNamedImage],
            "输出目录变更只移除扫描所得子树素材并保留同前缀与手动重选文件",
            into: &failures
        )
        let videoDiscovery = try? MediaFileDiscovery.discover(in: [discoveryFixture], mode: .videoEnhance)
        check(videoDiscovery?.files.map(\.lastPathComponent) == ["03.MKV"], "文件夹扫描按任务过滤视频", into: &failures)
        try? FileManager.default.removeItem(at: discoveryFixture)

        let sensitiveInput = URL(fileURLWithPath: "/Users/alice/客户NDA/病历 身份证.jpg")
        let encodedSensitiveInput = URL(
            string: "file:///Volumes/%E7%A7%98%E5%AF%86%E5%8D%B7/title-GPS-secret.heic"
        )!
        let sensitiveOptions = ProcessingOptions(
            imageEngine: .faithful,
            scale: 3,
            interpolationFactor: 4,
            model: .fidelity,
            tileSize: 128,
            outputDirectory: URL(fileURLWithPath: "/Users/alice/客户NDA/输出"),
            chunkStorageLimitGB: 8,
            useTTA: true,
            videoCodec: .h264,
            videoQuality: .high,
            preserveMetadata: false,
            generativeSeed: 123,
            generativeColorAlignment: .none
        )
        let sensitiveToolStatus = ToolchainStatus(
            ffmpeg: URL(fileURLWithPath: "/Users/alice/private-tools/ffmpeg"),
            ffprobe: URL(fileURLWithPath: "/usr/bin/ffprobe"),
            realESRGAN: URL(fileURLWithPath: "/Applications/JiGuang Vision.app/Contents/Resources/tools/realesrgan-ncnn-vulkan"),
            realESRGANModels: URL(fileURLWithPath: "/Volumes/秘密卷/models/realesrgan"),
            rife: nil,
            rifeModel: nil,
            generativeModels: URL(fileURLWithPath: "/Users/alice/Library/secret-models")
        )
        let redactedSnapshot = DiagnosticPrivacy.makeSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            applicationVersion: "1.0.test",
            applicationBuild: "999",
            operatingSystem: "macOS Test",
            mode: .imageUpscale,
            options: sensitiveOptions,
            isProcessing: true,
            isScanning: false,
            inputSummary: DiagnosticPrivacy.summarizeInputs(
                [sensitiveInput, encodedSensitiveInput]
            ),
            completedOutputCount: 2,
            failureMessages: [
                "工具执行失败（退出码 7）\n'/Users/alice/客户NDA/病历 身份证.jpg'\ntitle=secret-tag GPS=31.2",
                "无法读取媒体信息：/Volumes/秘密卷/title-GPS-secret.heic",
            ],
            toolStatus: sensitiveToolStatus,
            bundleResourceURL: URL(
                fileURLWithPath: "/Applications/JiGuang Vision.app/Contents/Resources",
                isDirectory: true
            ),
            interruptedRemainingCount: 3,
            interruptedCompletedCount: 1,
            recoveryWarningCount: 2,
            logLineCount: 42
        )
        let redactedReport = DiagnosticPrivacy.redactedReport(from: redactedSnapshot)
        let privacySentinels = [
            "alice", "客户NDA", "病历", "身份证", "/Users/", "/Volumes/", "file://",
            "%E7", "secret-tag", "title-GPS-secret", "private-tools", "secret-models",
        ]
        check(
            privacySentinels.allSatisfy { !redactedReport.contains($0) }
                && redactedReport.contains("隐私级别：脱敏（默认）")
                && redactedReport.contains("输入 #001.jpg")
                && redactedReport.contains("输入 #002.heic")
                && redactedReport.contains("退出码 7")
                && redactedReport.contains("自定义目录（路径已隐藏）")
                && redactedReport.contains("已记录行数：42"),
            "默认诊断只使用结构化白名单且不泄漏路径、文件名、标签或原始日志",
            into: &failures
        )
        let retainedInputSummary = DiagnosticPrivacy.summarizeInputs(
            [sensitiveInput, encodedSensitiveInput],
            totalCount: 7
        )
        let retainedInputSnapshot = DiagnosticPrivacy.makeSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_700_000_000),
            applicationVersion: "1.0.test",
            applicationBuild: "999",
            operatingSystem: "macOS Test",
            mode: .imageUpscale,
            options: sensitiveOptions,
            isProcessing: false,
            isScanning: false,
            inputSummary: retainedInputSummary,
            completedOutputCount: 7,
            failureMessages: [],
            toolStatus: sensitiveToolStatus,
            bundleResourceURL: nil,
            interruptedRemainingCount: 0,
            interruptedCompletedCount: 0,
            recoveryWarningCount: 0,
            logLineCount: 0
        )
        let retainedInputReport = DiagnosticPrivacy.redactedReport(from: retainedInputSnapshot)
        check(
            retainedInputSnapshot.totalInputCount == 7
                && retainedInputSnapshot.inputFiles.count == 2
                && retainedInputReport.contains("匿名输入（展示 2/7）")
                && retainedInputReport.contains("其余 5 项未展开")
                && privacySentinels.allSatisfy { !retainedInputReport.contains($0) },
            "批次完成后仍可用无路径摘要准确报告原始输入总数",
            into: &failures
        )
        let incompleteModelRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-incomplete-model-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: incompleteModelRoot, withIntermediateDirectories: true)
        let incompleteModelSnapshot = DiagnosticPrivacy.makeSnapshot(
            applicationVersion: "1.0.test",
            applicationBuild: "999",
            operatingSystem: "macOS Test",
            mode: .imageUpscale,
            options: sensitiveOptions,
            isProcessing: false,
            isScanning: false,
            inputSummary: DiagnosticPrivacy.summarizeInputs([]),
            completedOutputCount: 0,
            failureMessages: ["处理环境未准备完成。缺少超分模型：照片保真（自然）"],
            toolStatus: ToolchainStatus(
                ffmpeg: URL(fileURLWithPath: "/usr/bin/true"),
                ffprobe: nil,
                realESRGAN: URL(fileURLWithPath: "/usr/bin/true"),
                realESRGANModels: incompleteModelRoot,
                rife: nil,
                rifeModel: nil
            ),
            bundleResourceURL: nil,
            interruptedRemainingCount: 0,
            interruptedCompletedCount: 0,
            recoveryWarningCount: 0,
            logLineCount: 0
        )
        let incompleteModelReport = DiagnosticPrivacy.redactedReport(from: incompleteModelSnapshot)
        check(
            incompleteModelReport.contains("Real-ESRGAN 模型（当前选择：照片保真（自然））：缺少")
                && !incompleteModelReport.contains("Real-ESRGAN 模型（当前选择：照片保真（自然））：已就绪"),
            "脱敏诊断按当前选择校验具体超分模型权重而非只检查目录",
            into: &failures
        )
        try? FileManager.default.removeItem(at: incompleteModelRoot)
        let safeFailure = DiagnosticPrivacy.safeFailureSummary(
            "工具执行失败（退出码 7） /Users/alice/客户NDA/secret.mov"
        )
        check(
            safeFailure.contains("退出码 7")
                && !safeFailure.contains("alice")
                && !safeFailure.contains("secret.mov"),
            "默认失败摘要保留错误类别和退出码但隐藏任意技术文本",
            into: &failures
        )
        check(
            DiagnosticPrivacy.safeFailureSummary(
                "无法读取媒体信息：生成式工作画布过大（最多约 4000 万像素）；请先裁切图片"
            ).contains("裁切")
                && DiagnosticPrivacy.safeFailureSummary(
                    "没有从视频中提取到可处理的画面"
                ).contains("画面轨道"),
            "安全失败摘要保留生成式大图与无视频画面的可执行建议",
            into: &failures
        )
        let diagnosticWriteRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-diagnostic-write-selftest-\(UUID().uuidString)", isDirectory: true)
        let diagnosticFile = diagnosticWriteRoot.appendingPathComponent("report.txt")
        try? FileManager.default.createDirectory(at: diagnosticWriteRoot, withIntermediateDirectories: true)
        try? Data("old".utf8).write(to: diagnosticFile)
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o644)],
            ofItemAtPath: diagnosticFile.path
        )
        let oldDiagnosticPermissions = ((try? FileManager.default.attributesOfItem(
            atPath: diagnosticFile.path
        )[.posixPermissions]) as? NSNumber)?.intValue ?? 0
        let diagnosticWriteSucceeded: Bool
        do {
            try DiagnosticReportFileWriter.write(redactedReport, to: diagnosticFile)
            let attributes = try FileManager.default.attributesOfItem(atPath: diagnosticFile.path)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            let temporaryResidue = try FileManager.default.contentsOfDirectory(atPath: diagnosticWriteRoot.path)
                .contains { $0.hasPrefix(".jgv-diagnostics-") }
            diagnosticWriteSucceeded = (try String(contentsOf: diagnosticFile, encoding: .utf8)) == redactedReport
                && oldDiagnosticPermissions & 0o777 == 0o644
                && permissions & 0o777 == 0o600
                && !temporaryResidue
        } catch {
            diagnosticWriteSucceeded = false
        }
        check(
            diagnosticWriteSucceeded,
            "诊断报告原子替换并以仅所有者可读写权限落盘",
            into: &failures
        )
        try? FileManager.default.removeItem(at: diagnosticWriteRoot)
        check(UpscaleModel.general.inferenceScale(for: 2) == 4, "通用模型以原生 4x 推理", into: &failures)
        check(UpscaleModel.fidelity.inferenceScale(for: 3) == 4, "照片保真模型以原生 4x 推理", into: &failures)
        check(UpscaleModel.fidelity.requiredModelFilenames == ["realesrnet-x4plus.param", "realesrnet-x4plus.bin"], "照片保真模型文件定义正确", into: &failures)
        check(UpscaleModel.animeDetailed.inferenceScale(for: 3) == 4, "动漫细节模型以原生 4x 推理", into: &failures)
        check(UpscaleModel.anime.inferenceScale(for: 2) == 2, "动漫视频模型使用原生 2x 权重", into: &failures)
        let illustrationSamples = [
            [VisualClassificationObservation(identifier: "art", confidence: 0.107)],
            [VisualClassificationObservation(identifier: "art", confidence: 0.478)],
            [VisualClassificationObservation(identifier: "painting", confidence: 0.669)]
        ]
        let illustrationDecision = ModelRecommendationEngine.decide(samples: illustrationSamples, expectsImages: true)
        check(illustrationDecision?.recommendedModel == .animeDetailed, "批量插画推荐动漫细节模型", into: &failures)
        check(illustrationDecision?.confidenceTitle == "高置信度", "批量证据提升推荐置信度", into: &failures)
        let photoDecision = ModelRecommendationEngine.decide(
            samples: [[VisualClassificationObservation(identifier: "outdoor", confidence: 0.91)]],
            expectsImages: true
        )
        check(photoDecision?.recommendedModel == .general, "真实照片推荐照片模型", into: &failures)
        let animatedVideoDecision = ModelRecommendationEngine.decide(samples: illustrationSamples, expectsImages: false)
        check(animatedVideoDecision?.recommendedModel == .anime, "动画视频推荐快速连续帧模型", into: &failures)
        check(ProcessingOptions(scale: 5).validationIssue(for: .imageUpscale) != nil, "拒绝无效超分倍率", into: &failures)
        check(ProcessingOptions(interpolationFactor: 3).validationIssue(for: .videoInterpolate) != nil, "拒绝无效补帧倍率", into: &failures)
        check(ProcessingOptions(tileSize: 16).validationIssue(for: .imageUpscale) != nil, "拒绝过小分块", into: &failures)
        let generativeOptions = ProcessingOptions(imageEngine: .generative, scale: 4, generativeSeed: 42)
        check(generativeOptions.validationIssue(for: .imageUpscale) == nil, "生成式模式接受固定 4x", into: &failures)
        check(ProcessingOptions(imageEngine: .generative, scale: 2, tileSize: 256, useTTA: true).validationIssue(for: .imageUpscale) == nil, "切换生成式模式保留忠实参数", into: &failures)
        check(!generativeOptions.usesGenerativeImageEngine(for: .videoUpscale), "视频任务不会误用生成式图片引擎", into: &failures)
        check(GenerativeImageProcessor.tilePositions(length: 1_000) == [0, 448, 488], "生成式分块完整覆盖尾部", into: &failures)
        let healthyImageMetrics = ImageQualityMetrics(
            sampleWidth: 192,
            sampleHeight: 128,
            inputVisibleFraction: 1,
            outputVisibleFraction: 1,
            alphaMeanAbsoluteError: 0,
            inputLumaMean: 0.48,
            outputLumaMean: 0.49,
            inputLumaStandardDeviation: 0.2,
            outputLumaStandardDeviation: 0.21,
            rgbMeanAbsoluteError: 0.04,
            lumaCorrelation: 0.92,
            gradientCorrelation: 0.78,
            inputHalfPeriodicity: 0.55,
            outputHalfPeriodicity: 0.57
        )
        check(ImageQualityAuditor.validationIssue(for: healthyImageMetrics, profile: .faithful) == nil, "图片质量闸门接受正常忠实输出", into: &failures)
        let transparentMetrics = qualityMetrics(
            basedOn: healthyImageMetrics,
            outputVisibleFraction: 0.01,
            alphaMeanAbsoluteError: 0.99
        )
        check(ImageQualityAuditor.validationIssue(for: transparentMetrics, profile: .faithful)?.contains("透明") == true, "图片质量闸门拒绝透明坏图", into: &failures)
        let blankMetrics = qualityMetrics(
            basedOn: healthyImageMetrics,
            outputLumaStandardDeviation: 0.001
        )
        check(ImageQualityAuditor.validationIssue(for: blankMetrics, profile: .faithful)?.contains("纯色或空白") == true, "图片质量闸门拒绝空白坏图", into: &failures)
        let repeatedGridMetrics = qualityMetrics(
            basedOn: healthyImageMetrics,
            inputHalfPeriodicity: 0.45,
            outputHalfPeriodicity: 0.94
        )
        check(ImageQualityAuditor.validationIssue(for: repeatedGridMetrics, profile: .faithful)?.contains("重复网格") == true, "图片质量闸门拒绝重复网格", into: &failures)
        let changedStructureMetrics = qualityMetrics(
            basedOn: healthyImageMetrics,
            rgbMeanAbsoluteError: 0.214,
            lumaCorrelation: -0.08,
            gradientCorrelation: 0.06
        )
        check(ImageQualityAuditor.validationIssue(for: changedStructureMetrics, profile: .faithful)?.contains("结构不一致") == true, "忠实路线拒绝主体结构失配", into: &failures)
        check(ImageQualityAuditor.validationIssue(for: changedStructureMetrics, profile: .generative) == nil, "生成式路线允许合理创意变化", into: &failures)
        let normalOrientationSize = ImageQualityAuditor.orientedPixelSize(width: 40, height: 20, orientation: 1)
        check(normalOrientationSize.width == 40 && normalOrientationSize.height == 20, "普通图片方向保持尺寸", into: &failures)
        let portraitOrientationSize = ImageQualityAuditor.orientedPixelSize(width: 40, height: 20, orientation: 6)
        check(portraitOrientationSize.width == 20 && portraitOrientationSize.height == 40, "EXIF 竖拍方向交换尺寸", into: &failures)
        let orientationFixtureRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-orientation-selftest-\(UUID().uuidString)", isDirectory: true)
        let orientedJPEG = orientationFixtureRoot.appendingPathComponent("oriented.jpg")
        let normalizedPNG = orientationFixtureRoot.appendingPathComponent("normalized.png")
        try? FileManager.default.createDirectory(at: orientationFixtureRoot, withIntermediateDirectories: true)
        let wroteOrientationFixture = writeOrientationFixture(to: orientedJPEG)
        check(
            wroteOrientationFixture && ImageQualityAuditor.orientation(at: orientedJPEG) == 6,
            "读取真实图片 EXIF 方向",
            into: &failures
        )
        var normalizedOrientationIsCorrect = false
        if wroteOrientationFixture,
           (try? ImageQualityAuditor.writeOrientationNormalizedPNG(from: orientedJPEG, to: normalizedPNG)) != nil,
           let normalizedSize = try? ImageQualityAuditor.orientedPixelSize(at: normalizedPNG) {
            normalizedOrientationIsCorrect = ImageQualityAuditor.orientation(at: normalizedPNG) == 1 &&
                normalizedSize.width == 20 && normalizedSize.height == 40
        }
        check(normalizedOrientationIsCorrect, "真实 EXIF 竖拍图片转正并清除方向标记", into: &failures)
        check(
            MediaProcessor.requiresNormalizedImageInput(URL(fileURLWithPath: "/tmp/landscape.HEIC"), orientation: 1)
                && MediaProcessor.requiresNormalizedImageInput(URL(fileURLWithPath: "/tmp/scan.tiff"), orientation: 1)
                && MediaProcessor.requiresNormalizedImageInput(URL(fileURLWithPath: "/tmp/portrait.jpg"), orientation: 6)
                && !MediaProcessor.requiresNormalizedImageInput(URL(fileURLWithPath: "/tmp/photo.JPG"), orientation: 1),
            "非原生格式与旋转图片统一经 ImageIO 转换，正向 JPEG/PNG/WebP 直接推理",
            into: &failures
        )
        let landscapeHEIC = orientationFixtureRoot.appendingPathComponent("landscape.heic")
        let normalizedHEIC = orientationFixtureRoot.appendingPathComponent("landscape-normalized.png")
        if writeLandscapeHEICFixture(to: landscapeHEIC) {
            var normalizedHEICSize: (width: Int, height: Int)?
            if (try? ImageQualityAuditor.writeOrientationNormalizedPNG(from: landscapeHEIC, to: normalizedHEIC)) != nil {
                normalizedHEICSize = try? ImageQualityAuditor.orientedPixelSize(at: normalizedHEIC)
            }
            check(
                normalizedHEICSize?.width == 1200 && normalizedHEICSize?.height == 700,
                "正向横拍分块 HEIC 完整转换，不会被裁成 512×512 首块",
                into: &failures
            )
        } else {
            print("跳过：当前系统无法编码 HEIC 夹具，仅验证转换路线")
        }
        try? FileManager.default.removeItem(at: orientationFixtureRoot)
    }

    private static func qualityMetrics(
        basedOn base: ImageQualityMetrics,
        outputVisibleFraction: Double? = nil,
        alphaMeanAbsoluteError: Double? = nil,
        outputLumaStandardDeviation: Double? = nil,
        rgbMeanAbsoluteError: Double? = nil,
        lumaCorrelation: Double? = nil,
        gradientCorrelation: Double? = nil,
        inputHalfPeriodicity: Double? = nil,
        outputHalfPeriodicity: Double? = nil
    ) -> ImageQualityMetrics {
        ImageQualityMetrics(
            sampleWidth: base.sampleWidth,
            sampleHeight: base.sampleHeight,
            inputVisibleFraction: base.inputVisibleFraction,
            outputVisibleFraction: outputVisibleFraction ?? base.outputVisibleFraction,
            alphaMeanAbsoluteError: alphaMeanAbsoluteError ?? base.alphaMeanAbsoluteError,
            inputLumaMean: base.inputLumaMean,
            outputLumaMean: base.outputLumaMean,
            inputLumaStandardDeviation: base.inputLumaStandardDeviation,
            outputLumaStandardDeviation: outputLumaStandardDeviation ?? base.outputLumaStandardDeviation,
            rgbMeanAbsoluteError: rgbMeanAbsoluteError ?? base.rgbMeanAbsoluteError,
            lumaCorrelation: lumaCorrelation ?? base.lumaCorrelation,
            gradientCorrelation: gradientCorrelation ?? base.gradientCorrelation,
            inputHalfPeriodicity: inputHalfPeriodicity ?? base.inputHalfPeriodicity,
            outputHalfPeriodicity: outputHalfPeriodicity ?? base.outputHalfPeriodicity
        )
    }

    private static func writeSceneCutFixture(
        to url: URL,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat
    ) -> Bool {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: 64,
                height: 64,
                bitsPerComponent: 8,
                bytesPerRow: 64 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                "public.png" as CFString,
                1,
                nil
              ) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    private static func writeOrientationFixture(to url: URL) -> Bool {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: 40,
                height: 20,
                bitsPerComponent: 8,
                bytesPerRow: 40 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return false }
        context.setFillColor(red: 0.95, green: 0.15, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        context.setFillColor(red: 0.1, green: 0.25, blue: 0.95, alpha: 1)
        context.fill(CGRect(x: 20, y: 0, width: 20, height: 20))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                "public.jpeg" as CFString,
                1,
                nil
              ) else { return false }
        let properties: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImageDestinationLossyCompressionQuality: 1.0,
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    /// ImageIO stores HEIC images larger than 512 px as a grid of 512×512
    /// tiles, the layout FFmpeg reduced to its first tile.
    private static func writeLandscapeHEICFixture(to url: URL) -> Bool {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: 1200,
                height: 700,
                bitsPerComponent: 8,
                bytesPerRow: 1200 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return false }
        context.setFillColor(red: 0.9, green: 0.6, blue: 0.1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 700))
        context.setFillColor(red: 0.1, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 600, y: 0, width: 600, height: 700))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(
                url as CFURL,
                "public.heic" as CFString,
                1,
                nil
              ) else { return false }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }
}

private extension ProgressUpdate.Kind {
    var isLogForSelfTest: Bool {
        if case .log = self { return true }
        return false
    }
}
