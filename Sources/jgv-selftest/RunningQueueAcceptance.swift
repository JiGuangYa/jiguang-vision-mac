import Foundation
import JiGuangVisionCore

// Acceptance of editing a queue while it runs, through the production
// processor and real tools. Nothing here may be skipped:
//   JGV_ISOLATED_TOOL_DISCOVERY=1 JGV_RESOURCES_DIR=<Resources> \
//     jgv-selftest --running-queue-acceptance [--throughput]
private struct Problem: Error, CustomStringConvertible {
    let description: String
    init(_ text: String) { description = text }
}

private func need(_ condition: Bool, _ text: @autoclosure () -> String) throws {
    if !condition { throw Problem(text()) }
}

/// Progress events in arrival order, plus one action run inside the callback.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [ProgressUpdate] = []
    private var problems: [String] = []
    private var fired = false

    func add(_ update: ProgressUpdate) { lock.lock(); updates.append(update); lock.unlock() }
    var all: [ProgressUpdate] { lock.lock(); defer { lock.unlock() }; return updates }
    var problem: String? { lock.lock(); defer { lock.unlock() }; return problems.first }
    var completed: [String] { all.filter { $0.kind == .completedFile }.compactMap { $0.input?.lastPathComponent } }

    func once(_ action: () throws -> Void) {
        lock.lock(); let first = !fired; fired = true; lock.unlock()
        guard first else { return }
        do { try action() } catch { lock.lock(); problems.append("\(error)"); lock.unlock() }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    var count: Int { lock.lock(); defer { lock.unlock() }; return value }
}

@MainActor
struct RunningQueueAcceptance {
    let root: URL
    let ffmpeg: URL

