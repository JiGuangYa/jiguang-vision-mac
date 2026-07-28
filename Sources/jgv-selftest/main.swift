import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

@main
struct SelfTest {
    private static var checkCount = 0

    static func main() async {
        var failures: [String] = []

        let boundedOutput = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: [String(repeating: "z", count: 4_096)],
            maximumCapturedOutputBytes: 128
        )
        check(
            boundedOutput.map(ProcessRunner.capturedOutputWasTruncated) == true
                && boundedOutput?.hasSuffix(String(repeating: "z", count: 128)) == true,
            "外部进程诊断输出有界并保留末尾",
            into: &failures
        )
        let cancellationStarted = Date()
        let cancellationTask = Task {
            try await ProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"]
            )
        }
        cancellationTask.cancel()
        let cancellationWasImmediate: Bool
        do {
            _ = try await cancellationTask.value
            cancellationWasImmediate = false
        } catch {
            cancellationWasImmediate = Date().timeIntervalSince(cancellationStarted) < 2
        }
        check(cancellationWasImmediate, "启动窗口取消不会继续运行子进程", into: &failures)

        let stubbornRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let stubbornReady = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-stubborn-ready-\(UUID().uuidString)")
        let stubbornTask = Task {
            try await stubbornRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "trap '' TERM; printf ready > \"$1\"; exec /bin/sleep 30",
                    "jgv-selftest",
                    stubbornReady.path,
                ]
            )
        }
        let stubbornProcessStarted = await waitForFile(at: stubbornReady, timeout: 2)
        let stubbornCancellationStarted = Date()
        stubbornRunner.cancel()
        let stubbornProcessWasCancelled: Bool
        do {
            _ = try await stubbornTask.value
            stubbornProcessWasCancelled = false
        } catch ProcessorError.cancelled {
            stubbornProcessWasCancelled = true
        } catch {
            stubbornProcessWasCancelled = false
        }
        check(
            stubbornProcessStarted
                && stubbornProcessWasCancelled
                && Date().timeIntervalSince(stubbornCancellationStarted) < 1.5,
            "忽略温和信号的外部进程会在宽限期后强制取消",
            into: &failures
        )
        try? FileManager.default.removeItem(at: stubbornReady)

        let reuseRunner = ProcessRunner(cancellationEscalationDelay: 0.15)
        let firstProcessReady = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-reuse-ready-\(UUID().uuidString)")
        let firstProcessTask = Task {
            try await reuseRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "printf ready > \"$1\"; exec /bin/sleep 30",
                    "jgv-selftest",
                    firstProcessReady.path,
                ]
            )
        }
        let firstProcessStarted = await waitForFile(at: firstProcessReady, timeout: 2)
        reuseRunner.cancel()
        let firstProcessWasCancelled: Bool
        do {
            _ = try await firstProcessTask.value
            firstProcessWasCancelled = false
        } catch ProcessorError.cancelled {
            firstProcessWasCancelled = true
        } catch {
            firstProcessWasCancelled = false
        }
        let nextProcessCompleted = (try? await reuseRunner.run(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["0.3"]
        )) != nil
        check(
            firstProcessStarted && firstProcessWasCancelled && nextProcessCompleted,
            "上一进程的延迟强制终止不会误伤下一任务",
            into: &failures
        )
        try? FileManager.default.removeItem(at: firstProcessReady)

        var frameProgress = PercentProgressCoalescer(expectedItemCount: 240)
        let coalescedFramePercents = (0..<240).compactMap { _ in
            frameProgress.consume(reportedPercent: 0)
        }
        check(
            coalescedFramePercents.count < 100
                && coalescedFramePercents.last == 100
                && zip(coalescedFramePercents, coalescedFramePercents.dropFirst()).allSatisfy { $0.0 < $0.1 },
            "逐帧零百分比合并为单调有界进度",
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
                && MediaProcessor.imageQualityAuditConcurrency(activeProcessorCount: 64) == 4,
            "图片质量审计并发度按 CPU 自适应且严格限制为四路",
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
        check(abs((MediaProcessor.parseClockDuration("00:01:02.125000000") ?? 0) - 62.125) < 0.000001, "解析 Matroska 音轨时长", into: &failures)
        check(SupportedMedia.accepts(URL(fileURLWithPath: "/tmp/a.HEIC"), for: .imageUpscale), "识别 HEIC 图片", into: &failures)
        check(!SupportedMedia.accepts(URL(fileURLWithPath: "/tmp/a.HEIC"), for: .videoUpscale), "拒绝把图片作为视频", into: &failures)
        check(SupportedMedia.accepts(URL(fileURLWithPath: "/tmp/a.MKV"), for: .videoEnhance), "识别 MKV 视频", into: &failures)
        let discoveryFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-discovery-selftest-\(UUID().uuidString)", isDirectory: true)
        let nestedDiscoveryDirectory = discoveryFixture.appendingPathComponent("nested", isDirectory: true)
        let hiddenDiscoveryDirectory = discoveryFixture.appendingPathComponent(".hidden", isDirectory: true)
        let packageDirectory = discoveryFixture.appendingPathComponent("Ignored.app", isDirectory: true)
        let fakeImageDirectory = discoveryFixture.appendingPathComponent("fake.jpg", isDirectory: true)
        try? FileManager.default.createDirectory(at: nestedDiscoveryDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: hiddenDiscoveryDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: fakeImageDirectory, withIntermediateDirectories: true)
        let firstImage = discoveryFixture.appendingPathComponent("01.JPG")
        let secondImage = nestedDiscoveryDirectory.appendingPathComponent("02.png")
        try? Data("image-one".utf8).write(to: firstImage)
        try? Data("image-two".utf8).write(to: secondImage)
        try? Data("video".utf8).write(to: discoveryFixture.appendingPathComponent("03.MKV"))
        try? Data("hidden".utf8).write(to: hiddenDiscoveryDirectory.appendingPathComponent("hidden.png"))
        try? Data("package".utf8).write(to: packageDirectory.appendingPathComponent("inside.png"))
        try? Data("text".utf8).write(to: discoveryFixture.appendingPathComponent("notes.txt"))
        try? FileManager.default.createSymbolicLink(
            at: discoveryFixture.appendingPathComponent("linked.png"),
            withDestinationURL: firstImage
        )
        try? FileManager.default.createSymbolicLink(
            at: discoveryFixture.appendingPathComponent("linked-folder"),
            withDestinationURL: nestedDiscoveryDirectory
        )
        let imageDiscovery = try? MediaFileDiscovery.discover(
            in: [discoveryFixture, discoveryFixture, discoveryFixture.appendingPathComponent("missing")],
            mode: .imageUpscale
        )
        check(
            imageDiscovery?.files.map(\.lastPathComponent) == ["01.JPG", "02.png"],
            "文件夹扫描只加入支持的普通图片",
            into: &failures
        )
        check(
            (imageDiscovery?.skippedEntryCount ?? 0) >= 3,
            "文件夹扫描跳过目录伪装、符号链接和缺失目录",
            into: &failures
        )
        let videoDiscovery = try? MediaFileDiscovery.discover(in: [discoveryFixture], mode: .videoEnhance)
        check(videoDiscovery?.files.map(\.lastPathComponent) == ["03.MKV"], "文件夹扫描按任务过滤视频", into: &failures)
        try? FileManager.default.removeItem(at: discoveryFixture)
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
        try? FileManager.default.removeItem(at: orientationFixtureRoot)
        check(GenerativeModelInstaller.expectedArtifactCount == 16, "模型安装器精确校验 16 个 Core ML 文件", into: &failures)
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "JiGuang/models/vosr-coreml/file.bin\n") == nil,
            "模型 ZIP 接受安全相对路径",
            into: &failures
        )
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "../escape.bin\n") == "../escape.bin",
            "模型 ZIP 拒绝父目录穿越",
            into: &failures
        )
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "/tmp/escape.bin\n") == "/tmp/escape.bin",
            "模型 ZIP 拒绝绝对路径",
            into: &failures
        )
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "C:\\escape.bin\n") == "C:\\escape.bin",
            "模型 ZIP 拒绝盘符路径",
            into: &failures
        )
        let symbolicLinkListing = "lrwxr-xr-x  3.0 unx  6 bx  6 stor 26-Jul-28 00:00 models/link"
        check(
            GenerativeModelInstaller.firstSymbolicLink(in: symbolicLinkListing) == "models/link",
            "模型 ZIP 拒绝符号链接",
            into: &failures
        )
        let archiveMetadata = "-rw-r--r--  3.0 unx  123 bx  10 defN 26-Jul-28 00:00 models/file.bin"
        check(GenerativeModelInstaller.archiveExpandedBytes(in: archiveMetadata) == 123, "模型 ZIP 预检解压体积", into: &failures)
        let installerFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-installer-selftest-\(UUID().uuidString)", isDirectory: true)
        let fixtureModelRoot = installerFixture.appendingPathComponent("models/vosr-coreml", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: fixtureModelRoot.appendingPathComponent("VOSRSD2Encoder.mlmodelc", isDirectory: true),
            withIntermediateDirectories: true
        )
        check(
            GenerativeModelInstaller.resolveBundleRoot(in: installerFixture) == fixtureModelRoot,
            "模型安装器识别标准目录结构",
            into: &failures
        )
        try? FileManager.default.removeItem(at: installerFixture)
        let legacyOptions = try? JSONDecoder().decode(
            ProcessingOptions.self,
            from: Data("{\"scale\":3,\"interpolationFactor\":2,\"model\":\"realesrgan-x4plus\",\"tileSize\":0,\"chunkStorageLimitGB\":6,\"useTTA\":false,\"videoCodec\":\"automatic\",\"videoQuality\":\"balanced\",\"preserveMetadata\":true}".utf8)
        )
        check(legacyOptions?.imageEngine == .faithful && legacyOptions?.generativeSeed == 42, "旧设置自动迁移到忠实引擎", into: &failures)
        check(VideoQuality.high.audioBitrate == "256k", "高质量音频码率", into: &failures)
        check(
            MediaProcessor.hardwareEncoderPreflightSizes(targetWidth: 3840, targetHeight: 2160) == [
                EncoderPreflightSize(width: 3840, height: 2160),
                EncoderPreflightSize(width: 1280, height: 720),
            ],
            "硬件编码先检查目标分辨率，失败时才准备 720p 诊断",
            into: &failures
        )
        check(
            MediaProcessor.hardwareEncoderPreflightSizes(targetWidth: 1281, targetHeight: 721) == [
                EncoderPreflightSize(width: 1280, height: 720),
            ],
            "目标分辨率等于 720p 时合并重复诊断",
            into: &failures
        )

        let advancedOptions = ProcessingOptions(
            scale: 3,
            interpolationFactor: 4,
            model: .animeDetailed,
            tileSize: 256,
            outputDirectory: URL(fileURLWithPath: "/tmp/output"),
            chunkStorageLimitGB: 12,
            useTTA: true,
            videoCodec: .h264,
            videoQuality: .high,
            preserveMetadata: false
        )
        let roundTrip = try? JSONDecoder().decode(
            ProcessingOptions.self,
            from: JSONEncoder().encode(advancedOptions)
        )
        check(roundTrip == advancedOptions, "高级设置可持久化", into: &failures)
        let settingsSuite = "JiGuangVisionMac.SelfTest.\(UUID().uuidString)"
        if let settingsDefaults = UserDefaults(suiteName: settingsSuite) {
            let store = AppSettingsStore(defaults: settingsDefaults, key: "settings")
            let saved = SavedAppSettings(mode: .videoEnhance, options: advancedOptions)
            store.save(saved)
            check(store.load() == saved, "设置存储可跨启动恢复", into: &failures)
            store.reset()
            check(store.load() == nil, "设置可以恢复默认", into: &failures)
            settingsDefaults.removePersistentDomain(forName: settingsSuite)
        } else {
            failures.append("创建隔离设置存储")
            failures.append("设置可以恢复默认")
        }
        check(
            MediaProcessor.hasAlternatingBlackPattern([16, 80, 16, 82, 16, 79, 16, 81]),
            "识别交替黑帧",
            into: &failures
        )
        check(
            !MediaProcessor.hasAlternatingBlackPattern([16, 16, 16, 16, 16, 16, 16, 16]),
            "允许正常全黑片段",
            into: &failures
        )
        check(
            !MediaProcessor.hasAlternatingBlackPattern([70, 72, 68, 71, 69, 73, 70, 72]),
            "允许正常连续画面",
            into: &failures
        )
        let timelineInput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 10, frameCount: 240, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [10], audioStreamStartTimes: [0.1]
        )
        let timelineOutput = MediaProbe(
            width: 128, height: 96, fps: 48, duration: 10, frameCount: 480, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [10.02], audioStreamStartTimes: [0.1]
        )
        check(MediaProcessor.audioTimelineIssue(input: timelineInput, output: timelineOutput) == nil, "允许正常音画时间线", into: &failures)
        let shortAudioOutput = MediaProbe(
            width: 128, height: 96, fps: 48, duration: 10, frameCount: 480, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [8], audioStreamStartTimes: [0.1]
        )
        check(MediaProcessor.audioTimelineIssue(input: timelineInput, output: shortAudioOutput)?.contains("时长漂移") == true, "识别音轨时长漂移", into: &failures)
        let shiftedAudioOutput = MediaProbe(
            width: 128, height: 96, fps: 48, duration: 10, frameCount: 480, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [10], audioStreamStartTimes: [0.8]
        )
        check(MediaProcessor.audioTimelineIssue(input: timelineInput, output: shiftedAudioOutput)?.contains("起点漂移") == true, "识别音轨起点漂移", into: &failures)
        let mixedCodecInput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 3,
            audioStreamCodecs: ["aac", "flac", "alac"]
        )
        let mixedPlan = MediaProcessor.audioMuxPlan(for: mixedCodecInput, bitrate: "192k")
        check(mixedPlan.map(\.outputCodec) == ["aac", "aac", "alac"], "仅转换 MP4 不兼容音轨", into: &failures)
        check(mixedPlan.map(\.copiesSource) == [true, false, true], "兼容音轨保持无损复制", into: &failures)
        check(mixedPlan[1].bitrate == "192k", "转码音轨使用质量档码率", into: &failures)
        let mixedCodecOutput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 3,
            audioStreamCodecs: ["aac", "aac", "alac"]
        )
        check(MediaProcessor.audioCodecIssue(input: mixedCodecInput, output: mixedCodecOutput) == nil, "验收正确的逐音轨编码策略", into: &failures)
        let wrongCodecOutput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 3,
            audioStreamCodecs: ["aac", "flac", "alac"]
        )
        check(MediaProcessor.audioCodecIssue(input: mixedCodecInput, output: wrongCodecOutput)?.contains("第 2 条") == true, "拒绝未转换的不兼容音轨", into: &failures)
        check(
            abs(MediaProcessor.longestFreezeDuration(
                in: "lavfi.freezedetect.freeze_start: 1.875\n",
                analyzedDuration: 4
            ) - 2.125) < 0.0001,
            "识别持续到采样结尾的冻结",
            into: &failures
        )
        check(MediaProcessor.longestFreezeDuration(in: "", analyzedDuration: 4) == 0, "允许正常运动画面", into: &failures)
        let batchedFreezeOutput = """
        [freezedetect@jgv0 @ 0x1] lavfi.freezedetect.freeze_start: 0.25
        [freezedetect@jgv0 @ 0x1] lavfi.freezedetect.freeze_duration: 1.75
        [freezedetect@jgv0 @ 0x1] lavfi.freezedetect.freeze_end: 2
        [freezedetect@jgv1 @ 0x2] lavfi.freezedetect.freeze_start: 0.5
        [freezedetect@jgv7 @ 0x3] lavfi.freezedetect.freeze_duration: 99
        """
        check(
            MediaProcessor.longestFreezeDurations(
                in: batchedFreezeOutput,
                analyzedDurations: [3, 2]
            ) == [1.75, 1.5],
            "单进程冻结审计按窗口隔离检测结果",
            into: &failures
        )
        check(MediaProcessor.temporalSampleStarts(duration: 60) == [0, 14.25, 28.5, 42.75, 57], "长视频抽查五个时段", into: &failures)

        let processor = MediaProcessor()
        let input = URL(fileURLWithPath: "/tmp/demo.mov")
        let options = ProcessingOptions(scale: 4, interpolationFactor: 2)
        let outputName = processor.suggestedOutputURL(for: input, mode: .videoEnhance, options: options).lastPathComponent
        check(outputName == "demo-AI-4x-RIFE-2xFPS.mp4", "自动生成输出文件名", into: &failures)

        let recoveryFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-recovery-selftest-\(UUID().uuidString)", isDirectory: true)
        let recoveryOutputDirectory = recoveryFixture.appendingPathComponent("JiGuang Vision Output", isDirectory: true)
        try? FileManager.default.createDirectory(at: recoveryOutputDirectory, withIntermediateDirectories: true)
        let preferredOutput = recoveryOutputDirectory.appendingPathComponent("result.png")
        let stagedOutput = recoveryOutputDirectory.appendingPathComponent(".staged-output.png")
        try? Data("existing".utf8).write(to: preferredOutput)
        try? Data("validated".utf8).write(to: stagedOutput)
        let committedCollision = try? AtomicOutputCommitter.commit(
            stagedOutput: stagedOutput,
            preferredDestination: preferredOutput
        )
        check(committedCollision?.lastPathComponent == "result-2.png", "原子提交遇到同名文件自动编号", into: &failures)
        check((try? Data(contentsOf: preferredOutput)) == Data("existing".utf8), "原子提交不覆盖既有输出", into: &failures)
        check(committedCollision.flatMap { try? Data(contentsOf: $0) } == Data("validated".utf8), "原子提交保留暂存文件内容", into: &failures)

        let pendingInputA = recoveryFixture.appendingPathComponent("a.png")
        let pendingInputB = recoveryFixture.appendingPathComponent("b.png")
        let recoveryWorkDirectory = recoveryOutputDirectory.appendingPathComponent(".jgv-image-test", isDirectory: true)
        try? FileManager.default.createDirectory(at: recoveryWorkDirectory, withIntermediateDirectories: true)
        var pendingSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 123),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [pendingInputA, pendingInputB]
        )
        pendingSession.registerWorkDirectory(recoveryWorkDirectory)
        pendingSession.markCompleted(input: pendingInputA, output: preferredOutput)
        check(pendingSession.remainingInputs == [pendingInputB], "恢复记录只保留未完成输入", into: &failures)
        check(pendingSession.completedOutputs == [preferredOutput.standardizedFileURL], "恢复记录保存已完成输出", into: &failures)
        let recoveryStore = ProcessingSessionStore(fileURL: recoveryFixture.appendingPathComponent("pending-session.json"))
        try? recoveryStore.save(pendingSession)
        check(
            (try? recoveryStore.load()) == pendingSession
                && recoveryStore.loadForLaunch() == .session(pendingSession),
            "恢复记录可原子持久化并由启动路径读取",
            into: &failures
        )

        let journalInputA = recoveryFixture.appendingPathComponent("journal-a.png")
        let journalInputB = recoveryFixture.appendingPathComponent("journal-b.png")
        let journalOutputA = recoveryOutputDirectory.appendingPathComponent("journal-a-output.png")
        let journalOutputB = recoveryOutputDirectory.appendingPathComponent("journal-b-output.png")
        var expectedJournalSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 456),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA, journalInputB]
        )
        let journalStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("journal-session.json")
        )
        try? journalStore.save(expectedJournalSession)
        let journalBaseline = try? Data(contentsOf: journalStore.fileURL)
        try? journalStore.append([
            .workDirectory(recoveryWorkDirectory),
            .completed(input: journalInputA, output: journalOutputA),
        ], to: expectedJournalSession.identifier)
        expectedJournalSession.registerWorkDirectory(recoveryWorkDirectory)
        expectedJournalSession.markCompleted(input: journalInputA, output: journalOutputA)
        check(
            (try? Data(contentsOf: journalStore.fileURL)) == journalBaseline
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复增量日志不重写原子基线且可完整回放",
            into: &failures
        )
        try? journalStore.append([
            .completed(input: journalInputB, output: journalOutputB),
        ], to: UUID())
        check(
            (try? journalStore.load()) == expectedJournalSession,
            "恢复日志忽略其他任务的残留记录",
            into: &failures
        )
        if let handle = try? FileHandle(forWritingTo: journalStore.journalFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{\"truncated\"".utf8))
            try? handle.close()
        }
        check(
            (try? journalStore.load()) == expectedJournalSession,
            "恢复读取只容忍未结束的最后半行",
            into: &failures
        )
        try? journalStore.append([
            .completed(input: journalInputB, output: journalOutputB),
        ], to: expectedJournalSession.identifier)
        expectedJournalSession.markCompleted(input: journalInputB, output: journalOutputB)
        let repairedJournal = try? Data(contentsOf: journalStore.journalFileURL)
        check(
            (try? journalStore.load()) == expectedJournalSession
                && repairedJournal?.range(of: Data("{\"truncated\"".utf8)) == nil,
            "恢复追加先移除截断尾行再持久化后续有效记录",
            into: &failures
        )

        var validTailSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 567),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA]
        )
        let validTailStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("valid-tail-session.json")
        )
        try? validTailStore.save(validTailSession)
        try? validTailStore.append([
            .completed(input: journalInputA, output: journalOutputA),
        ], to: validTailSession.identifier)
        validTailSession.markCompleted(input: journalInputA, output: journalOutputA)
        if var validTailData = try? Data(contentsOf: validTailStore.journalFileURL),
           validTailData.last == 0x0A {
            validTailData.removeLast()
            try? validTailData.write(to: validTailStore.journalFileURL)
        }
        check(
            (try? validTailStore.load()) == validTailSession,
            "没有换行但 JSON 完整的最后日志仍会回放",
            into: &failures
        )
        try? validTailStore.append([
            .workDirectory(recoveryWorkDirectory),
        ], to: validTailSession.identifier)
        validTailSession.registerWorkDirectory(recoveryWorkDirectory)
        check(
            (try? validTailStore.load()) == validTailSession
                && (try? Data(contentsOf: validTailStore.journalFileURL))?.last == 0x0A,
            "继续追加会保留并结束完整的无换行日志",
            into: &failures
        )

        let invalidSchemaTailStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("invalid-schema-tail-session.json")
        )
        let invalidSchemaTailSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 589),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA]
        )
        try? invalidSchemaTailStore.save(invalidSchemaTailSession)
        let invalidSchemaTail = Data("{\"broken\":true}".utf8)
        try? invalidSchemaTail.write(to: invalidSchemaTailStore.journalFileURL)
        let invalidSchemaAppendWasRejected: Bool
        do {
            try invalidSchemaTailStore.append([
                .completed(input: journalInputA, output: journalOutputA),
            ], to: invalidSchemaTailSession.identifier)
            invalidSchemaAppendWasRejected = false
        } catch is DecodingError {
            invalidSchemaAppendWasRejected = true
        } catch {
            invalidSchemaAppendWasRejected = false
        }
        let invalidSchemaTailOutcome = invalidSchemaTailStore.loadForLaunch(
            quarantineDate: Date(timeIntervalSince1970: 3_456)
        )
        let invalidSchemaTailArchive: URL?
        if case .corruptFilesArchived(let archive) = invalidSchemaTailOutcome {
            invalidSchemaTailArchive = archive
        } else {
            invalidSchemaTailArchive = nil
        }
        check(
            invalidSchemaAppendWasRejected
                && invalidSchemaTailArchive?.lastPathComponent.hasPrefix("corrupt-recovery-3456-") == true
                && invalidSchemaTailArchive.flatMap {
                    try? Data(contentsOf: $0.appendingPathComponent(invalidSchemaTailStore.journalFileURL.lastPathComponent))
                } == invalidSchemaTail,
            "无换行但语法完整的错误结构不会被当作半写尾行",
            into: &failures
        )

        let corruptJournalStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("corrupt-journal-session.json")
        )
        let corruptJournalSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 678),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA, journalInputB]
        )
        try? corruptJournalStore.save(corruptJournalSession)
        try? corruptJournalStore.append([
            .completed(input: journalInputA, output: journalOutputA),
        ], to: corruptJournalSession.identifier)
        if let handle = try? FileHandle(forWritingTo: corruptJournalStore.journalFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{\"broken\":true}\n".utf8))
            try? handle.close()
        }
        try? corruptJournalStore.append([
            .completed(input: journalInputB, output: journalOutputB),
        ], to: corruptJournalSession.identifier)
        let corruptJournalBaseline = try? Data(contentsOf: corruptJournalStore.fileURL)
        let completeCorruptJournal = try? Data(contentsOf: corruptJournalStore.journalFileURL)
        let corruptJournalOutcome = corruptJournalStore.loadForLaunch(
            quarantineDate: Date(timeIntervalSince1970: 2_345)
        )
        let corruptJournalArchive: URL?
        if case .corruptFilesArchived(let archive) = corruptJournalOutcome {
            corruptJournalArchive = archive
        } else {
            corruptJournalArchive = nil
        }
        check(
            corruptJournalArchive?.lastPathComponent.hasPrefix("corrupt-recovery-2345-") == true
                && corruptJournalBaseline != nil
                && completeCorruptJournal?.range(of: Data("{\"broken\":true}\n".utf8)) != nil
                && corruptJournalArchive.flatMap {
                    try? Data(contentsOf: $0.appendingPathComponent(corruptJournalStore.fileURL.lastPathComponent))
                } == corruptJournalBaseline
                && corruptJournalArchive.flatMap {
                    try? Data(contentsOf: $0.appendingPathComponent(corruptJournalStore.journalFileURL.lastPathComponent))
                } == completeCorruptJournal
                && !FileManager.default.fileExists(atPath: corruptJournalStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: corruptJournalStore.journalFileURL.path),
            "完整损坏日志行不会被后续有效记录掩盖并会原样归档",
            into: &failures
        )

        let scaleInputs = (0..<500).map {
            recoveryFixture.appendingPathComponent(String(format: "scale-input-%04d.png", $0))
        }
        let scaleOutputs = (0..<500).map {
            recoveryOutputDirectory.appendingPathComponent(String(format: "scale-output-%04d.png", $0))
        }
        let scaleSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 789),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: scaleInputs
        )
        var rewriteSimulation = scaleSession
        var fullSnapshotBytes = 0
        for index in scaleInputs.indices {
            rewriteSimulation.markCompleted(input: scaleInputs[index], output: scaleOutputs[index])
            fullSnapshotBytes += (try? JSONEncoder().encode(rewriteSimulation).count) ?? 0
        }
        let scaleStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("scale-session.json")
        )
        try? scaleStore.save(scaleSession)
        try? scaleStore.append(zip(scaleInputs, scaleOutputs).map {
            .completed(input: $0.0, output: $0.1)
        }, to: scaleSession.identifier)
        let journalBytes = ((try? FileManager.default.attributesOfItem(
            atPath: scaleStore.journalFileURL.path
        )[.size]) as? NSNumber)?.intValue ?? Int.max
        check(
            journalBytes < fullSnapshotBytes / 20,
            "500 项恢复写入量 \(fullSnapshotBytes)→\(journalBytes) 字节，降低 95% 以上",
            into: &failures
        )

        let corruptStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("corrupt-session.json")
        )
        let corruptBaseline = Data("{\"identifier\":\"truncated".utf8)
        let corruptJournal = Data("{\"journal\":\"preserved\"}\n".utf8)
        try? corruptBaseline.write(to: corruptStore.fileURL)
        try? corruptJournal.write(to: corruptStore.journalFileURL)
        let corruptOutcome = corruptStore.loadForLaunch(
            quarantineDate: Date(timeIntervalSince1970: 1_234)
        )
        let corruptArchive: URL?
        if case .corruptFilesArchived(let archive) = corruptOutcome {
            corruptArchive = archive
        } else {
            corruptArchive = nil
        }
        let archivedBaseline = corruptArchive.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent(corruptStore.fileURL.lastPathComponent))
        }
        let archivedJournal = corruptArchive.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent(corruptStore.journalFileURL.lastPathComponent))
        }
        check(
            corruptArchive?.lastPathComponent.hasPrefix("corrupt-recovery-1234-") == true
                && archivedBaseline == corruptBaseline
                && archivedJournal == corruptJournal
                && !FileManager.default.fileExists(atPath: corruptStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: corruptStore.journalFileURL.path)
                && corruptStore.loadForLaunch() == .noSession,
            "启动时确认损坏后完整归档恢复基线与增量日志",
            into: &failures
        )

        let readFailureParent = recoveryFixture.appendingPathComponent("read-failure", isDirectory: true)
        let readFailureStore = ProcessingSessionStore(
            fileURL: readFailureParent.appendingPathComponent("pending-session.json")
        )
        try? FileManager.default.createDirectory(
            at: readFailureStore.fileURL,
            withIntermediateDirectories: true
        )
        let readFailureOutcome = readFailureStore.loadForLaunch()
        var readFailureIsReported = false
        if case .readFailed = readFailureOutcome { readFailureIsReported = true }
        var isStillDirectory: ObjCBool = false
        let readFailureRecordStillExists = FileManager.default.fileExists(
            atPath: readFailureStore.fileURL.path,
            isDirectory: &isStillDirectory
        )
        let createdUnexpectedArchive = ((try? FileManager.default.contentsOfDirectory(
            atPath: readFailureParent.path
        )) ?? []).contains { $0.hasPrefix("corrupt-recovery-") }
        check(
            readFailureIsReported
                && readFailureRecordStillExists
                && isStillDirectory.boolValue
                && !createdUnexpectedArchive,
            "暂时读取失败保持原恢复记录不变且允许下次重试",
            into: &failures
        )
        let cleanupFailures = recoveryStore.cleanupWorkDirectories(for: pendingSession)
        check(
            cleanupFailures.isEmpty && !FileManager.default.fileExists(atPath: recoveryWorkDirectory.path),
            "恢复时只清理记录内的隐藏暂存目录",
            into: &failures
        )

        let blockedClearParent = recoveryFixture.appendingPathComponent("blocked-clear", isDirectory: true)
        let blockedClearStore = ProcessingSessionStore(
            fileURL: blockedClearParent.appendingPathComponent("pending-session.json")
        )
        try? blockedClearStore.save(pendingSession)
        try? blockedClearStore.append([
            .completed(input: pendingInputB, output: preferredOutput),
        ], to: pendingSession.identifier)
        let blockedClearBaseline = try? Data(contentsOf: blockedClearStore.fileURL)
        let blockedClearJournal = try? Data(contentsOf: blockedClearStore.journalFileURL)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: blockedClearParent.path
        )
        let blockedClearWasRejected: Bool
        do {
            try blockedClearStore.clear()
            blockedClearWasRejected = false
        } catch {
            blockedClearWasRejected = true
        }
        let blockedClearPreservedBoth = blockedClearBaseline != nil
            && blockedClearJournal != nil
            && (try? Data(contentsOf: blockedClearStore.fileURL)) == blockedClearBaseline
            && (try? Data(contentsOf: blockedClearStore.journalFileURL)) == blockedClearJournal
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: blockedClearParent.path
        )
        try? blockedClearStore.clear()
        check(
            blockedClearWasRejected
                && blockedClearPreservedBoth
                && !FileManager.default.fileExists(atPath: blockedClearStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: blockedClearStore.journalFileURL.path),
            "基线无法清除时逐字节保留恢复证据且权限恢复后可重试",
            into: &failures
        )

        let blockedCleanupParent = recoveryFixture.appendingPathComponent("blocked-cleanup", isDirectory: true)
        let blockedWorkDirectory = blockedCleanupParent.appendingPathComponent(".jgv-image-blocked", isDirectory: true)
        try? FileManager.default.createDirectory(at: blockedWorkDirectory, withIntermediateDirectories: true)
        let blockedCleanupSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 4_567),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: blockedCleanupParent),
            remainingInputs: [pendingInputB],
            workDirectories: [blockedWorkDirectory]
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: blockedCleanupParent.path
        )
        let blockedCleanupFailures = recoveryStore.cleanupWorkDirectories(for: blockedCleanupSession)
        let blockedWorkDirectoryRemains = FileManager.default.fileExists(atPath: blockedWorkDirectory.path)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: blockedCleanupParent.path
        )
        let cleanupAfterPermissionRestore = recoveryStore.cleanupWorkDirectories(for: blockedCleanupSession)
        check(
            blockedCleanupFailures == [blockedWorkDirectory.standardizedFileURL]
                && blockedWorkDirectoryRemains
                && cleanupAfterPermissionRestore.isEmpty
                && !FileManager.default.fileExists(atPath: blockedWorkDirectory.path),
            "暂存目录清理失败返回精确路径且权限恢复后可重试",
            into: &failures
        )
        try? FileManager.default.removeItem(at: blockedCleanupParent)
        try? recoveryStore.clear()
        try? journalStore.clear()
        try? validTailStore.clear()
        try? scaleStore.clear()
        check(
            (try? recoveryStore.load()) == nil
                && !FileManager.default.fileExists(atPath: journalStore.journalFileURL.path)
                && !FileManager.default.fileExists(atPath: scaleStore.journalFileURL.path),
            "恢复记录正常结束后清除基线与增量日志",
            into: &failures
        )
        try? FileManager.default.removeItem(at: recoveryFixture)

        let batchReport = BatchProcessingReport(
            outputs: [URL(fileURLWithPath: "/tmp/a-output.png"), URL(fileURLWithPath: "/tmp/c-output.png")],
            failures: [BatchProcessingFailure(input: URL(fileURLWithPath: "/tmp/b.png"), message: "测试失败")]
        )
        check(batchReport.attemptedCount == 3, "批量报告统计全部尝试项", into: &failures)
        check(batchReport.succeededCount == 2 && batchReport.failedCount == 1, "批量报告区分成功与失败", into: &failures)
        check(!batchReport.isCompleteSuccess, "批量报告标记部分失败", into: &failures)

        if failures.isEmpty {
            print("自检通过：\(checkCount)/\(checkCount)")
        } else {
            failures.forEach { FileHandle.standardError.write(Data(("失败：\($0)\n").utf8)) }
            exit(1)
        }
    }

    private static func check(_ condition: Bool, _ name: String, into failures: inout [String]) {
        checkCount += 1
        if condition { print("通过：\(name)") } else { failures.append(name) }
    }

    private static func waitForFile(at url: URL, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return FileManager.default.fileExists(atPath: url.path)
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
}

private extension ProgressUpdate.Kind {
    var isLogForSelfTest: Bool {
        if case .log = self { return true }
        return false
    }
}
