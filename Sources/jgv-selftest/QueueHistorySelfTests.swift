import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runQueueMenuTests(into failures: inout [String]) {
        let hidden = QueueMenuStatus(enabled: false, processing: true, paused: false, fraction: 0.2, remaining: 30)
        let done = QueueMenuStatus(enabled: true, processing: false, paused: false, fraction: 1, remaining: nil)
        var clock = ProcessingTimeEstimate(start: 0, estimatedSeconds: nil)
        let sample = clock.sample(progress: 0.25, at: 10)
        let active = QueueMenuStatus(enabled: true, processing: true, paused: false, fraction: 0.25, remaining: sample.remaining)
        clock.setPaused(true, at: 10)
        let paused = QueueMenuStatus(enabled: true, processing: true, paused: true, fraction: 0.25,
                                     remaining: clock.sample(progress: 0.25, at: 95).remaining)
        check(hidden == nil && done == nil, "关闭开关或结束处理立即撤下菜单栏进度", into: &failures)
        let finishing = QueueMenuStatus(enabled: true, processing: true, paused: true,
                                        fraction: 0.25, remaining: 30, finishing: true)
        check(finishing?.canPause == false && finishing?.paused == false && finishing?.estimate == "正在收尾"
              && active?.canPause == true, "收尾时禁用无效暂停并停止过期倒计时", into: &failures)
        check(active?.estimate == "预计剩余 30 秒" && paused?.estimate == active?.estimate
              && active?.title == "25%" && active?.control == "暂停任务" && paused?.control == "继续任务",
              "菜单栏显示真实计时估算，暂停冻结剩余时间并切换操作", into: &failures)
        let malformed = QueueMenuStatus(enabled: true, processing: true, paused: false, fraction: .nan, remaining: .infinity)
        check(malformed?.title == "0%" && malformed?.estimate == "正在估算剩余时间…", "无效菜单进度安全降级", into: &failures)
    }

    static func runQueueHistoryTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-history-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func writeImage(_ file: URL, scale: Int) throws {
            guard let context = CGContext(data: nil, width: 40 * scale, height: 24 * scale, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let image = context.makeImage(),
                  let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)
            else { throw CocoaError(.fileWriteUnknown) }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let input = root.appendingPathComponent("source.png"), output = root.appendingPathComponent("finished.png")
            try writeImage(input, scale: 1)
            try writeImage(output, scale: 3)
            let file = root.appendingPathComponent("history.json")
            let store = ProcessingHistoryStore(fileURL: file)
            let writer = QueueHistoryWriter(store: store, ffprobe: nil)
            var locks = QueuePresetLocks()
            locks.assign(.init(name: "锁定", mode: .imageUpscale, options: .init(scale: 3, model: .anime)), to: [input])
            let session = PendingProcessingSession(mode: .imageUpscale, options: .init(scale: 2, outputDirectory: root),
                                                   remainingInputs: [input], presetLocks: locks)
            let journal = ProcessingSessionStore(fileURL: root.appendingPathComponent("pending.json"))
            try journal.save(session)
            let queue = RunningQueue(session: session, store: journal, onCommit: { writer.submit($0) })
            _ = queue.claim([input], revision: 0)
            try await Task.sleep(for: .milliseconds(10))
            try queue.record(.completed(input: input, output: output))
            let writeIssue = await writer.finish()
            let records = try await ProcessingHistoryStore(fileURL: file).load()
            guard let entry = records.first else { throw CocoaError(.fileReadCorruptFile) }
            check(writeIssue == nil && records.count == 1 && entry.inputSize?.description == "40×24"
                  && entry.outputSize?.description == "120×72" && entry.elapsedSeconds >= 0.009,
                  "历史读取实际输入与成品尺寸，从认领计时至提交", into: &failures)
            let current = ProcessingOptions(outputDirectory: root.appendingPathComponent("elsewhere"))
            let restored = entry.reusing(on: current, inputs: [])
            check(restored.scale == 3 && restored.model == .anime && restored.outputDirectory == current.outputDirectory
                  && entry.presetName == "锁定" && entry.options.outputDirectory == nil,
                  "历史复用当时的锁定参数并保留当前输出目录", into: &failures)
            guard let replay = try journal.load() else { throw CocoaError(.fileReadCorruptFile) }
            let crashStore = ProcessingHistoryStore(fileURL: root.appendingPathComponent("after-crash.json"))
            try await crashStore.recover(replay.pendingHistory, ffprobe: nil)
            try journal.save(queue.session)
            let compacted = try journal.load()
            try await crashStore.recover(compacted?.pendingHistory ?? [], ffprobe: nil)
            let recovered = try await crashStore.load()
            check(recovered == records && replay.remainingInputs.isEmpty && replay.presetLocks.isEmpty
                  && compacted?.pendingHistory.first?.id == entry.id,
                  "崩溃后从完成日志补全锁定配方和耗时，快照重放不生成重复记录", into: &failures)
            try await crashStore.clear(recoveryStore: journal)
            let afterClear = try journal.load()
            check(afterClear?.pendingHistory.isEmpty == true && afterClear?.completedOutputs == [output]
                  && afterClear?.remainingInputs.isEmpty == true, "清空历史后重启不复活记录且不改变续跑点", into: &failures)
            let marker = root.appendingPathComponent("keep/child")
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([42]).write(to: marker)
            let wrongPath = ProcessingHistoryStore(fileURL: marker.deletingLastPathComponent())
            let deletedDirectory: Void? = try? await wrongPath.clear()
            check(deletedDirectory == nil && FileManager.default.fileExists(atPath: marker.path),
                  "历史路径误指向目录时不递归删除", into: &failures)
            let brokenWriter = QueueHistoryWriter(store: wrongPath, ffprobe: nil)
            brokenWriter.submit(entry)
            let writeFailure = await brokenWriter.finish()
            check(writeFailure != nil && FileManager.default.fileExists(atPath: output.path)
                  && (try? journal.load())?.completedOutputs == [output],
                  "历史写入失败不影响成品或恢复状态", into: &failures)
            let unrelated = root.appendingPathComponent("not-in-history.mov")
            var privateOptions = ProcessingOptions(outputDirectory: root)
            privateOptions.setVideoRange(.init(start: 2), for: unrelated)
            privateOptions.outputNaming.folderRoots = [root]
            let scoped = ProcessingHistoryEntry(input: input, output: output, elapsed: 1, grouped: false,
                session: .init(mode: .imageUpscale, options: privateOptions, remainingInputs: [input]))
            check(scoped.options.videoRangeSelections.isEmpty && scoped.options.outputNaming.folderRoots.isEmpty,
                  "历史只保存当前文件的专属设置", into: &failures)
            for i in 1...ProcessingHistoryStore.limit {
                try await store.append(ProcessingHistoryEntry(input: input, output: output, elapsed: Double(i),
                                                              grouped: false, session: session))
            }
            let limited = try await store.load()
            check(limited.count == ProcessingHistoryStore.limit && limited.last?.elapsedSeconds == 1
                  && limited.first?.elapsedSeconds == Double(ProcessingHistoryStore.limit),
                  "最近历史上限与逆序持久化", into: &failures)
            try await store.clear()
            check(!FileManager.default.fileExists(atPath: file.path) && FileManager.default.fileExists(atPath: output.path),
                  "清空历史不删成品", into: &failures)
        } catch {
            failures.append("历史记录测试失败，\(error.localizedDescription)")
        }
    }
}
