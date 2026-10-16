import Foundation
import JiGuangVisionCore

extension SelfTest {
    /// Journal appends reuse the baseline identifier they last read, so a
    /// baseline replaced by another process or corrupted in place must still
    /// be detected before anything is appended to it.
    static func runRecoveryBaselineCacheTests(into failures: inout [String]) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-recovery-cache-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recordURL = directory.appendingPathComponent("pending-session.json")
        let inputs = (0..<3).map { directory.appendingPathComponent("input-\($0).png") }
        let outputs = (0..<3).map { directory.appendingPathComponent("output-\($0).png") }
        func session(_ identifier: UUID) -> PendingProcessingSession {
            PendingProcessingSession(
                identifier: identifier, startedAt: Date(timeIntervalSince1970: 1_000), mode: .imageUpscale,
                options: ProcessingOptions(), remainingInputs: inputs, completedOutputs: []
            )
        }
        let owner = ProcessingSessionStore(fileURL: recordURL)
        let otherProcess = ProcessingSessionStore(fileURL: recordURL)
        let first = session(UUID()), replacement = session(UUID())

        try? owner.save(first)
        let repeatedAppends = (0..<2).allSatisfy { index in
            (try? owner.append([.completed(input: inputs[index], output: outputs[index])], to: first.identifier)) != nil
        }
        try? otherProcess.clear()
        try? otherProcess.save(replacement)
        var replacedBaselineRejected = false
        do {
            try owner.append([.completed(input: inputs[2], output: outputs[2])], to: first.identifier)
        } catch let error as ProcessingSessionStoreError {
            replacedBaselineRejected = error == .ownershipConflict(expected: first.identifier, actual: replacement.identifier)
        } catch {}
        check(repeatedAppends && replacedBaselineRejected && (try? owner.load()) == replacement,
              "恢复日志追加复用基线身份，且能识别其他进程替换的基线", into: &failures)

        // Overwrite the baseline in place with same-length garbage.
        try? owner.append([.completed(input: inputs[0], output: outputs[0])], to: replacement.identifier)
        var corruptBaselineRejected = false
        if let original = try? Data(contentsOf: recordURL),
           let handle = try? FileHandle(forWritingTo: recordURL) {
            try? handle.write(contentsOf: Data(repeating: 0x7B, count: original.count))
            try? handle.close()
            do {
                try owner.append([.completed(input: inputs[1], output: outputs[1])], to: replacement.identifier)
            } catch is ProcessingSessionStoreError {
            } catch {
                corruptBaselineRejected = true
            }
        }
        check(corruptBaselineRejected, "就地损坏的恢复基线在追加前被拒绝", into: &failures)
    }
}
