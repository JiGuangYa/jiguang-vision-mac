import CryptoKit
import Darwin
import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoWorkflowTests(into failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-workflow-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try checkVideoMarkers(root, into: &failures)
            try checkRangeJournal(root, into: &failures)
            try checkVideoPublicationWindow(root, into: &failures)
            try checkLinkedVideoIdentity(root, into: &failures)
            try checkVideoCleanup(root, into: &failures)
        } catch {
            check(false, "视频工作流自检异常：\(error)", into: &failures)
        }
    }

    private static func checkLinkedVideoIdentity(_ root: URL, into failures: inout [String]) throws {
        let target = root.appendingPathComponent("actual.mov")
        let alias = root.appendingPathComponent("selected.mov")
        var data = Data(repeating: 3, count: 256 * 1024)
        try data.write(to: target)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        let selected = try VideoSegmentTaskSignature.fingerprint(of: alias)
        let actual = try VideoSegmentTaskSignature.fingerprint(of: target)
        check(selected.path == alias.path && selected.size == actual.size
              && selected.headTailSHA256 == actual.headTailSHA256 && selected.modificationTime == actual.modificationTime,
              "符号链接保留队列路径，签名核对解码器实际打开的文件", into: &failures)
        data[data.count - 1] = 4
        try data.write(to: target)
        check(try VideoSegmentTaskSignature.fingerprint(of: alias).headTailSHA256 != selected.headTailSHA256,
              "链接目标尾部变化不能复用原视频分段", into: &failures)
        let context = root.appendingPathComponent("context_00000.png")
        try data.write(to: context)
        let headTail = try VideoSegmentTaskSignature.fingerprint(of: context).headTailSHA256
        let full = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        check(VideoSegmentCheckpointStore.matchesContext(context, headTail: headTail, full: nil, check: {})
              && VideoSegmentCheckpointStore.matchesContext(context, headTail: headTail, full: full, check: {}),
              "原有 v2 和新交接图校验均可继续", into: &failures)
        data[data.count / 2] ^= 0xff
        try data.write(to: context)
        check(try VideoSegmentTaskSignature.fingerprint(of: context).headTailSHA256 == headTail
              && !VideoSegmentCheckpointStore.matchesContext(context, headTail: headTail, full: full, check: {}),
              "首尾摘要相同的补帧上下文中部损坏也拒绝续做", into: &failures)
    }

    private static func checkVideoPublicationWindow(_ parent: URL, into failures: inout [String]) throws {
        for count in 0...2 {
            let root = parent.appendingPathComponent("rename-\(count)", isDirectory: true)
            let work = root.appendingPathComponent(".jgv-video-\(UUID())", isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            let input = root.appendingPathComponent("movie.mov")
            let staged = work.appendingPathComponent("final.mp4")
            let collision = root.appendingPathComponent("result.mp4")
            let output = root.appendingPathComponent("result-2.mp4")
            let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("session.json"))
            var options = ProcessingOptions(outputDirectory: root)
            let ranges = Array([VideoRange(start: 1, end: 2), VideoRange(start: 4, end: 6)].prefix(count))
            options.setVideoRanges(ranges, for: input)
            var locks = QueuePresetLocks()
            locks.assign(.init(name: "只用这一项", mode: .videoUpscale, options: .init(scale: 3, model: .anime)), to: [input])
            let session = PendingProcessingSession(mode: .videoUpscale, options: options, remainingInputs: [input],
                                                   workDirectories: [work], presetLocks: locks)
            try store.save(session)
            let queue = RunningQueue(session: session, store: store, onCommit: { _ in })
            _ = queue.claim([input], revision: 0)
            let bytes = Data("identical bytes, distinct inodes".utf8)
            try bytes.write(to: collision)
            try bytes.write(to: staged)
            try queue.prepareVideoPublication(input: input, staged: staged, output: collision, job: nil)
            check(try store.load()?.completedOutputs == [], "同名同内容、不同文件身份不能被误认作已发布", into: &failures)
            try queue.prepareVideoPublication(input: input, staged: staged, output: output, job: nil)
            // Simulate a quit snapshot taken before rename while the worker
            // has already synced the intent. The journal is compacted here.
            try store.save(session)
            check(try store.load()?.pendingHistory.isEmpty == true, "改名前的意图不可作为已完成历史", into: &failures)
            try FileManager.default.moveItem(at: staged, to: output)
            guard case .session(let recovered) = store.loadForLaunch(), let history = recovered.pendingHistory.first else {
                throw CocoaError(.fileReadCorruptFile)
            }
            check(try recovered.completedOutputs == [output] && recovered.pendingHistory.count == 1
                  && history.output == output && history.options.scale == 3 && history.presetName == "只用这一项"
                  && history.options.videoRanges(for: input) == Array(ranges.prefix(1))
                  && recovered.remainingInputs == (count == 2 ? [input] : []) && recovered.presetLocks.isEmpty == (count != 2)
                  && store.load()?.pendingHistory.first?.id == history.id,
                  "改名后日志前退出，重启先恢复成品、历史与准确锁状态（\(count) 个标记）", into: &failures)
            try queue.record(.completed(input: input, output: output))
            check(try store.load()?.pendingHistory.map(\.id) == [history.id],
                  "发布凭据与正常完成日志使用同一历史编号", into: &failures)
        }
    }

    private static func checkVideoMarkers(_ root: URL, into failures: inout [String]) throws {
        let input = root.appendingPathComponent("private.mp4")
        var options = ProcessingOptions(model: .anime, outputDirectory: root)
        let ranges: [VideoRange] = [.init(start: 1, end: 2.5), .init(start: 2.5, end: 4), .init(start: 9)]
        options.setVideoRanges(ranges, for: input)
        let decoded = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options))
        check(decoded.videoRanges(for: input) == ranges && decoded.videoRange(for: input) == ranges[0]
              && decoded.videoRangeSelections.count == 1 && decoded.validationIssue(for: .videoUpscale) == nil,
              "多个相邻或开放区间随同一来源无损保存", into: &failures)
        let probe = MediaProbe(width: 96, height: 64, fps: 24, duration: 12, frameCount: 288,
                               audioStreamCount: 1, videoStartTime: 1.5, containerStartTime: 1)
        let windows = try ranges.compactMap { try $0.window(in: probe) }
        check(windows.map(\.firstFrame) == [24, 60, 216] && windows.map(\.frameCount) == [36, 36, 72],
              "相邻区间在帧网格上不重叠", into: &failures)
        let precise = try [VideoRange(start: 0, end: 1.0004), VideoRange(start: 1.0004, end: 2.0004)]
            .compactMap { try $0.window(in: probe) }
        check(precise.map(\.firstFrame) == [0, 25] && precise.map(\.frameCount) == [25, 24],
              "比毫秒更精确的相邻标记不回吸到前一帧", into: &failures)
        check(VideoRange(start: 1.0004, end: 2.000456).displayString() == "00:01.0004–00:02.000456",
              "标记与历史显示保留微秒级输入", into: &failures)
        let ntsc = MediaProbe(width: 96, height: 64, fps: 30_000 / 1_001.0, duration: 12.012,
                              frameCount: 360, audioStreamCount: 1)
        for seconds in VideoSamplePlan.durations {
            let plan = try VideoSamplePlan(probe: ntsc, cursor: 12, seconds: seconds, mode: .videoUpscale, options: options)
            let window = try plan.range.window(in: ntsc)
            check(window?.firstFrame == 360 - seconds * 30 && window?.frameCount == seconds * 30
                  && abs(plan.sourceDuration - Double(seconds)) <= 0.5 / ntsc.fps,
                  "29.97 帧片尾试做 \(seconds) 秒对齐实际画面，误差不超过半帧", into: &failures)
        }
        let malformed = MediaProbe(width: 96, height: 64, fps: .greatestFiniteMagnitude, duration: 15,
                                   frameCount: 0, audioStreamCount: 1, frameCountIsReported: false)
        check((try? VideoSamplePlan(probe: malformed, cursor: 1, seconds: 5, mode: .videoUpscale, options: options)) == nil,
              "异常帧率不允许溢出试做时间轴", into: &failures)
        let excessive = (0...VideoRangeSelection.maximumCount).map { VideoRange(start: Double($0), end: Double($0 + 1)) }
        for invalid in [excessive, [ranges[1], ranges[0]], [ranges[0], ranges[0]], [ranges[2], .init(start: 10)],
                        [.init(start: .nan)], [.init(start: 0, end: .infinity)], [.init(start: 2, end: 1)]] {
            var bad = options
            bad.setVideoRanges(invalid, for: input)
            check(bad.validationIssue(for: .videoUpscale) != nil, "拒绝无效、乱序、重叠或过多的区间", into: &failures)
        }
        let preset = ProcessingPreset(name: "试做配方", mode: .videoUpscale, options: options)
        let export = root.appendingPathComponent("safe.jgvpreset")
        try ProcessingPresetStore(fileURL: root.appendingPathComponent("test.json")).export(preset, to: export)
        let data = try String(contentsOf: export, encoding: .utf8)
        check(!data.contains("private.mp4") && !data.contains("additionalRanges") && !data.contains("videoRangeSelections")
              && preset.applying(to: options).videoRanges(for: input) == ranges,
              "便携预设不带私有区间或路径，应用预设保留全部标记", into: &failures)
        for seconds in VideoSamplePlan.durations {
            let plan = try VideoSamplePlan(probe: probe, cursor: 11.95, seconds: seconds, mode: .videoUpscale, options: options)
            check(plan.sourceDuration == Double(seconds) && plan.sourceStart == 12 - Double(seconds)
                  && plan.containerSeek == plan.sourceStart + 0.5, "临近片尾向前取满 \(seconds) 秒并保留音画偏移", into: &failures)
        }
        options.interpolationSettings.slowMotionFactor = 4
        let slow = try VideoSamplePlan(probe: probe, cursor: 1.011, seconds: 3, mode: .videoEnhance, options: options)
        let short = MediaProbe(width: 96, height: 64, fps: 24, duration: 0.5, frameCount: 12, audioStreamCount: 0)
        let entire = try VideoSamplePlan(probe: short, cursor: 0.4, seconds: 10, mode: .videoUpscale, options: options)
        check(slow.slowMotion == 4 && slow.sourceStart == 25.0 / 24 && entire.sourceStart == 0
              && entire.sourceDuration == 0.5 && entire.slowMotion == 1,
              "试做选择实际第一帧，短视频使用全片，慢动作由生效模式决定", into: &failures)
        check((try? VideoSamplePlan(probe: probe, cursor: 1, seconds: 7, mode: .videoUpscale, options: options)) == nil,
              "拒绝未支持的试做时长", into: &failures)
    }

    private static func checkRangeJournal(_ root: URL, into failures: inout [String]) throws {
        let input = root.appendingPathComponent("multi.mov")
        let first = root.appendingPathComponent("first.mp4")
        let last = root.appendingPathComponent("last.mp4")
        let ranges: [VideoRange] = [.init(start: 0, end: 2), .init(start: 4, end: 6)]
        var options = ProcessingOptions(scale: 2, outputDirectory: root)
        options.setVideoRanges(ranges, for: input)
        var locks = QueuePresetLocks()
        locks.assign(.init(name: "区间锁", mode: .videoUpscale, options: .init(scale: 3, model: .anime)), to: [input])
        let session = PendingProcessingSession(mode: .videoUpscale, options: options, remainingInputs: [input], presetLocks: locks)
        let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("recovery.json"))
        try store.save(session)
        let queue = RunningQueue(session: session, store: store, onCommit: { _ in })
        _ = queue.claim([input], revision: 0)
        try queue.record(.completed(input: input, output: first))
        guard let cursor = try store.load() else { throw CocoaError(.fileReadCorruptFile) }
        let position = cursor.nextVideoRange(for: input)
        let interrupted = RunningQueue(session: cursor, store: store)
        check(!interrupted.isEditable(input) && (try? interrupted.assign(nil, to: [input])) == nil,
              "部分发布后重启，不能再移除或改写单项配方", into: &failures)
        let preview = MediaProcessor().suggestedOutputURL(for: input, mode: .videoUpscale, options: options)
        check(preview.lastPathComponent.contains("区间01-00-00至00-02"), "文件名预览包含首个区间", into: &failures)
        check(cursor.hasPendingVideoProgress() && cursor.remainingInputs == [input] && cursor.presetLocks == locks && cursor.completedOutputs == [first]
              && position?.index == 1 && position?.range == ranges[1] && queue.activeInputs == [input],
              "首个成品不能释放来源队列行或单项预设锁", into: &failures)
        check(cursor.pendingHistory.first?.options.videoRanges(for: input) == [ranges[0]]
              && cursor.pendingHistory.first?.options.scale == 3, "历史精确指向单个成品的范围和配方", into: &failures)
        try store.save(cursor)
        try store.append([.completed(input: input, output: first)], to: session.identifier)
        check(try store.load() == cursor, "已发布区间重复重放不消耗下一个区间", into: &failures)
        try queue.record(.completed(input: input, output: last))
        let done = try store.load()
        check(done?.completedOutputs == [first, last] && done?.remainingInputs == [] && done?.presetLocks.isEmpty == true
              && done?.pendingHistory.last?.options.videoRanges(for: input) == [ranges[1]], "最后一个成品释放锁且两段历史独立", into: &failures)
        if let done {
            let restarted = RunningQueue(session: done, store: store)
            check(try restarted.append([input]).added.isEmpty, "重启后追加来源不能复用已完成的区间游标", into: &failures)
        }
        let update = ProgressUpdate(fraction: 0.5, stage: "", kind: .completedFile,
                                    videoRange: cursor.publishedVideoRanges.first?.position)
        check(!update.finishesInput && ProgressUpdate(fraction: 1, stage: "", kind: .completedFile, videoRange: position).finishesInput,
              "队列完成计数只在末区间推进", into: &failures)
        let staged = root.appendingPathComponent("stage.mp4")
        let output = root.appendingPathComponent("published.mp4")
        try Data("checked".utf8).write(to: staged)
        do {
            _ = try AtomicOutputCommitter.commit(stagedOutput: staged, preferredDestination: output,
                                                 beforeRename: { _ in throw POSIXError(.ENOSPC) })
            check(false, "区间发布意图写入失败必须拒绝改名", into: &failures)
        } catch {
            check(FileManager.default.fileExists(atPath: staged.path) && !FileManager.default.fileExists(atPath: output.path),
                  "发布意图写盘失败不发布成品", into: &failures)
        }
        var repaired = cursor
        do {
            _ = try AtomicOutputCommitter.commit(stagedOutput: staged, preferredDestination: output,
                afterCommit: { url in throw ProcessorError.recoveryCheckpointFailed(change: .completed(input: input, output: url), detail: "磁盘写满") })
        } catch ProcessorError.recoveryCheckpointFailed(.completed(let source, let file), _) {
            repaired.markCompleted(input: source, output: file)
        }
        try store.save(repaired)
        check(try store.load()?.remainingInputs == [] && FileManager.default.fileExists(atPath: output.path),
              "发布后日志失败用快照修复，不重新发布或删除成品", into: &failures)
    }

    private static func checkVideoCleanup(_ root: URL, into failures: inout [String]) throws {
        let manager = FileManager.default
        let input = root.appendingPathComponent("cache.mov")
        let output = root.appendingPathComponent("published.mp4")
        let owner = UUID()
        func make(_ id: UUID?) throws -> URL {
            let dir = root.appendingPathComponent(".jgv-video-\(UUID())", isDirectory: true)
            try manager.createDirectory(at: dir, withIntermediateDirectories: false)
            if let id {
                let lock = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: dir), blocking: false)
                try VideoWorkDirectory.register(dir, input: input, session: id)
                lock.release()
            }
            return dir
        }
        let mine = try make(owner), neighbour = try make(UUID()), unrelated = try make(nil)
        let link = root.appendingPathComponent(".jgv-video-\(UUID())", isDirectory: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: neighbour)
        let session = PendingProcessingSession(identifier: owner, mode: .videoUpscale, options: .init(outputDirectory: root),
            remainingInputs: [input], completedOutputs: [output], workDirectories: [mine, neighbour, unrelated, link])
        let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("cleanup.json"))
        try store.save(session)
        let lock = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: mine), blocking: false)
        check(try store.clearVideoCaches(for: session) == [mine] && manager.fileExists(atPath: mine.path),
              "缓存锁被占用时不能清理，保留重试能力", into: &failures)
        lock.release()
        let inside = mine.appendingPathComponent("segments")
        try manager.createSymbolicLink(at: inside, withDestinationURL: neighbour)
        check(try store.clearVideoCaches(for: session) == [mine] && manager.fileExists(atPath: inside.path),
              "缓存内的目录链接不会被采用或递归清理", into: &failures)
        try manager.removeItem(at: inside)
        let content = try Data(contentsOf: output)
        for name in ["final.mp4", "context_00000.png", "range-companion.mkv"] {
            let alias = mine.appendingPathComponent(name)
            try manager.linkItem(at: output, to: alias)
            check(try store.clearVideoCaches(for: session) == [mine]
                  && store.prepareSessionForResume(session, preserveVideoCheckpoints: true) == [mine]
                  && Data(contentsOf: alias) == content && Data(contentsOf: output) == content,
                  "外部成品硬链接 \(name) 不可清理或交给后续编码覆盖", into: &failures)
            try manager.removeItem(at: alias)
        }
        let unknown = mine.appendingPathComponent("context_00000.png\n")
        try content.write(to: unknown)
        check(try store.clearVideoCaches(for: session) == [mine] && Data(contentsOf: unknown) == content,
              "伪装成缓存文件名的用户文件不得删除", into: &failures)
        try manager.removeItem(at: unknown)
        let unrecorded = try make(owner)
        var expanded = session
        expanded.registerWorkDirectory(unrecorded)
        let frames = mine.appendingPathComponent("chunk/source", isDirectory: true)
        try manager.createDirectory(at: frames, withIntermediateDirectories: true)
        let context = mine.appendingPathComponent("context_00000.png")
        try Data("接续画面".utf8).write(to: context)
        try manager.linkItem(at: context, to: frames.appendingPathComponent("00000000.png"))
        check(try store.prepareSessionForResume(expanded).isEmpty && manager.fileExists(atPath: unrecorded.path)
              && !manager.fileExists(atPath: mine.path),
              "只清理日志授权的目录，允许中断时留在目录内部的补帧交接硬链接", into: &failures)
        try manager.createDirectory(at: mine, withIntermediateDirectories: false)
        let recreated = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: mine), blocking: false)
        try VideoWorkDirectory.register(mine, input: input, session: owner)
        recreated.release()
        check(try store.clearVideoCaches(for: session).isEmpty && !manager.fileExists(atPath: mine.path)
              && [output, neighbour, unrelated, link].allSatisfy { manager.fileExists(atPath: $0.path) }
              && store.load() == session, "仅移除本任务未完成缓存，保留成品、队列、其他任务和用户目录", into: &failures)
        let finished = VideoSegmentProgress(completed: 3, total: 3)
        check(finished.current == nil && finished.summary.contains("封装") && !finished.summary.contains("第 4 段")
              && VideoSegmentProgress(completed: 1, total: 3).summary.contains("第 2 段"), "续做卡片准确区分下一段与仅待封装", into: &failures)
    }
}