    static func run(throughput: Bool) async -> Int32 {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-running-queue-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        guard let ffmpeg = ToolLocator.discover().ffmpeg,
              (try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)) != nil else {
            print("失败 准备：缺少 FFmpeg 或临时目录"); return 1
        }
        let suite = RunningQueueAcceptance(root: root.resolvingSymlinksInPath(), ffmpeg: ffmpeg)
        let cases: [(String, () async throws -> Void)] = throughput ? [("throughput", suite.throughput)] : [
            ("edit-rules", suite.editRules), ("failed-save", suite.failedSave), ("videos", suite.videos),
            ("images", suite.images), ("failed-item", suite.failedItem), ("folders", suite.folders), ("second-wave", suite.secondWave), ("one-by-one", suite.oneByOne),
            ("cancel-between-files", suite.cancelBetweenFiles),
            ("pause-between-files", suite.pauseBetweenFiles), ("pause-survives-exit", suite.pauseSurvivesExit),
        ]
        var failed = 0
        for (name, body) in cases {
            do { try await body(); print("通过 \(name)") } catch { failed += 1; print("失败 \(name) · \(error)") }
        }
        print("\(cases.count - failed)/\(cases.count) 通过")
        return failed == 0 ? 0 : 1
    }

    // MARK: Fixtures

    private func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func make(_ name: String, count: Int, video: Bool) async throws -> [URL] {
        let folder = try directory("\(name)-in")
        var files: [URL] = []
        for index in 1...count {
            let file = folder.appendingPathComponent(String(format: "%03d.%@", index, video ? "mp4" : "png"))
            let source = "testsrc2=size=64x64:rate=10:duration=1,hue=h=\(index * 7)"
            _ = try await ProcessRunner().run(executable: ffmpeg, arguments: ["-v", "error", "-y", "-f", "lavfi", "-i", source]
                + (video ? ["-c:v", "libx264", "-pix_fmt", "yuv420p"] : ["-frames:v", "1"]) + [file.path])
            files.append(file)
        }
        return files
    }

    private func setUp(_ name: String, _ inputs: [URL], video: Bool) throws -> (RunningQueue, ProcessingOptions, TaskMode, URL, URL) {
        let output = try directory("\(name)-out")
        var options = ProcessingOptions(scale: 2, outputDirectory: output, videoCodec: .h264)
        options.model = .anime
        let mode: TaskMode = video ? .videoUpscale : .imageUpscale
        let record = root.appendingPathComponent("\(name)-recovery.json")
        let session = PendingProcessingSession(mode: mode, options: options, remainingInputs: inputs)
        let store = ProcessingSessionStore(fileURL: record)
        try store.save(session)
        return (RunningQueue(session: session, store: store), options, mode, output, record)
    }

    /// What another launch of the app would find on disk right now.
    private func onDisk(_ record: URL) throws -> [URL] { try ProcessingSessionStore(fileURL: record).load()?.remainingInputs ?? [] }

    private func outputs(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { !$0.hasPrefix(".") }.map { String($0.prefix(3)) }.sorted()
    }

    private func process(_ queue: RunningQueue, _ options: ProcessingOptions, _ mode: TaskMode, processor: MediaProcessor = MediaProcessor(),
                         counter: Counter? = nil, _ observe: @escaping @Sendable (ProgressUpdate) -> Void) async throws -> BatchProcessingReport {
        try await processor.processQueue(queue, mode: mode, options: options,
                                         recoveryCheckpointHandler: { change in
                                             counter?.increment()
                                             try queue.record(change)
                                         }, progress: observe)
    }

    // MARK: Cases

    /// Editing rules that need no media.
    private func editRules() async throws {
        let files = (1...4).map { root.appendingPathComponent("rule-\($0).mp4") }
        let (queue, _, _, _, record) = try setUp("rules", Array(files[0...2]), video: true)
        try need(queue.unstartedInputs == Array(files[0...2]) && queue.activeInputs.isEmpty, "初始状态错误")
        try queue.move(files[2], to: 0)
        try need(queue.unstartedInputs == [files[2], files[0], files[1]], "移到最前：\(queue.unstartedInputs)")
        try queue.move(files[2], to: 1)
        try need(queue.unstartedInputs == [files[0], files[2], files[1]], "下移一位：\(queue.unstartedInputs)")
        try queue.remove(files[2])
        try need(try onDisk(record) == [files[0], files[1]], "移除没有落盘")
        let again = try queue.append([files[2], files[0], files[3], files[3]])
        try need(again.added == [files[2], files[3]], "移除后应能重新加入：\(again.added)")
        try need(again.duplicates == [files[0], files[3]], "重复项应如实返回：\(again.duplicates)")
        try need(try onDisk(record) == [files[0], files[1], files[2], files[3]], "追加没有落盘")
        do { try queue.remove(root.appendingPathComponent("unknown.mp4")); throw Problem("移除不存在的项目没有报错") }
        catch RunningQueueError.notInQueue {}
    }

    /// If the recovery record cannot be written, nothing may change.
    private func failedSave() async throws {
        let files = (1...4).map { root.appendingPathComponent("save-\($0).mp4") }
        let (queue, _, _, _, record) = try setUp("save", Array(files[0...2]), video: true)
        try ProcessingSessionStore(fileURL: record).clear()
        let before = queue.session
        for (name, edit) in [("append", { _ = try queue.append([files[3]]) }), ("remove", { try queue.remove(files[1]) }),
                             ("move", { try queue.move(files[2], to: 0) })] as [(String, () throws -> Void)] {
            var threw = false
            do { try edit() } catch { threw = true }
            try need(threw && queue.unstartedInputs == Array(files[0...2]) && queue.session == before, "\(name)：写入失败后队列仍然变了")
        }
    }

    private func videos() async throws {
        let all = try await make("videos", count: 6, video: true)
        let (queue, options, mode, output, record) = try setUp("videos", Array(all[0...4]), video: true)
        let log = Recorder()
        let expectedAfterEdits = [all[0], all[4], all[1], all[3], all[5]]
        let report = try await process(queue, options, mode) { update in
            log.add(update)
            log.once {
                try need(queue.activeInputs == [all[0]], "正在处理的应只有第 1 个：\(queue.activeInputs)")
                do { try queue.remove(all[0]); throw Problem("正在处理的文件被移除了") } catch RunningQueueError.alreadyStarted {}
                do { try queue.move(all[0], to: 2); throw Problem("正在处理的文件被移动了") } catch RunningQueueError.alreadyStarted {}
                try queue.remove(all[2])
                try queue.move(all[4], to: 0)
                _ = try queue.append([all[5]])
                let saved = try ProcessingSessionStore(fileURL: record).load()?.remainingInputs ?? []
                try need(saved == expectedAfterEdits, "编辑后的恢复记录：\(saved.map(\.lastPathComponent))")
            }
        }
        if let problem = log.problem { throw Problem(problem) }
        let order = ["001.mp4", "005.mp4", "002.mp4", "004.mp4", "006.mp4"]
        try need(log.completed == order, "完成顺序：\(log.completed)")
        try need(report.completions.map(\.input.lastPathComponent) == order && report.failures.isEmpty, "报告：\(report)")
        let videoOutputs = try outputs(output)
        try need(videoOutputs == ["001", "002", "004", "005", "006"], "成品：\(videoOutputs)")
        try need(queue.isSealed && queue.unstartedInputs.isEmpty && queue.activeInputs.isEmpty, "结束后队列没有封口或没有清空")
        do { _ = try queue.append([all[2]]); throw Problem("封口后仍能追加") } catch RunningQueueError.sealed {}
        // One progress bar for the whole queue: file i of 5 stays in its fifth.
        for (index, name) in order.enumerated().dropFirst() {
            let fractions = log.all.filter { $0.kind == .stage && $0.input?.lastPathComponent == name }.map(\.fraction)
            guard let low = fractions.min(), let high = fractions.max() else { throw Problem("\(name) 没有进度") }
            try need(low >= Double(index) / 5 - 0.01 && high <= Double(index + 1) / 5 + 0.01, "第 \(index + 1) 个文件的总进度为 \(low)–\(high)")
        }
    }

    /// 40 images in one folder run as groups of at most 32: the groups that
    /// have not started must still be editable.
    private func images() async throws {
        let all = try await make("images", count: 41, video: false)
        let (queue, options, mode, output, record) = try setUp("images", Array(all[0...39]), video: false)
        let log = Recorder()
        let report = try await process(queue, options, mode) { update in
            log.add(update)
            guard update.kind == .completedFile else { return }
            log.once {
                try need(queue.activeInputs.contains(all[1]) && queue.unstartedInputs.count == 8, "第一组应为 32 张：未开始 \(queue.unstartedInputs.count)")
                do { try queue.remove(all[1]); throw Problem("已开始的图片被移除了") } catch RunningQueueError.alreadyStarted {}
                try queue.remove(all[34])
                try queue.move(all[39], to: 0)
                _ = try queue.append([all[40]])
                let saved = try ProcessingSessionStore(fileURL: record).load()?.remainingInputs ?? []
                try need(!saved.contains(all[34]) && saved.last == all[40] && !saved.contains(update.input ?? all[34]), "编辑后的恢复记录：\(saved.count) 项")
            }
        }
        if let problem = log.problem { throw Problem(problem) }
        let expected = (1...41).filter { $0 != 35 }.map { String(format: "%03d", $0) }
        let imageOutputs = try outputs(output)
        try need(imageOutputs == expected && report.failures.isEmpty, "成品：\(imageOutputs)")
        let tail = log.completed.dropFirst(32).map { $0 }
        try need(tail.first == "040.png" && tail.last == "041.png" && tail.count == 8, "第二组完成顺序：\(tail)")
    }

    /// A file that fails is reported once and never picked again.
    private func failedItem() async throws {
        for video in [true, false] {
            let all = try await make("bad-\(video)", count: 3, video: video)
            try Data("not media".utf8).write(to: all[1])
            let (queue, options, mode, output, record) = try setUp("bad-\(video)", all, video: video)
            let processor = MediaProcessor(), log = Recorder()
            let limit = Task.detached { try? await Task.sleep(for: .seconds(20)); if !Task.isCancelled { processor.cancel() } }
            defer { limit.cancel() }
            let report = try await process(queue, options, mode, processor: processor) { log.add($0) }
            try need(report.failures.map(\.input) == [all[1]] && report.completions.map(\.input) == [all[0], all[2]], "失败 \(report.failures.count) 次，完成 \(report.completions.count) 个")
            let made = try outputs(output), saved = try onDisk(record)
            try need(made == ["001", "003"] && saved == [all[1]], "成品 \(made)，恢复记录 \(saved.map(\.lastPathComponent))")
            let plain = Recorder(), folder = try directory("bad-\(video)-plain-out")
            var plainOptions = options; plainOptions.outputDirectory = folder
            _ = try await MediaProcessor().processBatch(inputs: all, mode: mode, options: plainOptions) { plain.add($0) }
            let reached = log.all.map(\.fraction).max() ?? 0, usual = plain.all.map(\.fraction).max() ?? 0
            try need(reached >= usual - 0.01, "总进度停在 \(reached)，整批处理为 \(usual)")
        }
    }

    /// Outputs beside their sources: an edit must not move a picture into
    /// another folder, and every appended picture is processed.
    private func folders() async throws {
        let first = try await make("folder-a", count: 34, video: false), second = try await make("folder-b", count: 6, video: false)
        let (queue, initial, mode, _, _) = try setUp("folders", first + second[0...2], video: false)
        var options = initial; options.outputDirectory = nil
        let log = Recorder()
        let report = try await process(queue, options, mode) { update in
            log.add(update)
            guard update.kind == .completedFile else { return }
            log.once {
                try queue.move(second[1], to: 0)
                _ = try queue.append(Array(second[3...5]))
            }
        }
        if let problem = log.problem { throw Problem(problem) }
        try need(report.completions.count == 40 && report.failures.isEmpty, "完成 \(report.completions.count)/40，失败 \(report.failures.count)")
        for item in report.completions {
            let wanted = options.outputNaming.outputDirectory(for: item.input, override: nil).resolvingSymlinksInPath().path
            let actual = item.output.deletingLastPathComponent().resolvingSymlinksInPath().path
            try need(wanted == actual && item.output.lastPathComponent.hasPrefix(String(item.input.lastPathComponent.prefix(3))), "\(item.input.path) 写到了 \(item.output.path)")
        }
    }

    /// Without any earlier edit, pictures of the second group are locked once
    /// that group runs, and later appends are still picked up.
    private func secondWave() async throws {
        let all = try await make("wave", count: 42, video: false)
        let (queue, options, mode, output, _) = try setUp("wave", Array(all[0...39]), video: false)
        let log = Recorder()
        _ = try await process(queue, options, mode) { update in
            log.add(update)
            guard update.kind == .completedFile, update.input == all[32] else { return }
            log.once {
                try need(queue.isEditable(all[39]) == false && queue.unstartedInputs.isEmpty, "第二组运行时仍可编辑 \(queue.unstartedInputs.count) 张")
                _ = try queue.append(Array(all[40...41]))
            }
        }
        if let problem = log.problem { throw Problem(problem) }
        let made = try outputs(output)
        try need(made == (1...42).map { String(format: "%03d", $0) }, "成品 \(made.count)/42")
    }

    /// Settings that process pictures one at a time follow the live queue too.
    private func oneByOne() async throws {
        let all = try await make("single", count: 5, video: false)
        let (queue, initial, mode, output, _) = try setUp("single", Array(all[0...3]), video: false)
        var options = initial; options.imageOutputSizing = .longEdge(100)
        let log = Recorder()
        let report = try await process(queue, options, mode) { update in
            log.add(update)
            log.once {
                try need(queue.activeInputs == [all[0]], "正在处理的应只有第 1 张：\(queue.activeInputs.count)")
                try queue.remove(all[2]); try queue.move(all[3], to: 0); _ = try queue.append([all[4]])
            }
        }
        if let problem = log.problem { throw Problem(problem) }
        let made = try outputs(output), order = report.completions.map { String($0.input.lastPathComponent.prefix(3)) }
        try need(made == ["001", "002", "004", "005"] && order == ["001", "004", "002", "005"], "成品 \(made)，顺序 \(order)")
    }

    private func cancelBetweenFiles() async throws {
        let all = try await make("cancel", count: 3, video: true)
        let (queue, options, mode, output, record) = try setUp("cancel", all, video: true)
        let processor = MediaProcessor(), log = Recorder()
        var threw = false
        do {
            _ = try await process(queue, options, mode, processor: processor) { update in
                log.add(update)
                if update.kind == .completedFile { log.once { processor.cancel() } }
            }
        } catch { threw = true }
        try need(threw, "在两个文件之间取消，取消请求丢失了")
        let cancelOutputs = try outputs(output)
        try need(cancelOutputs == ["001"], "取消后仍处理了：\(cancelOutputs)")
        let cancelDisk = try onDisk(record)
        try need(cancelDisk == [all[1], all[2]], "取消后的恢复记录：\(cancelDisk.map(\.lastPathComponent))")
    }

    private func pauseBetweenFiles() async throws {
        let all = try await make("pause", count: 3, video: true)
        let (queue, options, mode, output, _) = try setUp("pause", all, video: true)
        let processor = MediaProcessor(), log = Recorder(), quiet = Recorder()
        _ = try await process(queue, options, mode, processor: processor) { update in
            log.add(update)
            guard update.kind == .completedFile else { return }
            log.once {
                processor.pause()
                Task.detached {
                    try? await Task.sleep(for: .seconds(1))
                    let before = log.all.count
                    try? await Task.sleep(for: .seconds(1.5))
                    let after = log.all.count
                    quiet.once { try need(before == after && processor.isPaused, "暂停期间仍有 \(after - before) 条进度") }
                    processor.resume()
                }
            }
        }
        if let problem = quiet.problem { throw Problem(problem) }
        let pauseOutputs = try outputs(output)
        try need(pauseOutputs == ["001", "002", "003"], "继续后的成品：\(pauseOutputs)")
    }

    /// A tool that ends while paused must not lift the pause for the next one.
    private func pauseSurvivesExit() async throws {
        let pidFile = root.appendingPathComponent("first.pid"), marker = root.appendingPathComponent("second.ran")
        let runner = ProcessRunner()
        let first = Task { try? await runner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "echo $$ > '\(pidFile.path)'; sleep 30"]) }
        try await Task.sleep(for: .milliseconds(400))
        _ = runner.pause()
        guard let pid = pid_t(((try? String(contentsOf: pidFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 else {
            throw Problem("第一个工具没有启动")
        }
        kill(-pid, SIGKILL)
        _ = await first.value
        let second = Task { try await runner.run(executable: URL(fileURLWithPath: "/usr/bin/touch"), arguments: [marker.path]) }
        try await Task.sleep(for: .milliseconds(700))
        let ranEarly = FileManager.default.fileExists(atPath: marker.path)
        _ = runner.resume()
        _ = try await second.value
        try need(!ranEarly, "第一个工具退出后，暂停请求丢失，第二个工具直接运行了")
        try need(FileManager.default.fileExists(atPath: marker.path), "继续后第二个工具没有完成")
    }

    /// 100 small images must not take longer than the plain batch.
    private func throughput() async throws {
        let all = try await make("speed", count: 100, video: false)
        var plain: [Double] = [], queued: [Double] = []
        var plainWrites = 0, queuedWrites = 0
        for round in 1...3 {
            for queueFirst in [round % 2 == 0, round % 2 != 0] {
                let (queue, options, mode, _, record) = try setUp("speed-\(round)-\(queueFirst)", all, video: false)
                let start = ContinuousClock.now
                if queueFirst {
                    let counter = Counter()
                    _ = try await process(queue, options, mode, counter: counter) { _ in }
                    queuedWrites += counter.count
                } else {
                    let counter = Counter()
                    let session = queue.session
                    let store = ProcessingSessionStore(fileURL: record)
                    _ = try await MediaProcessor().processBatch(inputs: all, mode: mode, options: options,
                        recoveryCheckpointHandler: { change in
                            counter.increment()
                            try store.append([change], to: session.identifier)
                        }, progress: { _ in })
                    plainWrites += counter.count
                }
                let seconds = Double((ContinuousClock.now - start) / .milliseconds(1)) / 1000
                if queueFirst { queued.append(seconds) } else { plain.append(seconds) }
            }
        }
        print("整批 \(plain)，队列 \(queued)，检查点写入 整批=\(plainWrites) 队列=\(queuedWrites)")
        try need(queued.min()! <= plain.min()! * 1.05, "队列最快 \(queued.min()!) 秒，整批最快 \(plain.min()!) 秒")
    }
}
