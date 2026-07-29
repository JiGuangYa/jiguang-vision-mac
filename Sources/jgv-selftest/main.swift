import CoreGraphics
import Darwin
import Foundation
import ImageIO
import JiGuangVisionCore

private final class ConcurrentCommitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [URL] = []
    private var errorCount = 0

    func record(_ result: Result<URL, Error>) {
        lock.lock()
        defer { lock.unlock() }
        switch result {
        case let .success(output): outputs.append(output)
        case .failure: errorCount += 1
        }
    }

    func snapshot() -> (outputs: [URL], errorCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (outputs, errorCount)
    }
}

private final class InstallerTestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var storage = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func signal() {
        lock.lock()
        storage = true
        lock.unlock()
    }

    func signalAndWaitForRelease() {
        signal()
        releaseSemaphore.wait()
    }

    func release() {
        releaseSemaphore.signal()
    }
}

@main
@MainActor
struct SelfTest {
    private static var checkCount = 0

    static func main() async {
        if CommandLine.arguments.count == 5,
           CommandLine.arguments[1] == "--guarded-recovery-child" {
            let lease = ProcessLifetimeLease(
                fileURL: URL(fileURLWithPath: CommandLine.arguments[2])
            )
            let store = ProcessingSessionStore(
                fileURL: URL(fileURLWithPath: CommandLine.arguments[3])
            )
            if lease.isHeld {
                _ = store.loadForLaunch()
            }
            try? Data(lease.isHeld ? "held".utf8 : "blocked".utf8).write(
                to: URL(fileURLWithPath: CommandLine.arguments[4])
            )
            return
        }
        if CommandLine.arguments.count == 3,
           CommandLine.arguments[1] == "--clear-recovery-child" {
            let store = ProcessingSessionStore(
                fileURL: URL(fileURLWithPath: CommandLine.arguments[2])
            )
            try? store.clear()
            return
        }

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
        let detachedStandardInput = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "if IFS= read -r _; then exit 9; else printf closed; fi"]
        )
        check(
            detachedStandardInput == "closed",
            "外部媒体工具使用关闭的标准输入且不会被控制终端挂起",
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

        let shutdownRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let shutdownPIDFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-shutdown-pid-\(UUID().uuidString)")
        let shutdownTask = Task {
            try await shutdownRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "trap '' TERM; printf '%d' \"$$\" > \"$1\"; exec /bin/sleep 30",
                    "jgv-selftest",
                    shutdownPIDFile.path,
                ]
            )
        }
        let shutdownProcessStarted = await waitForFile(at: shutdownPIDFile, timeout: 2)
        let shutdownPID = (try? String(contentsOf: shutdownPIDFile, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let shutdownStarted = Date()
        await shutdownRunner.cancelAndWait()
        let shutdownProcessIsGone: Bool
        if let shutdownPID, shutdownPID > 1 {
            errno = 0
            shutdownProcessIsGone = Darwin.kill(shutdownPID, 0) == -1 && errno == ESRCH
        } else {
            shutdownProcessIsGone = false
        }
        let shutdownTaskWasCancelled: Bool
        do {
            _ = try await shutdownTask.value
            shutdownTaskWasCancelled = false
        } catch ProcessorError.cancelled {
            shutdownTaskWasCancelled = true
        } catch {
            shutdownTaskWasCancelled = false
        }
        check(
            shutdownProcessStarted
                && shutdownProcessIsGone
                && shutdownTaskWasCancelled
                && Date().timeIntervalSince(shutdownStarted) < 1.5,
            "可等待取消在返回前确认忽略 SIGTERM 的子进程已经退出",
            into: &failures
        )
        try? FileManager.default.removeItem(at: shutdownPIDFile)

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
            realESRGAN: URL(fileURLWithPath: "/Applications/JiGuang Vision Mac.app/Contents/Resources/tools/realesrgan-ncnn-vulkan"),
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
                fileURLWithPath: "/Applications/JiGuang Vision Mac.app/Contents/Resources",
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
        let installerCancellationBoundary = generativeInstallerCancellationBoundaryIsAtomic()
        check(
            installerCancellationBoundary.beforeCommitPreservedDestination,
            "模型安装交换前取消保留原目的目录并清理暂存",
            into: &failures
        )
        check(
            installerCancellationBoundary.afterCommitReturnedSuccess,
            "模型安装进入不可中断交换后完整提交并返回成功",
            into: &failures
        )
        let installerActiveGate = await generativeInstallerActiveGateAndTaskCancellationWork()
        check(
            installerActiveGate.concurrentInstallWasRejected,
            "模型安装器确定性拒绝同实例并发安装",
            into: &failures
        )
        check(
            installerActiveGate.taskCancellationPropagated,
            "Task.cancel 通过安装器取消处理传播到准备阶段",
            into: &failures
        )
        let installerTaskCancellationBoundary = await generativeInstallerTaskCancellationBoundaryIsAtomic()
        check(
            installerTaskCancellationBoundary.beforeCommitWasCancelled,
            "Task.cancel 在交换前取消并保留旧模型",
            into: &failures
        )
        check(
            installerTaskCancellationBoundary.afterCommitReturnedSuccess,
            "Task.cancel 在交换开始后不改写成功终态",
            into: &failures
        )
        let alreadyInstalledBoundary = generativeInstallerAlreadyInstalledBoundaryIsLinearized()
        check(
            alreadyInstalledBoundary.beforeCompletionWasCancelled,
            "已安装快速返回在成功边界前响应取消",
            into: &failures
        )
        check(
            alreadyInstalledBoundary.afterCompletionReturnedSuccess,
            "已安装快速返回在成功边界后拒绝假取消",
            into: &failures
        )
        let postValidationRecovery = generativeInstallerPostValidationFailureRecoversSafely()
        check(
            postValidationRecovery.backupWasRestored,
            "模型安装后复核失败时恢复旧模型备份",
            into: &failures
        )
        check(
            postValidationRecovery.badDestinationWasQuarantined,
            "无旧备份且安装后复核失败时隔离坏模型",
            into: &failures
        )
        let destinationLock = await generativeInstallerDestinationLockExcludesOtherInstances()
        check(
            destinationLock.secondInstanceWasRejected,
            "模型安装目标锁跨实例非阻塞拒绝并发安装",
            into: &failures
        )
        check(
            destinationLock.lockWasReleased,
            "模型安装目标锁在任务终止后可重新获取",
            into: &failures
        )
        check(
            GenerativeModelInstaller.interruptedSystemCallAttemptCountForTest(interruptionCount: 3) == 4,
            "模型安装锁、原子改名与目录同步共享 EINTR 重试语义",
            into: &failures
        )
        let atomicExchangeRecovery = generativeInstallerAtomicExchangeResiduesRecover()
        check(
            atomicExchangeRecovery.archiveFailurePreservedSuccess,
            "原子交换后备份归档失败不伪报且保留旧模型",
            into: &failures
        )
        check(
            atomicExchangeRecovery.crashResidueWasRecovered,
            "原子交换后崩溃残留可归档恢复",
            into: &failures
        )
        check(
            atomicExchangeRecovery.firstInstallRaceWasExclusive,
            "首次安装竞态不覆盖并发出现的目标",
            into: &failures
        )
        check(
            generativeInstallerAbandonedStagingRecoveryCleans(),
            "目标锁恢复流程清理无交换标记的废弃暂存目录",
            into: &failures
        )
        let recoverySyncOrdering = await generativeInstallerRecoverySyncOrderingIsDurable()
        check(
            recoverySyncOrdering.markerSurvivedFailedParentSync,
            "恢复父目录持久化失败时保留交换标记供下次重试",
            into: &failures
        )
        check(
            recoverySyncOrdering.retrySyncedBeforeMarkerRemoval,
            "暂存已归档的恢复重试先持久化父目录再删除标记",
            into: &failures
        )
        check(
            recoverySyncOrdering.entrySyncFailureBlockedRecovery,
            "持锁入口父目录持久化失败时不恢复、不清标记且不快速成功",
            into: &failures
        )
        check(
            generativeInstallerBackupDurabilityFailureRestoresOldModel(),
            "备份目录持久化失败时原子恢复旧模型并报告失败",
            into: &failures
        )
        check(
            generativeInstallerDurabilityRollbackFailureWarnsTruthfully(),
            "持久化失败且原子回滚失败时保留新模型并显式警告",
            into: &failures
        )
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

        let leaseFixture = recoveryFixture.appendingPathComponent("lease", isDirectory: true)
        let leaseURL = leaseFixture.appendingPathComponent("instance.lock")
        let primaryLease = ProcessLifetimeLease(fileURL: leaseURL)
        let guardedRecoveryStore = ProcessingSessionStore(
            fileURL: leaseFixture.appendingPathComponent("pending-session.json")
        )
        let guardedCorruptRecord = Data("{\"identifier\":\"must-not-be-touched".utf8)
        try? guardedCorruptRecord.write(to: guardedRecoveryStore.fileURL)
        let losingLease = ProcessLifetimeLease(fileURL: leaseURL)
        let losingProcessWasBlocked = guardedRecoveryChildWasBlocked(
            leaseURL: leaseURL,
            recoveryURL: guardedRecoveryStore.fileURL,
            statusURL: leaseFixture.appendingPathComponent("child-status")
        )
        if losingLease.isHeld {
            _ = guardedRecoveryStore.loadForLaunch()
        }
        let guardedArchives = ((try? FileManager.default.contentsOfDirectory(
            atPath: leaseFixture.path
        )) ?? []).filter { $0.hasPrefix("corrupt-recovery-") }
        check(
            primaryLease.isHeld
                && !losingLease.isHeld
                && losingProcessWasBlocked
                && (try? Data(contentsOf: guardedRecoveryStore.fileURL)) == guardedCorruptRecord
                && guardedArchives.isEmpty,
            "未持有进程生命周期 lease 的真实第二进程完全不访问或改写恢复记录",
            into: &failures
        )
        primaryLease.release()
        let successorLease = ProcessLifetimeLease(fileURL: leaseURL)
        check(successorLease.isHeld, "主实例释放后新进程可接管生命周期 lease", into: &failures)
        successorLease.release()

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

        let cancelledCommitStage = recoveryOutputDirectory.appendingPathComponent(".cancelled-stage.png")
        let cancelledCommitDestination = recoveryOutputDirectory.appendingPathComponent("cancelled.png")
        try? Data("cancel-before-rename".utf8).write(to: cancelledCommitStage)
        var preCommitCheckCount = 0
        let cancellationAfterFileSyncWasHonored: Bool
        do {
            _ = try AtomicOutputCommitter.commit(
                stagedOutput: cancelledCommitStage,
                preferredDestination: cancelledCommitDestination,
                beforeCommit: {
                    preCommitCheckCount += 1
                    throw CancellationError()
                }
            )
            cancellationAfterFileSyncWasHonored = false
        } catch is CancellationError {
            cancellationAfterFileSyncWasHonored = true
        } catch {
            cancellationAfterFileSyncWasHonored = false
        }
        check(
            cancellationAfterFileSyncWasHonored
                && preCommitCheckCount == 1
                && FileManager.default.fileExists(atPath: cancelledCommitStage.path)
                && !FileManager.default.fileExists(atPath: cancelledCommitDestination.path),
            "暂存文件 fsync 后取消会在线性化 rename 前停止提交",
            into: &failures
        )

        let syncFailureStage = recoveryOutputDirectory.appendingPathComponent(".sync-failure-stage")
        let extensionlessPreferred = recoveryOutputDirectory.appendingPathComponent("extensionless")
        try? Data("existing-extensionless".utf8).write(to: extensionlessPreferred)
        try? Data("committed-despite-sync-warning".utf8).write(to: syncFailureStage)
        let syncFailureCommit = try? AtomicOutputCommitter.commit(
            stagedOutput: syncFailureStage,
            preferredDestination: extensionlessPreferred,
            directorySynchronizer: { _ in throw POSIXError(.EIO) }
        )
        check(
            syncFailureCommit?.lastPathComponent == "extensionless-2"
                && syncFailureCommit.flatMap { try? Data(contentsOf: $0) }
                    == Data("committed-despite-sync-warning".utf8),
            "rename 后目录同步失败仍返回已提交结果且无扩展名编号不产生尾点",
            into: &failures
        )
        check(
            concurrentAtomicCommitsPreserveEveryOutput(in: recoveryOutputDirectory, rounds: 256),
            "256 轮并发原子提交均不覆盖同名成品",
            into: &failures
        )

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
        var changedResumeOptions = ProcessingOptions(scale: 2)
        changedResumeOptions.useTTA = true
        check(
            pendingSession.matchesPreparedResume(
                mode: .imageUpscale,
                options: ProcessingOptions(scale: 2),
                remainingInputs: [pendingInputB]
            )
                && !pendingSession.matchesPreparedResume(
                    mode: .videoUpscale,
                    options: ProcessingOptions(scale: 2),
                    remainingInputs: [pendingInputB]
                )
                && !pendingSession.matchesPreparedResume(
                    mode: .imageUpscale,
                    options: changedResumeOptions,
                    remainingInputs: [pendingInputB]
                )
                && !pendingSession.matchesPreparedResume(
                    mode: .imageUpscale,
                    options: ProcessingOptions(scale: 2),
                    remainingInputs: [pendingInputB, pendingInputA]
                ),
            "安全续跑只接受原模式、原参数与精确剩余队列",
            into: &failures
        )
        let recoveryStore = ProcessingSessionStore(fileURL: recoveryFixture.appendingPathComponent("pending-session.json"))
        try? recoveryStore.save(pendingSession)
        check(
            (try? recoveryStore.load()) == pendingSession
                && recoveryStore.loadForLaunch() == .session(pendingSession),
            "恢复记录可原子持久化并由启动路径读取",
            into: &failures
        )

        let readableFixture = recoveryFixture.appendingPathComponent("readable-recovery", isDirectory: true)
        let readableFile = readableFixture.appendingPathComponent("readable.png")
        let missingFile = readableFixture.appendingPathComponent("missing.png")
        let deniedDirectory = readableFixture.appendingPathComponent("denied", isDirectory: true)
        let deniedFile = deniedDirectory.appendingPathComponent("denied.png")
        try? FileManager.default.createDirectory(at: deniedDirectory, withIntermediateDirectories: true)
        try? Data("readable".utf8).write(to: readableFile)
        try? Data("denied".utf8).write(to: deniedFile)
        let readablePathWasAccepted = (try? ProcessingSessionStore.readableRegularFileExists(
            at: readableFile
        )) == true
        let missingPathWasConfirmed = (try? ProcessingSessionStore.readableRegularFileExists(
            at: missingFile
        )) == false
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: deniedDirectory.path
        )
        let deniedPathThrew: Bool
        do {
            _ = try ProcessingSessionStore.readableRegularFileExists(at: deniedFile)
            deniedPathThrew = false
        } catch {
            deniedPathThrew = true
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: deniedDirectory.path
        )
        check(
            readablePathWasAccepted && missingPathWasConfirmed && deniedPathThrew,
            "恢复素材校验只把 ENOENT 当缺失并将 EACCES 保留为可重试错误",
            into: &failures
        )

        let resumeOutputDirectory = recoveryFixture.appendingPathComponent("resume-output", isDirectory: true)
        let resumeWorkDirectory = resumeOutputDirectory.appendingPathComponent(".jgv-image-resume", isDirectory: true)
        let resumeWorkSentinel = resumeWorkDirectory.appendingPathComponent("frame.png")
        let resumeInput = readableFixture.appendingPathComponent("resume-input.png")
        let resumeOutput = resumeOutputDirectory.appendingPathComponent("resume-output.png")
        try? FileManager.default.createDirectory(at: resumeWorkDirectory, withIntermediateDirectories: true)
        try? Data("input".utf8).write(to: resumeInput)
        try? Data("output".utf8).write(to: resumeOutput)
        try? Data("temporary".utf8).write(to: resumeWorkSentinel)
        let resumeSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 234),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: resumeOutputDirectory),
            remainingInputs: [resumeInput],
            completedOutputs: [resumeOutput],
            workDirectories: [resumeWorkDirectory]
        )
        let resumeStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("resume-session.json")
        )
        try? resumeStore.save(resumeSession)
        let validationSucceeded = (try? ProcessingSessionStore.readableRegularFileExists(at: resumeInput)) == true
            && (try? ProcessingSessionStore.readableRegularFileExists(at: resumeOutput)) == true
        let freshStoreAfterRestoreClick = ProcessingSessionStore(fileURL: resumeStore.fileURL)
        check(
            validationSucceeded && (try? freshStoreAfterRestoreClick.load()) == resumeSession,
            "点击恢复仅验证并载入内存，崩溃重启仍可读取原恢复点",
            into: &failures
        )
        let resumeSentinelWasLocked = setUserImmutable(true, at: resumeWorkSentinel)
        let blockedResumeCleanup = try? resumeStore.prepareSessionForResume(resumeSession)
        check(
            resumeSentinelWasLocked
                && blockedResumeCleanup == [resumeWorkDirectory.standardizedFileURL]
                && (try? resumeStore.load()) == resumeSession,
            "恢复接管前旧暂存清理失败时不启动且保留原恢复点",
            into: &failures
        )
        let resumeSentinelWasUnlocked = !resumeSentinelWasLocked
            || setUserImmutable(false, at: resumeWorkSentinel)
        let preparedForResume = try? resumeStore.prepareSessionForResume(resumeSession)
        let takeoverSession = PendingProcessingSession(
            identifier: resumeSession.identifier,
            startedAt: resumeSession.startedAt,
            mode: resumeSession.mode,
            options: resumeSession.options,
            remainingInputs: [resumeInput],
            completedOutputs: [resumeOutput]
        )
        try? resumeStore.save(takeoverSession)
        check(
            resumeSentinelWasUnlocked
                && preparedForResume?.isEmpty == true
                && !FileManager.default.fileExists(atPath: resumeWorkDirectory.path)
                && (try? ProcessingSessionStore(fileURL: resumeStore.fileURL).load()) == takeoverSession,
            "旧暂存清理后以同 identifier 持久接管，任意后续崩溃均恢复新队列",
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
        let wrongOwnerIdentifier = UUID()
        let journalBeforeWrongOwnerAppend = try? Data(contentsOf: journalStore.journalFileURL)
        let wrongOwnerAppendWasRejected: Bool
        do {
            try journalStore.append([
                .completed(input: journalInputB, output: journalOutputB),
            ], to: wrongOwnerIdentifier)
            wrongOwnerAppendWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            wrongOwnerAppendWasRejected = error == .ownershipConflict(
                expected: wrongOwnerIdentifier,
                actual: expectedJournalSession.identifier
            )
        } catch {
            wrongOwnerAppendWasRejected = false
        }
        check(
            wrongOwnerAppendWasRejected
                && (try? Data(contentsOf: journalStore.journalFileURL)) == journalBeforeWrongOwnerAppend
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复日志拒绝其他任务写入且逐字节保持原记录",
            into: &failures
        )
        let wrongOwnerSession = PendingProcessingSession(
            identifier: wrongOwnerIdentifier,
            startedAt: Date(timeIntervalSince1970: 457),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: recoveryOutputDirectory),
            remainingInputs: [journalInputB],
            workDirectories: [recoveryWorkDirectory]
        )
        let baselineBeforeWrongOwnerSave = try? Data(contentsOf: journalStore.fileURL)
        let journalBeforeWrongOwnerSave = try? Data(contentsOf: journalStore.journalFileURL)
        let wrongOwnerSaveWasRejected: Bool
        do {
            try journalStore.save(wrongOwnerSession)
            wrongOwnerSaveWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            wrongOwnerSaveWasRejected = error == .ownershipConflict(
                expected: wrongOwnerIdentifier,
                actual: expectedJournalSession.identifier
            )
        } catch {
            wrongOwnerSaveWasRejected = false
        }
        check(
            wrongOwnerSaveWasRejected
                && (try? Data(contentsOf: journalStore.fileURL)) == baselineBeforeWrongOwnerSave
                && (try? Data(contentsOf: journalStore.journalFileURL)) == journalBeforeWrongOwnerSave
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复快照拒绝其他任务替换且逐字节保持原记录",
            into: &failures
        )
        let wrongOwnerCleanupWasRejected: Bool
        do {
            _ = try journalStore.clearSessionArtifacts(
                for: wrongOwnerSession,
                mountedVolumeURLs: []
            )
            wrongOwnerCleanupWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            wrongOwnerCleanupWasRejected = error == .ownershipConflict(
                expected: wrongOwnerIdentifier,
                actual: expectedJournalSession.identifier
            )
        } catch {
            wrongOwnerCleanupWasRejected = false
        }
        check(
            wrongOwnerCleanupWasRejected
                && FileManager.default.fileExists(atPath: recoveryWorkDirectory.path)
                && (try? Data(contentsOf: journalStore.fileURL)) == baselineBeforeWrongOwnerSave
                && (try? Data(contentsOf: journalStore.journalFileURL)) == journalBeforeWrongOwnerSave
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复清理拒绝其他任务且不删除其恢复证据或暂存目录",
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

        let alreadyRemovedParent = recoveryFixture.appendingPathComponent(
            "already-removed-work",
            isDirectory: true
        )
        let alreadyRemovedOutput = alreadyRemovedParent.appendingPathComponent(
            "JiGuang Vision Output",
            isDirectory: true
        )
        let alreadyRemovedWork = alreadyRemovedOutput.appendingPathComponent(
            ".jgv-image-already-removed",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: alreadyRemovedWork, withIntermediateDirectories: true)
        let alreadyRemovedSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 1_500),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: alreadyRemovedOutput),
            remainingInputs: [alreadyRemovedParent.appendingPathComponent("input.png")],
            workDirectories: [alreadyRemovedWork]
        )
        let alreadyRemovedStore = ProcessingSessionStore(
            fileURL: alreadyRemovedParent.appendingPathComponent("recovery/pending-session.json")
        )
        try? alreadyRemovedStore.save(alreadyRemovedSession)
        try? FileManager.default.removeItem(at: alreadyRemovedWork)
        let alreadyRemovedCleanup = try? alreadyRemovedStore.clearSessionArtifacts(
            for: alreadyRemovedSession
        )
        check(
            alreadyRemovedCleanup?.isEmpty == true
                && alreadyRemovedStore.loadForLaunch() == .noSession,
            "处理器已删除暂存目录时正常结束仍清除恢复基线与 journal",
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

        let secondStepClearParent = recoveryFixture.appendingPathComponent(
            "blocked-journal-clear",
            isDirectory: true
        )
        let secondStepClearStore = ProcessingSessionStore(
            fileURL: secondStepClearParent.appendingPathComponent("pending-session.json")
        )
        var secondStepClearSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 5_678),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA, journalInputB]
        )
        try? secondStepClearStore.save(secondStepClearSession)
        try? secondStepClearStore.append([
            .completed(input: journalInputA, output: journalOutputA),
        ], to: secondStepClearSession.identifier)
        secondStepClearSession.markCompleted(input: journalInputA, output: journalOutputA)
        let secondStepBaseline = try? Data(contentsOf: secondStepClearStore.fileURL)
        let secondStepJournal = try? Data(contentsOf: secondStepClearStore.journalFileURL)
        let journalWasMadeImmutable = setUserImmutable(true, at: secondStepClearStore.journalFileURL)
        check(journalWasMadeImmutable, "建立 journal 第二步清理失败条件", into: &failures)

        let secondStepClearWasRejected: Bool
        if journalWasMadeImmutable {
            do {
                try secondStepClearStore.clear()
                secondStepClearWasRejected = false
            } catch {
                secondStepClearWasRejected = true
            }
        } else {
            secondStepClearWasRejected = false
        }
        let clearTransactionResidue = ((try? FileManager.default.contentsOfDirectory(
            atPath: secondStepClearParent.path
        )) ?? []).filter { $0.hasPrefix(".jgv-recovery-clear-") }
        check(
            secondStepClearWasRejected
                && secondStepBaseline != nil
                && secondStepJournal != nil
                && (try? Data(contentsOf: secondStepClearStore.fileURL)) == secondStepBaseline
                && (try? Data(contentsOf: secondStepClearStore.journalFileURL)) == secondStepJournal
                && (try? secondStepClearStore.load()) == secondStepClearSession
                && clearTransactionResidue.isEmpty,
            "journal 第二步失败时事务回滚并保留可加载的完整证据",
            into: &failures
        )

        let journalWasUnlocked = !journalWasMadeImmutable
            || setUserImmutable(false, at: secondStepClearStore.journalFileURL)
        let secondStepClearSucceededAfterUnlock: Bool
        do {
            try secondStepClearStore.clear()
            secondStepClearSucceededAfterUnlock = true
        } catch {
            secondStepClearSucceededAfterUnlock = false
        }
        check(
            journalWasUnlocked
                && secondStepClearSucceededAfterUnlock
                && !FileManager.default.fileExists(atPath: secondStepClearStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: secondStepClearStore.journalFileURL.path)
                && secondStepClearStore.loadForLaunch() == .noSession,
            "journal 解锁后可重试并完整清除恢复记录",
            into: &failures
        )

        let clearCrashRecovery = clearTransactionCrashRecoveryWorks(
            in: recoveryFixture.appendingPathComponent("clear-crash-recovery", isDirectory: true)
        )
        check(
            clearCrashRecovery.baselineOnlyMoveRecovered,
            "清理事务仅移动基线后崩溃可自动回滚并完整回放 journal",
            into: &failures
        )
        check(
            clearCrashRecovery.bothMovedWhilePreparingRecovered,
            "清理事务移动两份记录但未提交时崩溃可自动回滚",
            into: &failures
        )
        check(
            clearCrashRecovery.committedDirectoryFinishedClear,
            "清理事务目录提交后崩溃可自动完成清理且不复活旧任务",
            into: &failures
        )
        check(
            clearCrashRecovery.partialCommittedDeletionNeverResurrected,
            "committed 目录递归删除失败后始终保持提交身份且二次访问不复活任务",
            into: &failures
        )
        check(
            clearCrashRecovery.legacyPreparingRecovered,
            "旧候选版本无 marker 清理目录按未提交事务安全回滚",
            into: &failures
        )
        check(
            clearCrashRecovery.legacyCommittedFinishedClear,
            "旧候选版本内部 marker 先迁移稳定 committed 身份再完成清理",
            into: &failures
        )
        check(
            clearTransactionSurvivesActualProcessKill(
                in: recoveryFixture.appendingPathComponent("clear-real-kill", isDirectory: true)
            ),
            "真实子进程在 committed 递归删除中被 SIGKILL 后旧任务不会复活",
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

        let retainedCleanupParent = recoveryFixture.appendingPathComponent("retained-cleanup", isDirectory: true)
        let retainedOutputDirectory = retainedCleanupParent.appendingPathComponent(
            "JiGuang Vision Output",
            isDirectory: true
        )
        let retainedWorkDirectory = retainedOutputDirectory.appendingPathComponent(
            ".jgv-video-retained",
            isDirectory: true
        )
        let retainedSentinel = retainedWorkDirectory.appendingPathComponent("locked-frame.png")
        try? FileManager.default.createDirectory(at: retainedWorkDirectory, withIntermediateDirectories: true)
        try? Data("temporary".utf8).write(to: retainedSentinel)
        let retainedCleanupSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 6_789),
            mode: .videoUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: retainedOutputDirectory),
            remainingInputs: [retainedCleanupParent.appendingPathComponent("input.mov")],
            workDirectories: [retainedWorkDirectory]
        )
        let retainedCleanupStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("retained-cleanup-session.json")
        )
        try? retainedCleanupStore.save(retainedCleanupSession)
        let retainedSentinelWasLocked = setUserImmutable(true, at: retainedSentinel)
        let retainedCleanupFailures = try? retainedCleanupStore.clearSessionArtifacts(
            for: retainedCleanupSession
        )
        check(
            retainedSentinelWasLocked
                && retainedCleanupFailures == [retainedWorkDirectory.standardizedFileURL]
                && (try? retainedCleanupStore.load()) == retainedCleanupSession
                && FileManager.default.fileExists(atPath: retainedWorkDirectory.path),
            "暂存目录残留时保留可重试的完整恢复记录",
            into: &failures
        )
        let retainedSentinelWasUnlocked = !retainedSentinelWasLocked
            || setUserImmutable(false, at: retainedSentinel)
        let retainedCleanupRetry = try? retainedCleanupStore.clearSessionArtifacts(
            for: retainedCleanupSession
        )
        check(
            retainedSentinelWasUnlocked
                && retainedCleanupRetry?.isEmpty == true
                && !FileManager.default.fileExists(atPath: retainedWorkDirectory.path)
                && retainedCleanupStore.loadForLaunch() == .noSession,
            "暂存目录限制解除后同时清理目录与恢复记录",
            into: &failures
        )

        let unavailableVolumeRoot = URL(
            fileURLWithPath: "/Volumes/JGV-SelfTest-Unmounted-\(UUID().uuidString)",
            isDirectory: true
        )
        let mountedVolumeRoot = URL(
            fileURLWithPath: "/Volumes/JGV-SelfTest-Mounted-\(UUID().uuidString)",
            isDirectory: true
        )
        let volumeGuardParent = recoveryFixture.appendingPathComponent("volume-guard", isDirectory: true)
        let volumeGuardOutput = volumeGuardParent.appendingPathComponent("output", isDirectory: true)
        let volumeGuardWork = volumeGuardOutput.appendingPathComponent(".jgv-image-volume", isDirectory: true)
        try? FileManager.default.createDirectory(at: volumeGuardWork, withIntermediateDirectories: true)
        var volumeGuardSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 7_890),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: volumeGuardOutput),
            remainingInputs: [unavailableVolumeRoot.appendingPathComponent("input.png")],
            completedOutputs: [mountedVolumeRoot.appendingPathComponent("finished.png")],
            workDirectories: [volumeGuardWork]
        )
        let volumeGuardStore = ProcessingSessionStore(
            fileURL: volumeGuardParent.appendingPathComponent("pending-session.json")
        )
        try? volumeGuardStore.save(volumeGuardSession)
        let volumeGuardRecord = try? Data(contentsOf: volumeGuardStore.fileURL)
        let unavailableVolumeWasRejected: Bool
        do {
            _ = try volumeGuardStore.clearSessionArtifacts(
                for: volumeGuardSession,
                mountedVolumeURLs: [mountedVolumeRoot]
            )
            unavailableVolumeWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            unavailableVolumeWasRejected = error == .unmountedVolumes([
                unavailableVolumeRoot.standardizedFileURL.path,
            ])
        } catch {
            unavailableVolumeWasRejected = false
        }
        check(
            unavailableVolumeWasRejected
                && FileManager.default.fileExists(atPath: volumeGuardWork.path)
                && (try? Data(contentsOf: volumeGuardStore.fileURL)) == volumeGuardRecord
                && (try? volumeGuardStore.load()) == volumeGuardSession,
            "外置卷离线时所有清理入口保留恢复记录和本地暂存目录",
            into: &failures
        )
        volumeGuardSession.markCompleted(
            input: unavailableVolumeRoot.appendingPathComponent("input.png"),
            output: mountedVolumeRoot.appendingPathComponent("finished.png")
        )
        let outputOnlyMissingRoots = ProcessingSessionStore.unmountedVolumeRoots(
            for: volumeGuardSession,
            mountedVolumeURLs: [unavailableVolumeRoot]
        )
        check(
            outputOnlyMissingRoots == [mountedVolumeRoot.standardizedFileURL],
            "外置卷预检覆盖已完成输出而非只检查待处理源文件",
            into: &failures
        )
        let volumeGuardCleanupRetry = try? volumeGuardStore.clearSessionArtifacts(
            for: volumeGuardSession,
            mountedVolumeURLs: [unavailableVolumeRoot, mountedVolumeRoot]
        )
        check(
            volumeGuardCleanupRetry?.isEmpty == true
                && !FileManager.default.fileExists(atPath: volumeGuardWork.path)
                && volumeGuardStore.loadForLaunch() == .noSession,
            "外置卷重新挂载后可安全重试清理",
            into: &failures
        )
        try? FileManager.default.removeItem(at: blockedCleanupParent)
        try? FileManager.default.removeItem(at: retainedCleanupParent)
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

    private static func setUserImmutable(_ immutable: Bool, at url: URL) -> Bool {
        url.path.withCString { path in
            chflags(path, immutable ? UInt32(UF_IMMUTABLE) : 0) == 0
        }
    }

    private static func guardedRecoveryChildWasBlocked(
        leaseURL: URL,
        recoveryURL: URL,
        statusURL: URL
    ) -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        let child = Process()
        child.executableURL = executable
        child.arguments = [
            "--guarded-recovery-child",
            leaseURL.path,
            recoveryURL.path,
            statusURL.path,
        ]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            child.waitUntilExit()
            return child.terminationReason == .exit
                && child.terminationStatus == 0
                && (try? String(contentsOf: statusURL, encoding: .utf8)) == "blocked"
        } catch {
            return false
        }
    }

    private static func clearTransactionCrashRecoveryWorks(
        in root: URL
    ) -> (
        baselineOnlyMoveRecovered: Bool,
        bothMovedWhilePreparingRecovered: Bool,
        committedDirectoryFinishedClear: Bool,
        partialCommittedDeletionNeverResurrected: Bool,
        legacyPreparingRecovered: Bool,
        legacyCommittedFinishedClear: Bool
    ) {
        let manager = FileManager.default
        try? manager.removeItem(at: root)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)

        func preparedStore(named name: String) throws -> (
            store: ProcessingSessionStore,
            expected: PendingProcessingSession
        ) {
            let parent = root.appendingPathComponent(name, isDirectory: true)
            let store = ProcessingSessionStore(
                fileURL: parent.appendingPathComponent("pending-session.json")
            )
            let input = parent.appendingPathComponent("input.png")
            let output = parent.appendingPathComponent("output.png")
            var expected = PendingProcessingSession(
                startedAt: Date(timeIntervalSince1970: 8_901),
                mode: .imageUpscale,
                options: ProcessingOptions(scale: 2),
                remainingInputs: [input]
            )
            try store.save(expected)
            try store.append([.completed(input: input, output: output)], to: expected.identifier)
            expected.markCompleted(input: input, output: output)
            return (store, expected)
        }

        func transactionDirectory(
            for store: ProcessingSessionStore,
            state: String
        ) throws -> URL {
            let directory = store.fileURL.deletingLastPathComponent().appendingPathComponent(
                ".jgv-recovery-clear-\(state)\(UUID().uuidString)",
                isDirectory: true
            )
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            return directory
        }

        var baselineOnlyMoveRecovered = false
        do {
            let fixture = try preparedStore(named: "baseline-only")
            let transaction = try transactionDirectory(for: fixture.store, state: "preparing-")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            baselineOnlyMoveRecovered = try fixture.store.load() == fixture.expected
                && manager.fileExists(atPath: fixture.store.fileURL.path)
                && manager.fileExists(atPath: fixture.store.journalFileURL.path)
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            baselineOnlyMoveRecovered = false
        }

        var bothMovedWhilePreparingRecovered = false
        do {
            let fixture = try preparedStore(named: "both-uncommitted")
            let transaction = try transactionDirectory(for: fixture.store, state: "preparing-")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            bothMovedWhilePreparingRecovered = try fixture.store.load() == fixture.expected
                && manager.fileExists(atPath: fixture.store.fileURL.path)
                && manager.fileExists(atPath: fixture.store.journalFileURL.path)
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            bothMovedWhilePreparingRecovered = false
        }

        var committedDirectoryFinishedClear = false
        do {
            let fixture = try preparedStore(named: "committed")
            let transaction = try transactionDirectory(for: fixture.store, state: "committed-")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            committedDirectoryFinishedClear = fixture.store.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            committedDirectoryFinishedClear = false
        }

        var partialCommittedDeletionNeverResurrected = false
        do {
            let fixture = try preparedStore(named: "committed-partial-delete")
            let transaction = try transactionDirectory(for: fixture.store, state: "committed-")
            let archivedBaseline = transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            let archivedJournal = transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            try manager.moveItem(at: fixture.store.fileURL, to: archivedBaseline)
            try manager.moveItem(at: fixture.store.journalFileURL, to: archivedJournal)
            let immutableWasSet = setUserImmutable(true, at: archivedJournal)
            let firstOutcome = fixture.store.loadForLaunch()
            var firstAccessReportedFailure = false
            if case .readFailed = firstOutcome { firstAccessReportedFailure = true }
            let stayedCommitted = immutableWasSet
                && firstAccessReportedFailure
                && manager.fileExists(atPath: transaction.path)
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
            let immutableWasCleared = !immutableWasSet || setUserImmutable(false, at: archivedJournal)
            partialCommittedDeletionNeverResurrected = stayedCommitted
                && immutableWasCleared
                && fixture.store.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: transaction.path)
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
        } catch {
            partialCommittedDeletionNeverResurrected = false
        }

        var legacyPreparingRecovered = false
        do {
            let fixture = try preparedStore(named: "legacy-preparing")
            let transaction = try transactionDirectory(for: fixture.store, state: "")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            legacyPreparingRecovered = try fixture.store.load() == fixture.expected
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            legacyPreparingRecovered = false
        }

        var legacyCommittedFinishedClear = false
        do {
            let fixture = try preparedStore(named: "legacy-committed")
            let transaction = try transactionDirectory(for: fixture.store, state: "")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            try Data("committed\n".utf8).write(
                to: transaction.appendingPathComponent(".committed")
            )
            legacyCommittedFinishedClear = fixture.store.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: transaction.path)
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
        } catch {
            legacyCommittedFinishedClear = false
        }

        return (
            baselineOnlyMoveRecovered,
            bothMovedWhilePreparingRecovered,
            committedDirectoryFinishedClear,
            partialCommittedDeletionNeverResurrected,
            legacyPreparingRecovered,
            legacyCommittedFinishedClear
        )
    }

    private static func clearTransactionSurvivesActualProcessKill(in root: URL) -> Bool {
        let manager = FileManager.default
        try? manager.removeItem(at: root)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let store = ProcessingSessionStore(
                fileURL: root.appendingPathComponent("pending-session.json")
            )
            let session = PendingProcessingSession(
                startedAt: Date(timeIntervalSince1970: 9_012),
                mode: .imageUpscale,
                options: ProcessingOptions(scale: 2),
                remainingInputs: [root.appendingPathComponent("input.png")]
            )
            try store.save(session)

            // A directory is accepted as a clear source but takes long enough
            // to remove recursively for the parent to kill the child after the
            // committed rename has become observable.
            try manager.createDirectory(at: store.journalFileURL, withIntermediateDirectories: false)
            for index in 0..<25_000 {
                _ = manager.createFile(
                    atPath: store.journalFileURL.appendingPathComponent("entry-\(index)").path,
                    contents: nil
                )
            }

            guard let executable = Bundle.main.executableURL else { return false }
            let child = Process()
            child.executableURL = executable
            child.arguments = ["--clear-recovery-child", store.fileURL.path]
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()

            var observedCommittedDirectory = false
            let deadline = Date().addingTimeInterval(8)
            while child.isRunning, Date() < deadline {
                let entries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
                if entries.contains(where: { $0.hasPrefix(".jgv-recovery-clear-committed-") }) {
                    observedCommittedDirectory = true
                    _ = Darwin.kill(child.processIdentifier, SIGKILL)
                    break
                }
                usleep(200)
            }
            child.waitUntilExit()
            guard observedCommittedDirectory,
                  child.terminationReason == .uncaughtSignal,
                  child.terminationStatus == SIGKILL else { return false }

            let outcome = store.loadForLaunch()
            let residue = ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).filter {
                $0.hasPrefix(".jgv-recovery-clear-")
            }
            return outcome == .noSession
                && residue.isEmpty
                && !manager.fileExists(atPath: store.fileURL.path)
                && !manager.fileExists(atPath: store.journalFileURL.path)
        } catch {
            return false
        }
    }

    private static func concurrentAtomicCommitsPreserveEveryOutput(
        in parentDirectory: URL,
        rounds: Int
    ) -> Bool {
        let manager = FileManager.default
        let firstPayload = Data("first-payload".utf8)
        let secondPayload = Data("second-payload".utf8)

        for round in 0..<rounds {
            let roundDirectory = parentDirectory.appendingPathComponent(
                ".atomic-race-\(round)",
                isDirectory: true
            )
            do {
                try manager.createDirectory(at: roundDirectory, withIntermediateDirectories: false)
                let stagedOutputs = [
                    roundDirectory.appendingPathComponent(".first.png"),
                    roundDirectory.appendingPathComponent(".second.png"),
                ]
                try firstPayload.write(to: stagedOutputs[0])
                try secondPayload.write(to: stagedOutputs[1])

                let preferredDestination = roundDirectory.appendingPathComponent("result.png")
                let recorder = ConcurrentCommitRecorder()
                let ready = DispatchGroup()
                let finished = DispatchGroup()
                let start = DispatchSemaphore(value: 0)
                for stagedOutput in stagedOutputs {
                    ready.enter()
                    finished.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        ready.leave()
                        start.wait()
                        recorder.record(Result {
                            try AtomicOutputCommitter.commit(
                                stagedOutput: stagedOutput,
                                preferredDestination: preferredDestination
                            )
                        })
                        finished.leave()
                    }
                }
                ready.wait()
                stagedOutputs.forEach { _ in start.signal() }
                finished.wait()

                let result = recorder.snapshot()
                let outputPaths = Set(result.outputs.map { $0.standardizedFileURL.path })
                let outputPayloads = Set(result.outputs.compactMap { try? Data(contentsOf: $0) })
                guard result.errorCount == 0,
                      outputPaths.count == 2,
                      outputPayloads == Set([firstPayload, secondPayload]) else {
                    return false
                }
                try manager.removeItem(at: roundDirectory)
            } catch {
                return false
            }
        }
        return true
    }

    private static func generativeInstallerActiveGateAndTaskCancellationWork() async -> (
        concurrentInstallWasRejected: Bool,
        taskCancellationPropagated: Bool
    ) {
        let installer = GenerativeModelInstaller()
        let started = InstallerTestSignal()
        let holdingTask = Task {
            try await installer.holdActiveInstallationUntilCancelledForTest {
                started.signal()
            }
        }
        let startDeadline = Date().addingTimeInterval(1)
        while !started.isSet, Date() < startDeadline {
            await Task.yield()
        }
        guard started.isSet else {
            holdingTask.cancel()
            _ = try? await holdingTask.value
            return (false, false)
        }

        let missingSource = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-installer-gate-missing-\(UUID().uuidString)")
        let unusedDestination = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-installer-gate-destination-\(UUID().uuidString)", isDirectory: true)
        let concurrentInstallWasRejected: Bool
        do {
            _ = try await installer.install(
                from: missingSource,
                destination: unusedDestination,
                progress: { _ in }
            )
            concurrentInstallWasRejected = false
        } catch let error as GenerativeModelInstallError {
            concurrentInstallWasRejected = error == .installationInProgress
                && error.errorDescription?.contains("正在进行") == true
                && !FileManager.default.fileExists(atPath: unusedDestination.path)
        } catch {
            concurrentInstallWasRejected = false
        }

        holdingTask.cancel()
        let cancellationReachedPreparation: Bool
        do {
            try await holdingTask.value
            cancellationReachedPreparation = false
        } catch is CancellationError {
            cancellationReachedPreparation = true
        } catch {
            cancellationReachedPreparation = false
        }
        let gateWasReleased: Bool
        do {
            _ = try await installer.install(
                from: missingSource,
                destination: unusedDestination,
                progress: { _ in }
            )
            gateWasReleased = true
        } catch GenerativeModelInstallError.installationInProgress {
            gateWasReleased = false
        } catch {
            gateWasReleased = true
        }
        return (concurrentInstallWasRejected, cancellationReachedPreparation && gateWasReleased)
    }

    private static func generativeInstallerDestinationLockExcludesOtherInstances() async -> (
        secondInstanceWasRejected: Bool,
        lockWasReleased: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-destination-lock-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("vosr-coreml", isDirectory: true)
        let missingSource = root.appendingPathComponent("missing-source")
        defer { try? manager.removeItem(at: root) }

        let firstInstaller = GenerativeModelInstaller()
        let secondInstaller = GenerativeModelInstaller()
        let started = InstallerTestSignal()
        let holdingTask = Task {
            try await firstInstaller.holdDestinationInstallationLockUntilCancelledForTest(
                at: destination,
                onStarted: { started.signal() }
            )
        }
        let lockWasAcquired = await waitForInstallerSignal(started, timeout: 1)
        guard lockWasAcquired else {
            holdingTask.cancel()
            _ = try? await holdingTask.value
            return (false, false)
        }

        let secondInstanceWasRejected: Bool
        do {
            _ = try await secondInstaller.install(
                from: missingSource,
                destination: destination,
                progress: { _ in }
            )
            secondInstanceWasRejected = false
        } catch GenerativeModelInstallError.installationInProgress {
            secondInstanceWasRejected = !manager.fileExists(atPath: destination.path)
        } catch {
            secondInstanceWasRejected = false
        }

        holdingTask.cancel()
        _ = try? await holdingTask.value
        let lockWasReleased: Bool
        do {
            _ = try await secondInstaller.install(
                from: missingSource,
                destination: destination,
                progress: { _ in }
            )
            lockWasReleased = true
        } catch GenerativeModelInstallError.installationInProgress {
            lockWasReleased = false
        } catch {
            lockWasReleased = true
        }
        return (secondInstanceWasRejected, lockWasReleased)
    }

    private static func generativeInstallerAtomicExchangeResiduesRecover() -> (
        archiveFailurePreservedSuccess: Bool,
        crashResidueWasRecovered: Bool,
        firstInstallRaceWasExclusive: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-atomic-exchange-\(UUID().uuidString)", isDirectory: true)
        let oldPayload = Data("old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        let archiveParent = root.appendingPathComponent("archive-failure", isDirectory: true)
        let archiveSource = archiveParent.appendingPathComponent("source", isDirectory: true)
        let archiveDestination = archiveParent.appendingPathComponent("destination", isDirectory: true)
        do {
            try manager.createDirectory(at: archiveSource, withIntermediateDirectories: true)
            try manager.createDirectory(at: archiveDestination, withIntermediateDirectories: true)
            try newPayload.write(to: archiveSource.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: archiveDestination.appendingPathComponent("old-model.bin"))
        } catch {
            return (false, false, false)
        }
        let archiveResult = try? GenerativeModelInstaller.installPreparedBundleWithBackupArchiveFailureForTest(
            from: archiveSource,
            to: archiveDestination
        )
        let residualBackup = archiveResult?.backupURL
        let markerBeforeRecovery = ((try? manager.contentsOfDirectory(atPath: archiveDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let residueWasTruthfullyReturned = archiveResult?.installedURL.standardizedFileURL
                == archiveDestination.standardizedFileURL
            && (try? Data(contentsOf: archiveDestination.appendingPathComponent("new-model.bin"))) == newPayload
            && archiveResult?.warning?.contains("旧模型暂时保留") == true
            && residualBackup?.lastPathComponent.hasPrefix(".vosr-coreml-stage-") == true
            && residualBackup.map {
                (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
            } == true
            && markerBeforeRecovery
        let recoveredArchiveBackups = try? GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
            at: archiveDestination
        )
        let recoveredArchive = recoveredArchiveBackups?.first
        let markerAfterRecovery = ((try? manager.contentsOfDirectory(atPath: archiveDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let archiveFailurePreservedSuccess = residueWasTruthfullyReturned
            && recoveredArchiveBackups?.count == 1
            && recoveredArchive.map {
                (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
            } == true
            && residualBackup.map { !manager.fileExists(atPath: $0.path) } == true
            && !markerAfterRecovery

        let crashParent = root.appendingPathComponent("crash", isDirectory: true)
        let crashSource = crashParent.appendingPathComponent("source", isDirectory: true)
        let crashDestination = crashParent.appendingPathComponent("destination", isDirectory: true)
        do {
            try manager.createDirectory(at: crashSource, withIntermediateDirectories: true)
            try manager.createDirectory(at: crashDestination, withIntermediateDirectories: true)
            try newPayload.write(to: crashSource.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: crashDestination.appendingPathComponent("old-model.bin"))
        } catch {
            return (archiveFailurePreservedSuccess, false, false)
        }
        let simulatedCrashWasRaised: Bool
        do {
            try GenerativeModelInstaller.installPreparedBundleSimulatingCrashAfterExchangeForTest(
                from: crashSource,
                to: crashDestination
            )
            simulatedCrashWasRaised = false
        } catch {
            simulatedCrashWasRaised = true
        }
        let crashMarkerWasPresent = ((try? manager.contentsOfDirectory(atPath: crashDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let recoveredCrashBackups = try? GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
            at: crashDestination
        )
        let crashMarkerRemains = ((try? manager.contentsOfDirectory(atPath: crashDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let crashResidueWasRecovered = simulatedCrashWasRaised
            && crashMarkerWasPresent
            && (try? Data(contentsOf: crashDestination.appendingPathComponent("new-model.bin"))) == newPayload
            && recoveredCrashBackups?.count == 1
            && recoveredCrashBackups?.first.map {
                (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
            } == true
            && !crashMarkerRemains

        let raceParent = root.appendingPathComponent("first-race", isDirectory: true)
        let raceSource = raceParent.appendingPathComponent("source", isDirectory: true)
        let raceDestination = raceParent.appendingPathComponent("destination", isDirectory: true)
        let competingPayload = Data("competing-model".utf8)
        do {
            try manager.createDirectory(at: raceSource, withIntermediateDirectories: true)
            try newPayload.write(to: raceSource.appendingPathComponent("new-model.bin"))
        } catch {
            return (archiveFailurePreservedSuccess, crashResidueWasRecovered, false)
        }
        let raceWasRejected: Bool
        do {
            try GenerativeModelInstaller.installPreparedBundleWithFirstInstallRaceForTest(
                from: raceSource,
                to: raceDestination,
                competingPayload: competingPayload
            )
            raceWasRejected = false
        } catch {
            raceWasRejected = true
        }
        let raceEntries = (try? manager.contentsOfDirectory(atPath: raceParent.path)) ?? []
        let firstInstallRaceWasExclusive = raceWasRejected
            && (try? Data(contentsOf: raceDestination.appendingPathComponent("competitor.bin"))) == competingPayload
            && !manager.fileExists(atPath: raceDestination.appendingPathComponent("new-model.bin").path)
            && !raceEntries.contains(where: { $0.hasPrefix(".vosr-coreml-stage-") })

        return (archiveFailurePreservedSuccess, crashResidueWasRecovered, firstInstallRaceWasExclusive)
    }

    private static func generativeInstallerAbandonedStagingRecoveryCleans() -> Bool {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-abandoned-stage-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let staging = root.appendingPathComponent(
            ".vosr-coreml-stage-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? manager.removeItem(at: root) }
        do {
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data("abandoned-new-model".utf8).write(to: staging.appendingPathComponent("payload.bin"))
            let backups = try GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
                at: destination
            )
            return backups.isEmpty && !manager.fileExists(atPath: staging.path)
        } catch {
            return false
        }
    }

    private static func generativeInstallerRecoverySyncOrderingIsDurable() async -> (
        markerSurvivedFailedParentSync: Bool,
        retrySyncedBeforeMarkerRemoval: Bool,
        entrySyncFailureBlockedRecovery: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-recovery-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let oldPayload = Data("known-good-old-model".utf8)
        let newPayload = Data("new-model".utf8)

        let recoveryParent = root.appendingPathComponent("marker-retry", isDirectory: true)
        let recoverySource = recoveryParent.appendingPathComponent("source", isDirectory: true)
        let recoveryDestination = recoveryParent.appendingPathComponent("destination", isDirectory: true)
        do {
            try manager.createDirectory(at: recoverySource, withIntermediateDirectories: true)
            try manager.createDirectory(at: recoveryDestination, withIntermediateDirectories: true)
            try newPayload.write(to: recoverySource.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: recoveryDestination.appendingPathComponent("old-model.bin"))
            try GenerativeModelInstaller.installPreparedBundleSimulatingCrashAfterExchangeForTest(
                from: recoverySource,
                to: recoveryDestination
            )
            return (false, false, false)
        } catch {
            // The injected post-exchange crash is the fixture setup.
        }
        let markerNameBeforeFailure = ((try? manager.contentsOfDirectory(atPath: recoveryDestination.path)) ?? [])
            .first(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        guard let markerNameBeforeFailure else { return (false, false, false) }
        let failedRecoveryWasReported: Bool
        do {
            _ = try GenerativeModelInstaller.recoverInterruptedAtomicExchangeFailingParentSyncForTest(
                at: recoveryDestination
            )
            failedRecoveryWasReported = false
        } catch let error as GenerativeModelInstallError {
            failedRecoveryWasReported = error.localizedDescription.contains("已保留恢复标记等待重试")
        } catch {
            failedRecoveryWasReported = false
        }
        let markerAfterFailure = recoveryDestination.appendingPathComponent(markerNameBeforeFailure)
        let archivedOldModel = ((try? manager.contentsOfDirectory(
            at: recoveryParent,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        )) ?? []).first {
            $0.lastPathComponent.hasPrefix("vosr-coreml.previous.")
                && (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
        }
        let markerSurvivedFailedParentSync = failedRecoveryWasReported
            && manager.fileExists(atPath: markerAfterFailure.path)
            && archivedOldModel != nil

        let retryBackups = try? GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
            at: recoveryDestination
        )
        let retrySyncedBeforeMarkerRemoval = markerSurvivedFailedParentSync
            && retryBackups?.isEmpty == true
            && !manager.fileExists(atPath: markerAfterFailure.path)
            && archivedOldModel.map { manager.fileExists(atPath: $0.path) } == true

        let entryParent = root.appendingPathComponent("entry", isDirectory: true)
        let entryDestination = entryParent.appendingPathComponent("destination", isDirectory: true)
        let entryMarker = entryDestination.appendingPathComponent(
            ".jgv-vosr-swap-\(UUID().uuidString)"
        )
        do {
            try manager.createDirectory(at: entryDestination, withIntermediateDirectories: true)
            guard manager.createFile(atPath: entryMarker.path, contents: Data("marker".utf8)) else {
                return (markerSurvivedFailedParentSync, retrySyncedBeforeMarkerRemoval, false)
            }
        } catch {
            return (markerSurvivedFailedParentSync, retrySyncedBeforeMarkerRemoval, false)
        }
        let entryFailureWasReported: Bool
        do {
            _ = try await GenerativeModelInstaller().installWithEntryParentSyncFailureForTest(
                from: entryDestination,
                to: entryDestination
            )
            entryFailureWasReported = false
        } catch let error as GenerativeModelInstallError {
            entryFailureWasReported = error.localizedDescription.contains("未执行恢复或快速返回")
        } catch {
            entryFailureWasReported = false
        }
        let entrySyncFailureBlockedRecovery = entryFailureWasReported
            && manager.fileExists(atPath: entryMarker.path)
        return (
            markerSurvivedFailedParentSync,
            retrySyncedBeforeMarkerRemoval,
            entrySyncFailureBlockedRecovery
        )
    }

    private static func generativeInstallerBackupDurabilityFailureRestoresOldModel() -> Bool {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-backup-durability-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let oldPayload = Data("known-good-old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: source.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: destination.appendingPathComponent("old-model.bin"))
        } catch {
            return false
        }

        let failureWasReported: Bool
        do {
            _ = try GenerativeModelInstaller.installPreparedBundleWithBackupDurabilityFailureForTest(
                from: source,
                to: destination
            )
            failureWasReported = false
        } catch let error as GenerativeModelInstallError {
            failureWasReported = error.localizedDescription.contains("备份目录持久化失败")
                && error.localizedDescription.contains("已原子恢复旧模型")
        } catch {
            failureWasReported = false
        }

        let parentEntries = ((try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        )) ?? [])
        let failedNewResidue = parentEntries.first {
            $0.lastPathComponent.hasPrefix("vosr-coreml.previous.")
        }
        return failureWasReported
            && (try? Data(contentsOf: destination.appendingPathComponent("old-model.bin"))) == oldPayload
            && !manager.fileExists(atPath: destination.appendingPathComponent("new-model.bin").path)
            && failedNewResidue.map {
                (try? Data(contentsOf: $0.appendingPathComponent("new-model.bin"))) == newPayload
            } == true
            && !parentEntries.contains(where: { $0.lastPathComponent.hasPrefix(".vosr-coreml-stage-") })
    }

    private static func generativeInstallerDurabilityRollbackFailureWarnsTruthfully() -> Bool {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-rollback-warning-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let oldPayload = Data("known-good-old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: source.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: destination.appendingPathComponent("old-model.bin"))
            let result = try GenerativeModelInstaller.installPreparedBundleWithDurabilityRollbackFailureForTest(
                from: source,
                to: destination
            )
            return result.warning?.contains("无法原子恢复") == true
                && (try? Data(contentsOf: destination.appendingPathComponent("new-model.bin"))) == newPayload
                && !manager.fileExists(atPath: destination.appendingPathComponent("old-model.bin").path)
                && result.backupURL.map {
                    (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
                } == true
        } catch {
            return false
        }
    }

    private static func generativeInstallerTaskCancellationBoundaryIsAtomic() async -> (
        beforeCommitWasCancelled: Bool,
        afterCommitReturnedSuccess: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-task-cancellation-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let sourceFile = source.appendingPathComponent("new-model.bin")
        let destinationFile = destination.appendingPathComponent("old-model.bin")
        let oldPayload = Data("old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: sourceFile)
            try oldPayload.write(to: destinationFile)
        } catch {
            return (false, false)
        }

        let installer = GenerativeModelInstaller()
        let earlyBarrier = InstallerTestSignal()
        let earlyTask = Task {
            try await installer.installPreparedBundleForTaskCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .beforeCommit,
                onCancellationPoint: { earlyBarrier.signalAndWaitForRelease() }
            )
        }
        let earlyReached = await waitForInstallerSignal(earlyBarrier, timeout: 1)
        earlyTask.cancel()
        earlyBarrier.release()
        let earlyThrewCancellation: Bool
        do {
            _ = try await earlyTask.value
            earlyThrewCancellation = false
        } catch is CancellationError {
            earlyThrewCancellation = true
        } catch {
            earlyThrewCancellation = false
        }
        let entriesAfterEarlyCancellation = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let beforeCommitWasCancelled = earlyReached
            && earlyThrewCancellation
            && (try? Data(contentsOf: destinationFile)) == oldPayload
            && !manager.fileExists(atPath: destination.appendingPathComponent("new-model.bin").path)
            && !entriesAfterEarlyCancellation.contains(where: {
                $0.hasPrefix(".vosr-coreml-stage-") || $0.hasPrefix("vosr-coreml.previous.")
            })

        let lateBarrier = InstallerTestSignal()
        let lateTask = Task {
            try await installer.installPreparedBundleForTaskCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .afterCommitStarted,
                onCancellationPoint: { lateBarrier.signalAndWaitForRelease() }
            )
        }
        let lateReached = await waitForInstallerSignal(lateBarrier, timeout: 1)
        lateTask.cancel()
        lateBarrier.release()
        let lateResult = try? await lateTask.value
        let installedFile = destination.appendingPathComponent("new-model.bin")
        let backupContainsOldModel = lateResult?.backupURL.map {
            (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
        } ?? false
        let remainingEntries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let afterCommitReturnedSuccess = lateReached
            && lateResult?.installedURL.standardizedFileURL == destination.standardizedFileURL
            && (try? Data(contentsOf: installedFile)) == newPayload
            && backupContainsOldModel
            && !remainingEntries.contains(where: { $0.hasPrefix(".vosr-coreml-stage-") })

        return (beforeCommitWasCancelled, afterCommitReturnedSuccess)
    }

    private static func waitForInstallerSignal(
        _ signal: InstallerTestSignal,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !signal.isSet, Date() < deadline {
            await Task.yield()
        }
        return signal.isSet
    }

    private static func generativeInstallerAlreadyInstalledBoundaryIsLinearized() -> (
        beforeCompletionWasCancelled: Bool,
        afterCompletionReturnedSuccess: Bool
    ) {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-already-installed-\(UUID().uuidString)", isDirectory: true)
        let beforeCompletionWasCancelled: Bool
        do {
            _ = try GenerativeModelInstaller.completeAlreadyInstalledForCancellationTest(
                at: destination,
                cancelBeforeCompletion: true
            )
            beforeCompletionWasCancelled = false
        } catch is CancellationError {
            beforeCompletionWasCancelled = true
        } catch {
            beforeCompletionWasCancelled = false
        }
        let lateOutcome = try? GenerativeModelInstaller.completeAlreadyInstalledForCancellationTest(
            at: destination,
            cancelBeforeCompletion: false
        )
        let afterCompletionReturnedSuccess = lateOutcome?.result.wasAlreadyInstalled == true
            && lateOutcome?.result.installedURL.standardizedFileURL == destination.standardizedFileURL
            && lateOutcome?.cancellationWasAccepted == false
        return (beforeCompletionWasCancelled, afterCompletionReturnedSuccess)
    }

    private static func generativeInstallerPostValidationFailureRecoversSafely() -> (
        backupWasRestored: Bool,
        badDestinationWasQuarantined: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-post-validation-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }

        let restoreParent = root.appendingPathComponent("restore", isDirectory: true)
        let restoreDestination = restoreParent.appendingPathComponent("vosr-coreml", isDirectory: true)
        let restoreBackup = restoreParent.appendingPathComponent("vosr-coreml.previous", isDirectory: true)
        let newPayload = Data("invalid-new-model".utf8)
        let oldPayload = Data("known-good-old-model".utf8)
        do {
            try manager.createDirectory(at: restoreDestination, withIntermediateDirectories: true)
            try manager.createDirectory(at: restoreBackup, withIntermediateDirectories: true)
            try newPayload.write(to: restoreDestination.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: restoreBackup.appendingPathComponent("old-model.bin"))
        } catch {
            return (false, false)
        }
        let restoreFailureWasReported: Bool
        do {
            try GenerativeModelInstaller.failCommittedInstallationValidationForTest(
                at: restoreDestination,
                backup: restoreBackup
            )
            restoreFailureWasReported = false
        } catch let error as GenerativeModelInstallError {
            if case .installationFailed = error {
                restoreFailureWasReported = error.localizedDescription.contains("恢复旧模型")
            } else {
                restoreFailureWasReported = false
            }
        } catch {
            restoreFailureWasReported = false
        }
        let restoreEntries = (try? manager.contentsOfDirectory(atPath: restoreParent.path)) ?? []
        let backupWasRestored = restoreFailureWasReported
            && (try? Data(contentsOf: restoreDestination.appendingPathComponent("old-model.bin"))) == oldPayload
            && !manager.fileExists(atPath: restoreDestination.appendingPathComponent("new-model.bin").path)
            && !manager.fileExists(atPath: restoreBackup.path)
            && !restoreEntries.contains(where: { $0.hasPrefix(".vosr-coreml-failed-") })

        let quarantineParent = root.appendingPathComponent("quarantine", isDirectory: true)
        let quarantineDestination = quarantineParent.appendingPathComponent("vosr-coreml", isDirectory: true)
        do {
            try manager.createDirectory(at: quarantineDestination, withIntermediateDirectories: true)
            try newPayload.write(to: quarantineDestination.appendingPathComponent("new-model.bin"))
        } catch {
            return (backupWasRestored, false)
        }
        let quarantineFailureWasReported: Bool
        do {
            try GenerativeModelInstaller.failCommittedInstallationValidationForTest(
                at: quarantineDestination,
                backup: nil
            )
            quarantineFailureWasReported = false
        } catch let error as GenerativeModelInstallError {
            if case .installationFailed = error {
                quarantineFailureWasReported = error.localizedDescription.contains("已隔离")
            } else {
                quarantineFailureWasReported = false
            }
        } catch {
            quarantineFailureWasReported = false
        }
        let quarantineEntries = ((try? manager.contentsOfDirectory(
            at: quarantineParent,
            includingPropertiesForKeys: nil
        )) ?? []).filter { $0.lastPathComponent.hasPrefix(".vosr-coreml-failed-") }
        let quarantinedPayload = quarantineEntries.first.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent("new-model.bin"))
        }
        let badDestinationWasQuarantined = quarantineFailureWasReported
            && !manager.fileExists(atPath: quarantineDestination.path)
            && quarantineEntries.count == 1
            && quarantinedPayload == newPayload

        return (backupWasRestored, badDestinationWasQuarantined)
    }

    private static func generativeInstallerCancellationBoundaryIsAtomic() -> (
        beforeCommitPreservedDestination: Bool,
        afterCommitReturnedSuccess: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-cancellation-selftest-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let sourceFile = source.appendingPathComponent("new-model.bin")
        let destinationFile = destination.appendingPathComponent("old-model.bin")
        let oldPayload = Data("old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: sourceFile)
            try oldPayload.write(to: destinationFile)
        } catch {
            return (false, false)
        }

        let cancelledBeforeCommit: Bool
        do {
            _ = try GenerativeModelInstaller.installPreparedBundleForCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .beforeCommit
            )
            cancelledBeforeCommit = false
        } catch is CancellationError {
            cancelledBeforeCommit = true
        } catch {
            cancelledBeforeCommit = false
        }
        let entriesAfterEarlyCancellation = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let beforeCommitPreservedDestination = cancelledBeforeCommit
            && (try? Data(contentsOf: destinationFile)) == oldPayload
            && !manager.fileExists(atPath: destination.appendingPathComponent("new-model.bin").path)
            && !entriesAfterEarlyCancellation.contains(where: {
                $0.hasPrefix(".vosr-coreml-stage-") || $0.hasPrefix("vosr-coreml.previous.")
            })

        let lateOutcome = try? GenerativeModelInstaller.installPreparedBundleForCancellationTest(
            from: source,
            to: destination,
            cancellingAt: .afterCommitStarted
        )
        let installedFile = destination.appendingPathComponent("new-model.bin")
        let backupContainsOldModel = lateOutcome?.result.backupURL.map {
            (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
        } ?? false
        let remainingEntries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let afterCommitReturnedSuccess = lateOutcome?.cancellationWasAccepted == false
            && lateOutcome?.result.installedURL.standardizedFileURL == destination.standardizedFileURL
            && (try? Data(contentsOf: installedFile)) == newPayload
            && backupContainsOldModel
            && !remainingEntries.contains(where: { $0.hasPrefix(".vosr-coreml-stage-") })

        return (beforeCommitPreservedDestination, afterCommitReturnedSuccess)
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
