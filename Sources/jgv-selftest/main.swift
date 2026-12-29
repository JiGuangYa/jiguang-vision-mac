import Darwin
import Foundation
import JiGuangVisionCore

@MainActor
struct SelfTest {
    static var checkCount = 0

    static func main() async {
        guard setenv("JGV_ISOLATED_TOOL_DISCOVERY", "1", 1) == 0,
              unsetenv("JGV_GENERATIVE_MODELS_DIR") == 0 else { exit(1) }
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.count == 3, arguments[1] == "--energy-policy-fixture" {
            do { try await EnergyPolicyFixture.run(arguments[2]) }
            catch { FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1) }
            return
        }
        if arguments.count == 5, arguments[1] == "--process-fidelity-fixture" {
            do {
                var options = try JSONDecoder().decode(ProcessingOptions.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[3])))
                options.outputDirectory = URL(fileURLWithPath: arguments[4], isDirectory: true)
                let outputs = try await MediaProcessor().process(inputs: [URL(fileURLWithPath: arguments[2])], mode: .imageUpscale, options: options) {
                    print("[\(Int(($0.fraction * 100).rounded()))%] \($0.stage) \($0.detail)")
                }
                outputs.forEach { print("输出：\($0.path)") }
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1)
            }
            return
        }
        if arguments.count == 6, arguments[1] == "--photo-fidelity-fixture" {
            do {
                let input = URL(fileURLWithPath: arguments[2])
                let options = try JSONDecoder().decode(ProcessingOptions.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[5])))
                let report = try PhotoFidelityProcessor.process(input: input, selectionInput: input,
                    aiOutput: URL(fileURLWithPath: arguments[3]), output: URL(fileURLWithPath: arguments[4]), options: options)
                print(report.summary)
            } catch {
                FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8)); exit(1)
            }
            return
        }
        if arguments.count == 5, arguments[1] == "--video-chunk-fixture", let framesPerChunk = Int(arguments[3]), framesPerChunk > 0 {
            exit(await runVideoChunkFixture(
                input: URL(fileURLWithPath: arguments[2]),
                framesPerChunk: framesPerChunk,
                outputDirectory: URL(fileURLWithPath: arguments[4], isDirectory: true)
            ))
        }
        if arguments.count == 5,
           arguments[1] == "--guarded-recovery-child" {
            let lease = ProcessLifetimeLease(
                fileURL: URL(fileURLWithPath: arguments[2])
            )
            let store = ProcessingSessionStore(
                fileURL: URL(fileURLWithPath: arguments[3])
            )
            if lease.isHeld {
                _ = store.loadForLaunch()
            }
            try? Data(lease.isHeld ? "held".utf8 : "blocked".utf8).write(
                to: URL(fileURLWithPath: arguments[4])
            )
            return
        }
        if arguments.count == 3,
           arguments[1] == "--clear-recovery-child" {
            let store = ProcessingSessionStore(
                fileURL: URL(fileURLWithPath: arguments[2])
            )
            try? store.clear()
            return
        }
        if arguments.count == 3, arguments[1] == "--pause-parent-child" {
            await runPauseParentDeathChild(marker: URL(fileURLWithPath: arguments[2]))
            return
        }
        if arguments.count == 5, arguments[1] == "--pause-video-fixture" {
            let code = await runPauseVideoFixture(
                input: URL(fileURLWithPath: arguments[2]),
                outputDirectory: URL(fileURLWithPath: arguments[3], isDirectory: true),
                paused: arguments[4] == "paused"
            )
            exit(code)
        }
        if arguments.contains("--running-queue-acceptance") {
            exit(await RunningQueueAcceptance.run(throughput: arguments.contains("--throughput")))
        }

        if arguments.count == 4, arguments[1] == "--faithful-group-fixture" {
            exit(await runFaithfulGroupFixture(root: URL(fileURLWithPath: arguments[2], isDirectory: true), scenario: arguments[3]))
        }
        if arguments.count == 3, arguments[1] == "--commit-volume-fixture" {
            exit(runCommitVolumeFixture(directory: URL(fileURLWithPath: arguments[2], isDirectory: true)))
        }
        if arguments.count == 4, arguments[1] == "--comparison-batch-fixture" {
            exit(await runComparisonBatchFixture(root: URL(fileURLWithPath: arguments[2]), grouped: arguments[3] == "grouped"))
        }

        var failures: [String] = []

        check(ProcessInfo.processInfo.environment["JGV_GENERATIVE_MODELS_DIR"] == nil,
              "自检入口清除继承的生成式模型目录", into: &failures)
        runTestIsolationTests(into: &failures)
        await runProcessRunnerTests(into: &failures)
        await runPauseParentDeathSelfTest(into: &failures)
        runMediaTests(into: &failures)
        runVideoContainerTests(into: &failures)
        runVideoProResTests(into: &failures)
        runVideoDirectTests(into: &failures)
        await runVideoCoreMLStreamTests(into: &failures)
        runQueueStateTests(into: &failures)
        await runQueueProductivityTests(into: &failures)
        await runQueueControlTests(into: &failures)
        runCompletionNotifierTests(into: &failures)
        runFastPhotoModelTests(into: &failures)
        await runCoreMLUpscaleTests(into: &failures)
        await runCustomModelTests(into: &failures)
        await runRealESRGANRetryTests(into: &failures)
        await runEnginePerformanceTests(into: &failures)
        await runPhotoPerformanceTests(into: &failures)
        await runImageOutputFormatTests(into: &failures)
        await runImageQualityOptionsTests(into: &failures)
        await runImageMetadataTests(into: &failures)
        await runCameraRAWTests(into: &failures)
        await runAnimatedImageTests(into: &failures)
        runVideoRangeTests(into: &failures)
        runVideoWorkflowTests(into: &failures)
        await runDisplayFitTests(into: &failures)
        runPhotoWorkflowTests(into: &failures)
        runOutputNamingTests(into: &failures)
        await runComparisonTests(into: &failures)
        runBatchReviewTests(into: &failures)
        runVideoChunkTests(into: &failures)
        runVideoSegmentCheckpointTests(into: &failures)
        runPreviewCropTests(into: &failures)
        runPhotoFidelityTests(into: &failures)
        await runGenerativeModelInstallerTests(into: &failures)
        await runArchiveHardeningTests(into: &failures)
        runDurabilityTests(into: &failures)
        runSettingsAndMediaTests(into: &failures)
        runPresetTests(into: &failures)
        runInterpolationSettingsTests(into: &failures)
        await runVideoTimelineTests(into: &failures)
        runVideoSourceTests(into: &failures)
        runVideoGeometryTests(into: &failures)
        runRecoveryTests(into: &failures)
        runAutomationTests(into: &failures)
        runRecoveryBaselineCacheTests(into: &failures)
        await runCoreConcurrencyReviewTests(into: &failures)
        await runFaithfulGroupFailureTests(into: &failures)
        runVideoEstimateTests(into: &failures)
        runImageEstimateTests(into: &failures)
        runProcessingTimeTests(into: &failures)
        runUpdateTests(into: &failures)
        await runGenerativeTests(into: &failures)

        let batchReport = BatchProcessingReport(
            completions: [
                BatchProcessingCompletion(input: URL(fileURLWithPath: "/tmp/a.png"), output: URL(fileURLWithPath: "/tmp/a-output.png")),
                BatchProcessingCompletion(input: URL(fileURLWithPath: "/tmp/c.png"), output: URL(fileURLWithPath: "/tmp/c-output.png"))
            ],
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

    static func check(_ condition: Bool, _ name: String, into failures: inout [String]) {
        checkCount += 1
        if condition { print("通过：\(name)") } else { failures.append(name) }
    }
}

await SelfTest.main()
