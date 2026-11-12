import Foundation
import JiGuangVisionCore

/// Regression checks for the 2026-11-12 core concurrency and recovery review
/// (docs/reviews/2026-11-12-core-concurrency-review.md). Each check names the
/// finding it pins down.
extension SelfTest {
    static func runCoreConcurrencyReviewTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-core-review-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        checkSnapshotKeepsJournalFacts(root: root, into: &failures)
    }

    /// R1: a full snapshot written from the app's in-memory view must not
    /// discard journal entries that were made durable after that view was
    /// drained (a parallel worker commits between the drain and the save).
    private static func checkSnapshotKeepsJournalFacts(root: URL, into failures: inout [String]) {
        let directory = root.appendingPathComponent("snapshot-merge", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent("JiGuang Vision Output", isDirectory: true)
        let inputA = directory.appendingPathComponent("a.png")
        let inputB = directory.appendingPathComponent("b.png")
        let inputC = directory.appendingPathComponent("c.png")
        let outputA = output.appendingPathComponent("a-AI-2x.png")
        let workDirectory = output.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        let store = ProcessingSessionStore(fileURL: directory.appendingPathComponent("pending-session.json"))
        let base = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 1_000),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [inputA, inputB]
        )
        try? store.save(base)
        // A worker durably acknowledges its work directory and its committed
        // output. Its progress events have not reached the UI yet, so the
        // snapshot the UI writes next still lists A as pending.
        try? store.append([
            .workDirectory(workDirectory),
            .completed(input: inputA, output: outputA),
        ], to: base.identifier)
        let staleSnapshot = base
        let saved = (try? store.save(staleSnapshot)) != nil
        let loaded = try? store.load()
        check(
            saved
                && loaded?.remainingInputs == [inputB]
                && loaded?.completedOutputs == [outputA.standardizedFileURL]
                && loaded?.workDirectories == [workDirectory.standardizedFileURL],
            "R1 完整快照不会丢弃快照之后才被 UI 看到的已持久化完成项与暂存目录",
            into: &failures
        )

        // A takeover deliberately drops an output that went missing before
        // resume; the merge must not resurrect it, and it must not reopen
        // inputs the snapshot no longer lists.
        var takeoverBase = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 2_000),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [inputA, inputB, inputC]
        )
        let takeoverStore = ProcessingSessionStore(fileURL: directory.appendingPathComponent("takeover-session.json"))
        try? takeoverStore.save(takeoverBase)
        try? takeoverStore.append([.completed(input: inputA, output: outputA)], to: takeoverBase.identifier)
        takeoverBase = PendingProcessingSession(
            identifier: takeoverBase.identifier,
            startedAt: takeoverBase.startedAt,
            mode: takeoverBase.mode,
            options: takeoverBase.options,
            remainingInputs: [inputB],
            completedOutputs: []
        )
        let takeoverSaved = (try? takeoverStore.save(takeoverBase)) != nil
        check(
            takeoverSaved && (try? takeoverStore.load()) == takeoverBase,
            "R1 接管快照合并日志时不复活已缺失输出，也不改变快照外的队列",
            into: &failures
        )
    }
}
