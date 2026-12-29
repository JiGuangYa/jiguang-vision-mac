import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runQueueProductivityTests(into failures: inout [String]) async {
        await runQueueHistoryTests(into: &failures)
        runQueueMenuTests(into: &failures)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-recipe-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let a = root.appendingPathComponent("a.png"), b = root.appendingPathComponent("b.png")
            let c = root.appendingPathComponent("c.png"), d = root.appendingPathComponent("d.png")
            let movie = root.appendingPathComponent("v.mov")
            let normal = ProcessingOptions(outputDirectory: root)
            var fast = ProcessingPreset(name: "原配方", mode: .imageUpscale, options: ProcessingOptions(model: .photoFast))
            var locks = QueuePresetLocks()
            locks.assign(fast, to: [a])
            fast.name = "相同参数"
            locks.assign(fast, to: [b])
            fast.options.scale = 3
            locks.assign(fast, to: [d])
            let files = [a, b, c, d]
            let first = locks.recipe(for: a, mode: .imageUpscale, options: normal)
            check(first.prefix(of: files, limit: 32, locks: locks, mode: .imageUpscale, options: normal) == [a, b]
                  && first.options.outputDirectory == root && locks[a]?.name == "原配方",
                  "同参数不同名称可分组，异配方截断并继承输出位置", into: &failures)
            check(try locks.recipes(for: files, mode: .imageUpscale, options: normal).count == 3,
                  "混合预设分别预检", into: &failures)
            let invalid = ProcessingOptions(scale: -1)
            check((try? locks.recipes(for: [a, b], mode: .imageUpscale, options: invalid)) != nil
                  && (try? locks.recipes(for: files, mode: .imageUpscale, options: invalid)) == nil,
                  "未使用全局配方不阻塞，实际使用非法配方则拒绝", into: &failures)
            let state = MediaQueueState(files: files, browsingURL: b, locks: locks)
            let retry = FailedRetryPlan(queue: state, failures: [.init(input: a, message: "失败")], mode: .imageUpscale)
            let retrySession = PendingProcessingSession(mode: .imageUpscale, options: normal, remainingInputs: [a],
                                                        presetLocks: locks, retryPlan: retry)
            var resumed = try JSONDecoder().decode(PendingProcessingSession.self, from: JSONEncoder().encode(retrySession))
            check(resumed.retryPlan == retry && resumed.retryPlan?.remainingQueue(after: []).locks[b] == locks[b]
                  && resumed.appendPendingInputs([b, c, d]).isEmpty && resumed.remainingInputs == [a],
                  "重试恢复保留延后素材与配方，防止重复追加", into: &failures)
            let session = PendingProcessingSession(mode: .imageUpscale, options: normal, remainingInputs: files,
                                                   presetLocks: locks)
            let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("pending.json"))
            try store.save(session)
            let queue = RunningQueue(session: session, store: store)
            try queue.assign(fast, to: [a, b])
            check(queue.claim([a, b], revision: session.queueRevision) == nil && queue.activeInputs.isEmpty,
                  "计划和认领之间的改配方使旧计划失效", into: &failures)
            try queue.move(d, to: 1)
            try queue.remove([b, c])
            _ = try queue.append([b, c])
            check(try store.load() == queue.session && queue.session.presetLocks[b] == nil
                  && queue.unstartedInputs == [a, d, b, c] && queue.session.presetLocks[a]?.options.scale == 3,
                  "锁定、重排、多选移除和重新入队可恢复，不复用旧锁", into: &failures)
            check(queue.claim([a], revision: queue.session.queueRevision) == [a]
                  && (try? queue.assign(nil, to: [a, d])) == nil && (try? queue.remove([d, a])) == nil
                  && queue.session.presetLocks[d] != nil && queue.isEditable(d),
                  "活动项不可重置或删除，多选变更不部分生效", into: &failures)
            try queue.record(.completed(input: a, output: root.appendingPathComponent("done.png")))
            try store.save(queue.session)
            let saved = try store.load()
            check(saved?.remainingInputs == [d, b, c] && saved?.presetLocks[a] == nil && saved?.presetLocks[d] == locks[d],
                  "合并日志保留未完成的锁，不复活已提交项", into: &failures)
            try store.clear()
            check((try? queue.assign(nil, to: [d])) == nil && queue.session.presetLocks[d] == locks[d],
                  "日志写失败不发布配方变更", into: &failures)

            var parked = ParkedMediaQueues()
            let parkedCount = parked.park([movie, movie, a], fromFolder: true, whileProcessing: .imageUpscale)
            _ = parked.park([movie], fromFolder: false, whileProcessing: .imageUpscale)
            let videos = parked.swap(outgoing: state, from: .imageUpscale)
            let restored = parked.swap(outgoing: videos, from: .videoUpscale)
            check(parkedCount == 1 && videos.files == [movie] && videos.folderDiscoveredInputPaths.isEmpty && restored == state,
                  "混合分流去重，显式添加提升来源，切回保留锁", into: &failures)

            let legacy = try JSONDecoder().decode(SavedAppSettings.self, from: Data(#"{"mode":"imageUpscale","options":{}}"#.utf8))
            check(!legacy.showsMenuBarProgress && !legacy.energySaving, "旧设置默认不显示菜单项、不改变性能", into: &failures)
            let prefs = SavedAppSettings(mode: .imageUpscale, options: normal, showsMenuBarProgress: true, energySaving: true)
            check(try JSONDecoder().decode(SavedAppSettings.self, from: JSONEncoder().encode(prefs)) == prefs,
                  "菜单栏和节能开关往返", into: &failures)
            let backend = InMemorySettingsBackend()
            let settings = AppSettingsStore(backend: backend, key: "test", legacyKey: nil)
            settings.save(prefs)
            check(AppSettingsStore(backend: backend, key: "test", legacyKey: nil).load() == prefs,
                  "低打扰和菜单栏开关写入隔离设置库并跨实例恢复", into: &failures)
            let policy = QueueExecutionPolicy.energySaving
            let limit = await policy.run { await Task { QueueExecutionPolicy.current.concurrency(8) }.value }
            check(limit == 1 && policy.priority == .utility && QueueExecutionPolicy.current.concurrency(8) == 8,
                  "低打扰优先级与并发限制只在本批生效", into: &failures)
        } catch {
            failures.append("队列生产力测试失败，\(error.localizedDescription)")
        }
    }
}
