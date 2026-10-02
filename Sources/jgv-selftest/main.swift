import Darwin
import Foundation
import JiGuangVisionCore

@MainActor
struct SelfTest {
    static var checkCount = 0

    static func main() async {
        let arguments = ProcessInfo.processInfo.arguments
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

        var failures: [String] = []

        await runProcessRunnerTests(into: &failures)
        runMediaTests(into: &failures)
        runPreviewCropTests(into: &failures)
        await runGenerativeModelInstallerTests(into: &failures)
        runSettingsAndMediaTests(into: &failures)
        runRecoveryTests(into: &failures)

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

    static func check(_ condition: Bool, _ name: String, into failures: inout [String]) {
        checkCount += 1
        if condition { print("通过：\(name)") } else { failures.append(name) }
    }
}

await SelfTest.main()
