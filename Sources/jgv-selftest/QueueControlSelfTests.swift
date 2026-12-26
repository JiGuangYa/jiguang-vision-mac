import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runQueueControlTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-queue-control-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false) }
        catch { failures.append("队列控制测试目录：\(error.localizedDescription)"); return }

        let a = root.appendingPathComponent("a.png")
        let b = root.appendingPathComponent("b.png")
        let c = root.appendingPathComponent("c.png")
        let d = root.appendingPathComponent("d.png")

        do {
            let session = PendingProcessingSession(mode: .imageUpscale, options: ProcessingOptions(), remainingInputs: [a, b])
            let journalStore = ProcessingSessionStore(fileURL: root.appendingPathComponent("journal-recovery.json"))
            try journalStore.save(session)
            try journalStore.append([.appendedInputs([c, d]), .reorderedInputs([d, a, b, c]), .removedInput(b)], to: session.identifier)
            let loaded = try journalStore.load()
            check(loaded?.remainingInputs == [d, a, c], "队列控制：恢复日志往返追加、重排、移除", into: &failures)

            let old = try JSONDecoder().decode(PendingProcessingSession.self, from: JSONEncoder().encode(session))
            check(old.remainingInputs == [a, b], "队列控制：旧版本恢复记录仍可解码", into: &failures)

            var edge = session
            edge.markCompleted(input: a, output: root.appendingPathComponent("a-output.mp4"))
            _ = edge.appendPendingInputs([c])
            check(edge.remainingInputs == [b, c], "竞态：最后一项完成边界追加仍保留在恢复队列", into: &failures)
            check(edge.reorderPendingInputs([c, b]) && edge.remainingInputs == [c, b]
                  && edge.appendPendingInputs([a]).isEmpty,
                  "恢复队列：重排保留已完成输入并继续去重", into: &failures)

            let legacyJSON = #"{"remainingInputs":["file:///tmp/v1.png"],"workDirectories":[],"mode":"imageUpscale","startedAt":819998123.165064,"completedOutputs":[],"options":{"interpolationFactor":2,"imageProtectionSelections":[],"videoInputHandling":{"deinterlace":"automatic","hdr":"convertToSDR"},"imageEngine":"faithful","preserveMetadata":true,"useTTA":false,"imageOutputFormat":"png","protectImageText":false,"chunkStorageLimitGB":6,"scale":2,"videoQuality":"balanced","interpolationSettings":{"target":"factor","engine":"rife","slowMotionFactor":1},"tileSize":0,"model":"realesrgan-x4plus","generativeSeed":42,"videoCodec":"automatic","generativeColorAlignment":"adaptive","imageAIStrength":1,"outputNaming":{"preserveFolderStructure":false,"folderRoots":[],"preserveFileDates":false},"imageOutputQuality":"high","imageOutputSizing":{"kind":"scale"}},"identifier":"85ECBC6D-D273-44D9-8A52-7EEDA75EFFBB"}"#
            let legacy = try JSONDecoder().decode(PendingProcessingSession.self, from: Data(legacyJSON.utf8))
            check(legacy.remainingInputs == [URL(fileURLWithPath: "/tmp/v1.png")],
                  "v1.9 固定恢复 JSON 可由新版本解码", into: &failures)
            let legacyJournal = #"{"sessionIdentifier":"85ECBC6D-D273-44D9-8A52-7EEDA75EFFBB","kind":"workDirectory","input":null,"output":null,"directory":"file:///tmp/.jgv-video-v1"}"#
            let legacyStore = ProcessingSessionStore(fileURL: root.appendingPathComponent("legacy-recovery.json"))
            try legacyStore.save(legacy)
            try Data((legacyJournal + "\n").utf8).write(to: legacyStore.journalFileURL)
            check(try legacyStore.load()?.workDirectories == [URL(fileURLWithPath: "/tmp/.jgv-video-v1")],
                  "v1.9 固定 journal kind 可由新版本回放且只记录暂存目录", into: &failures)
        } catch {
            failures.append("队列控制恢复往返：\(error.localizedDescription)")
        }

        check(CompletionActionPlanner.allows(.quit, hasFailures: false) && CompletionActionPlanner.allows(.sleep, hasFailures: true),
              "完成动作：正常完成可退出，有失败项目仍可睡眠", into: &failures)
        check(!CompletionActionPlanner.allows(.quit, hasFailures: true) && !CompletionActionPlanner.allows(.none, hasFailures: false),
              "完成动作：有失败项目不自动退出，未选择时不执行", into: &failures)
        var badge = CompletionBadge(total: 3)
        badge.receive(ProgressUpdate(fraction: 1, stage: "", kind: .completedFile))
        badge.changeTotal(by: 2); badge.changeTotal(by: -1)
        check(badge.remaining == 3, "角标：处理中追加和移除后剩余数正确", into: &failures)
    }
}
