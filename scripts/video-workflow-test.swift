import AppKit
import AVFoundation
import JiGuangVisionCore

/// Only consent dialogs are scripted. The production delegate, window,
/// processing task, queue journal, native player and notifications are live.
@MainActor
struct VideoWorkflowDialogs: AppDialogPresenting {
    func choose(_ dialog: AppDialog) -> Int {
        dialog.buttons.firstIndex(of: "清理未完成缓存") ?? 0
    }
    func chooseItems(_ panel: AppOpenPanel) -> [URL] { [] }
    func chooseText(_ dialog: AppDialog, initialValue: String) -> String? { nil }
    func chooseSaveLocation(_ panel: AppSavePanel) -> URL? { nil }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ success: Bool, _ reason: String) throws {
    if !success { throw TestFailure(reason) }
}

@MainActor
enum VideoWorkflow {
    private static var started = false
    private static let manager = FileManager.default

    static func start(_ model: AppModel) {
        guard !started else { return }
        started = true
        Task {
            do {
                let env = ProcessInfo.processInfo.environment
                guard let path = env["JGV_UI_SMOKE_TEST_ROOT"], env["HOME"] == path, env["CFFIXED_USER_HOME"] == path,
                      let scenario = env["JGV_VIDEO_CASE"], model.settingsStore == nil,
                      env["JGV_DISABLE_UPDATES"] == "1", model.processInstanceLease.isHeld,
                      model.toolStatus.coreMLUpscaleModels != nil else { throw TestFailure("用户配置隔离或 Core ML 发现失败") }
                let root = URL(fileURLWithPath: path, isDirectory: true)
                try await wait("原生窗口") {
                    guard let window = model.queueStatusItem.mainWindow else { return false }
                    return window.isVisible && window.contentView != nil && window.frame.width >= 760
                }
                try await run(model, root: root, scenario: scenario)
                print("VIDEO_WORKFLOW_OK")
                exit(0)
            } catch {
                print("原生视频验收失败 \(error)；\(model.live.stage)；\(model.live.stageDetail)；\(model.alertMessage ?? "")")
                print(model.live.logLines.suffix(15).joined(separator: "\n"))
                model.cancel()
                await model.processingTask?.value
                model.sampleComparison.close()
                exit(1)
            }
        }
    }

    private static func wait(_ label: String, seconds: Int = 20, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !ready() {
            if ContinuousClock.now > deadline { throw TestFailure(label + "超时") }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private static func shortcut(_ key: String, code: UInt16, flags: NSEvent.ModifierFlags, model: AppModel) async throws {
        guard let window = model.queueStatusItem.mainWindow else { throw TestFailure("没有主窗口") }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await wait("主窗口焦点") { window.isKeyWindow && window.attachedSheet == nil }
        try await Task.sleep(for: .milliseconds(180))
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
        else { throw TestFailure("无法生成快捷键") }
        NSApp.sendEvent(event)
    }

    private static func configure(_ model: AppModel, input: URL, output: URL, ranges: [VideoRange]) async throws {
        model.mode = .videoUpscale
        model.selectedFiles = [input]
        model.browsingURL = input
        // A different global model/scale makes accidental bypass of the
        // per-input lock observable in both the output and history.
        model.options = ProcessingOptions(scale: 4, model: .general, outputDirectory: output, videoCodec: .h264)
        model.options.setVideoRanges(ranges, for: input)
        model.queuePresetLocks.assign(.init(name: "已锁视频", mode: .videoUpscale,
            options: .init(scale: 2, model: .anime, videoCodec: .h264)), to: [input])
        try await wait("预览原片") { model.browsingVideoDuration != nil }
    }

    private static func run(_ model: AppModel, root: URL, scenario: String) async throws {
        let output = root.appendingPathComponent("out", isDirectory: true)
        let sample = root.deletingLastPathComponent().appendingPathComponent("sample.mp4")
        let long = root.deletingLastPathComponent().appendingPathComponent("long.mp4")
        let ranges = [VideoRange(start: 0, end: 1), VideoRange(start: 1, end: 30)]
        let shortRanges = [VideoRange(start: 1, end: 3), VideoRange(start: 4, end: 6)]
        switch scenario {
        case "stopDirect":
            try await configure(model, input: long, output: output, ranges: [])
            var direct = ProcessingOptions(interpolationFactor: 2, videoCodec: .hevc10)
            direct.interpolationSettings.engine = .system
            direct.videoInputHandling.hdr = .keep
            model.queuePresetLocks.assign(.init(name: "直连补帧", mode: .videoInterpolate, options: direct), to: [long])
            let observer = DurableFileSystem.Observer { event in
                guard case .synchronize(let path, .full) = event else { return nil }
                let dir = URL(fileURLWithPath: path, isDirectory: true)
                guard dir.lastPathComponent.hasPrefix(".jgv-video-"),
                      let saved = try? VideoSegmentCheckpointStore.load(from: dir), saved.completedCount == 1,
                      saved.signature.chunkCount == 2, saved.records[0].directInterpolation == true,
                      saved.records[0].contextRelativePath == nil else { return nil }
                _exit(86)
            }
            let began = await DurableFileSystem.$observer.withValue(observer) {
                await model.beginProcessing(preservingCompletedOutputs: false)
            }
            try require(began, "未启动已有系统直连补帧")
            await model.processingTask?.value
            throw TestFailure("直连首个无上下文分段未触发退出")
        case "resumeDirect":
            await model.videoRecoveryCheck?.value
            let summary = model.videoSegmentRecoverySummary ?? ""
            try require(summary.contains("1/2 段") && summary.contains("第 2 段"), "直连进度错误 \(summary)")
            model.continueInterruptedVideo()
            try await wait("接管直连补帧") { model.isProcessing || model.interruptedSession == nil }
            await model.processingTask?.value
            let history = try await model.historyStore.load()
            try require(try model.live.logLines.contains(where: { $0.contains("接着上次的进度") })
                        && history.count == 1 && history[0].mode == .videoInterpolate && history[0].presetName == "直连补帧"
                        && model.completedOutputs == [history[0].output] && model.processingSessionStore.load() == nil
                        && manager.contentsOfDirectory(atPath: output.path).count == 1, "直连续做重算、重复提交或丢失历史")
            print("实测直连补帧无上下文图 · \(summary) · 仅处理尾段 · 一条历史")
        case "markers":
            let short = sample.deletingLastPathComponent().appendingPathComponent("short.mp4")
            model.queueStatusItem.mainWindow?.setContentSize(NSSize(width: 1180, height: 820))
            try await configure(model, input: sample, output: output, ranges: [shortRanges[0]])
            model.browsingVideoTime = 4
            try await shortcut("n", code: 45, flags: [.command, .option], model: model)
            try await wait("主窗口添加标记") { model.options.videoRanges(for: sample).count == 2 }
            let markers = model.options.videoRanges(for: sample)
            try require(markers == [shortRanges[0], .init(start: 4, end: 9)] && model.queuePresetLocks[sample] != nil,
                        "键盘添加区间后原标记、光标或单项锁错误 \(markers)")
            try require(model.commitVideoRanges(shortRanges, for: sample) &&
                        !model.commitVideoRanges([shortRanges[0], shortRanges[0]], for: sample),
                        "视频标记无法修改或重叠标记覆写了合法区间")
            try require(await model.beginProcessing(preservingCompletedOutputs: false), "带标记队列没有启动")
            try await wait("启动首个区间") { model.runningQueue?.activeInputs == [sample] }
            model.addURLs([long, short])
            model.moveQueueItem(short, .first)
            model.remove(long)
            model.selectQueueItems([short])
            model.lockQueueSelection(to: .init(name: "排队中锁定", mode: .videoUpscale,
                                                options: .init(scale: 2, model: .anime, videoCodec: .h264)))
            try require(!model.canEditQueueItem(sample) && model.runningQueue?.unstartedInputs == [short]
                        && model.runningQueue?.session.presetLocks[short]?.name == "排队中锁定",
                        "运行中增删、排序或配方锁失败")
            await model.processingTask?.value
            let history = try await model.historyStore.load().reversed()
            try require(try history.map(\.input) == [sample, sample, short]
                        && history.map(\.presetName) == ["已锁视频", "已锁视频", "排队中锁定"]
                        && history.flatMap { $0.options.videoRanges(for: $0.input) } == shortRanges
                        && model.completedOutputs.count == 3 && model.completionCounts.completed == 2
                        && model.failedItems.isEmpty && model.selectedFiles.isEmpty && model.processingSessionStore.load() == nil,
                        "运行中调整队列导致区间输出、历史或计数不一致")
            await model.reviewTask?.value
            guard let review = model.batchReview else { throw TestFailure("未生成多区间质检清单") }
            let rows = review.rows.filter { $0.input == sample.standardizedFileURL.path }
            try require(review.succeeded == 3 && rows.count == 2 && rows.compactMap { $0.videoRange?.range } == shortRanges
                        && Set(review.rows.compactMap(\.output)) == Set(model.completedOutputs.map { $0.standardizedFileURL.path }),
                        "多区间成品在质检清单里丢失或重复")
            print("实测主窗口 ⌥⌘N 新增标记、运行中追加/排序/移除/锁配方 · 2 个来源、3 个成品、3 条独立历史")
        case "samples":
            try await configure(model, input: sample, output: output, ranges: shortRanges)
            for (length, cursor, start) in [(3, 2.0, 2), (5, 11.99, 7), (10, 1.0, 1)] {
                try await trial(model, seconds: length, cursor: cursor, start: start, duration: Double(length))
            }
            var slow = ProcessingOptions(videoCodec: .h264)
            slow.interpolationSettings.engine = .system
            slow.interpolationSettings.slowMotionFactor = 2
            model.queuePresetLocks.assign(.init(name: "慢动作", mode: .videoInterpolate, options: slow), to: [sample])
            try await trial(model, seconds: 3, cursor: 1, start: 1, duration: 6, slow: 2)
            let short = sample.deletingLastPathComponent().appendingPathComponent("short.mp4")
            try await configure(model, input: short, output: output, ranges: [])
            try await trial(model, seconds: 10, cursor: 1.45, start: 0, duration: 1.5)
            model.queuePresetLocks.assign(nil, to: [short])
            model.options.scale = 2
            model.options.model = .anime
            model.options.videoContainerSettings.container = .mkv
            try await trial(model, seconds: 3, cursor: 0.5, start: 0, duration: 1.5)
            try await checkPlayerTermination(model, input: short,
                                           output: output.appendingPathComponent("short-AI-2x-试做3秒.mkv"))
            try require(try await model.historyStore.load().isEmpty, "试做污染正式历史")
            model.sampleSeconds = 5
            model.startSample()
            model.cancel()
            await model.processingTask?.value
            try require(model.live.stage == "试做已取消" && model.sampleComparison.window == nil
                        && model.completedOutputs.isEmpty && model.selectedFiles == [short], "取消试做后仍打开播放器或改动队列")
            model.isWaitingForTermination = false
            model.startSample()
            model.isWaitingForTermination = true
            try require(await model.prepareForRecoveryTermination(), "退出时无法取消试做")
            try require(try !model.isProcessing && model.processingSessionStore.load() == nil
                        && model.sampleComparison.window == nil && model.completedOutputs.isEmpty,
                        "试做退出污染续做记录或留下窗口")
        case "cancel", "quit":
            try await configure(model, input: long, output: output, ranges: ranges)
            try require(await model.beginProcessing(preservingCompletedOutputs: false), "分段任务没有启动")
            try await wait("多区间第二个成品的首段", seconds: 160) {
                !model.isProcessing || model.activeVideoSegmentSummary?.contains("已完成 1/2 段") == true
            }
            let status = model.activeVideoSegmentSummary ?? ""
            try require(status.contains("区间 2/2") && status.contains("第 2 段") && model.completedOutputs.count == 1
                        && model.runningQueue?.activeInputs == [long] && model.completionCounts.completed == 0
                        && model.live.progress < 1 && model.live.progress > 0.5, "队列进度或来源行提前结束 \(status)")
            if scenario == "quit" {
                model.isWaitingForTermination = true
                try require(await model.prepareForRecoveryTermination(), "退出前未保存视频恢复点")
            } else {
                model.cancel()
                await model.processingTask?.value
            }
            await model.videoRecoveryCheck?.value
            guard let card = model.interruptedSession else { throw TestFailure("中断后没有恢复卡片") }
            try require(card.publishedRanges(for: long).count == 1 && card.remainingInputs == [long]
                        && card.presetLocks[long]?.name == "已锁视频" && model.videoSegmentRecoverySummary?.contains("1/2 段") == true,
                        "中断边界错误 \(model.videoSegmentRecoverySummary ?? "")")
            print("实测 \(scenario) · \(status) · \(model.videoSegmentRecoverySummary ?? "")")
        case "crash", "journal", "failure", "renamed", "singleRenamed", "wholeRenamed", "lastRenamed":
            let crash = scenario == "crash"
            let chosen = crash || scenario == "wholeRenamed" ? [] :
                (scenario == "singleRenamed" ? [shortRanges[0]] : shortRanges)
            try await configure(model, input: crash ? long : sample, output: output, ranges: chosen)
            let journal = model.processingSessionStore.journalFileURL.path
            let observer = DurableFileSystem.Observer { event in
                switch event {
                case .synchronize(let path, .full) where crash:
                    let dir = URL(fileURLWithPath: path, isDirectory: true)
                    guard dir.lastPathComponent.hasPrefix(".jgv-video-"),
                          let checkpoint = try? VideoSegmentCheckpointStore.load(from: dir),
                          checkpoint.completedCount == 2 else { return nil }
                    // Exactly after the last checkpoint rename, before mux.
                    _exit(83)
                case .synchronize(let path, .full) where scenario.lowercased().hasSuffix("renamed") && path == output.path:
                    if (try? FileManager.default.contentsOfDirectory(atPath: path).filter({ $0.hasSuffix(".mp4") }).count)
                        == (scenario == "lastRenamed" ? 2 : 1) {
                        // The destination exists but no journal append has begun.
                        _exit(84)
                    }
                case .synchronize(let path, .full) where scenario == "journal" && path == journal:
                    if (try? FileManager.default.contentsOfDirectory(atPath: output.path).contains(where: { $0.hasSuffix(".mp4") })) == true {
                        return ENOSPC
                    }
                case .rename(_, let to, _) where scenario == "failure" && to.contains("区间02") && to.hasSuffix(".mp4"):
                    return ENOSPC
                default: break
                }
                return nil
            }
            let began = await DurableFileSystem.$observer.withValue(observer) {
                await model.beginProcessing(preservingCompletedOutputs: false)
            }
            try require(began, "故障测试任务没有启动")
            await model.processingTask?.value
            if crash { throw TestFailure("末段异常退出没有触发") }
            let saved = try model.processingSessionStore.load()
            try require(model.interruptedSession != nil && saved?.remainingInputs == [sample] &&
                        saved?.publishedRanges(for: sample).count == 1 && saved?.completedOutputs.count == 1,
                        "写入失败后已发布区间丢失或误标整项完成")
            try require(scenario == "journal" ? model.terminalDiagnosticFailure != nil : model.failedItems.count == 1,
                        "故障未进入预期恢复路径")
            print("实测 \(scenario) 写入失败，已发布 1 个区间，原队列保留")
        case "observe", "singleResult", "wholeResult", "lastResult":
            await model.historyRecoveryTask?.value
            let count = scenario == "lastResult" ? 2 : 1
            let history = try await model.historyStore.load()
            guard let card = model.interruptedSession else { throw TestFailure("改名后重启缺失卡片") }
            try require(history.count == count && card.completedOutputs.count == count
                        && Set(history.map(\.output)) == Set(card.completedOutputs)
                        && history.allSatisfy { $0.presetName == "已锁视频" && $0.options.scale == 2 },
                        "接管前卡片或历史漏报已完成输出 \(card.completedOutputs.count) / \(history.count)")
            if scenario == "observe" {
                try require(card.remainingInputs == [sample] && card.nextVideoRange(for: sample)?.index == 1
                            && card.presetLocks[sample]?.name == "已锁视频", "首区间改名后未正确保留原锁及下一段")
                _exit(85)
            }
            let marked = scenario == "wholeResult" ? [] : Array(shortRanges.prefix(count))
            try require(card.remainingInputs.isEmpty && card.presetLocks.isEmpty
                        && history.reversed().flatMap { $0.options.videoRanges(for: $0.input) } == marked,
                        "已完成边界重新加入原片或遗漏历史区间")
            model.restoreInterruptedSession()
            try await wait("收起全部完成的恢复卡片") { !model.isCleaningRecoveryArtifacts }
            try require(try model.processingSessionStore.load() == nil && model.interruptedSession == nil
                        && model.completedOutputs == card.completedOutputs && !model.isProcessing && model.selectedFiles.isEmpty
                        && manager.contentsOfDirectory(atPath: output.path).count == count,
                        "恢复已完成的输出时重复启动、丢失成品或遗留缓存")
            print("实测 \(scenario) 仅恢复结果 · 已完成 \(count) 个 · 独立历史 \(history.count) 条 · 不再处理")
        case "cleanup":
            try await cleanup(model)
        case "resume", "mux", "retry":
            await model.videoRecoveryCheck?.value
            let summary = model.videoSegmentRecoverySummary ?? ""
            let mux = scenario == "mux", retry = scenario == "retry"
            if mux {
                try require(summary.contains("2/2 段") && summary.contains("只需封装") && !summary.contains("第 3 段"), summary)
            } else if !retry {
                try require(summary.contains("1/2 段") && summary.contains("第 2 段"), summary)
            }
            try require(model.interruptedSession != nil && !model.isTaskConfigurationLocked, "重启未发现原始卡片")
            if scenario == "resume" { try await shortcut("r", code: 15, flags: [.command, .option], model: model) }
            else { model.continueInterruptedVideo() }
            try await wait("一键接管") { model.isProcessing || model.interruptedSession == nil }
            await model.processingTask?.value
            let log = model.live.logLines.joined(separator: "\n")
            let history = try await model.historyStore.load()
            let count = mux ? 1 : 2
            let remaining = try model.processingSessionStore.load()
            try require(remaining == nil && model.selectedFiles.isEmpty && model.failedItems.isEmpty
                        && model.completedOutputs.count == count && history.count == count
                        && history.allSatisfy { $0.presetName == "已锁视频" && $0.options.scale == 2 }
                        && Set(history.map(\.output)) == Set(model.completedOutputs), "重启接管或历史条数错误 \(history.count)")
            if !mux {
                let expected = retry ? shortRanges : ranges
                try require(history.reversed().flatMap { $0.options.videoRanges(for: $0.input) } == expected,
                            "同一来源的两个成品未分开记入历史")
            }
            if !retry { try require(log.contains("接着上次的进度"), "没有真正采用已校验分段") }
            if mux { try require(!log.contains("Core ML · 推理"), "全部分段已完成仍重复推理") }
            try require(try manager.contentsOfDirectory(atPath: output.path).count == count, "任务后有重复产物或未清理的暂存文件")
            print("实测 \(scenario) 重启接管 · \(summary) · 成品和历史各 \(count) 条，无遗留")
        default: throw TestFailure("未知场景")
        }
    }

    private static func checkPlayerTermination(_ model: AppModel, input: URL, output: URL) async throws {
        let center = NotificationCenter()
        weak var released: VideoSampleComparison?
        let plan = try VideoSamplePlan(probe: try await MediaProcessor().probe(input), cursor: 0, seconds: 3,
                                       mode: .videoUpscale, options: model.options)
        do {
            let player = VideoSampleComparison(notifications: center)
            released = player
            player.show(input: input, output: output, plan: plan, ffmpeg: model.toolStatus.ffmpeg)
            player.close()
            player.show(input: input, output: output, plan: plan, ffmpeg: model.toolStatus.ffmpeg)
            try await wait("重开试做窗口") { player.playing && player.elapsed > 0 }
            center.post(name: NSApplication.willTerminateNotification, object: NSApp)
            try require(player.window == nil && player.player.currentItem == nil && player.player.rate == 0,
                        "退出通知未停止试做播放")
        }
        try await wait("释放播放器和临时副本") {
            let names = try? manager.contentsOfDirectory(atPath: manager.temporaryDirectory.path)
            return released == nil && names?.contains(where: { $0.hasPrefix("jgv-sample-") }) == false
        }
        print("实测播放准备中关闭、重开、退出通知后释放播放器与临时副本")
    }

    private static func cleanup(_ model: AppModel) async throws {
        await model.videoRecoveryCheck?.value
        guard let session = model.interruptedSession, let input = session.remainingInputs.first,
              let output = session.completedOutputs.first,
              let root = session.workDirectories.first(where: { (try? VideoSegmentCheckpointStore.load(from: $0)) != nil }),
              let record = try VideoSegmentCheckpointStore.load(from: root).records.first else { throw TestFailure("无可清理的真实分段") }
        let file = root.appendingPathComponent(record.relativePath)
        let bytes = try Data(contentsOf: file)
        let checkpoint = VideoSegmentCheckpointStore.fileURL(in: root)
        let original = try Data(contentsOf: checkpoint)
        func cannotReuse() async throws {
            let detail = await MediaProcessor().videoRecoverySummary(for: session, tools: model.toolStatus)
            try require(detail != nil && detail?.contains("已完成 1/2 段") != true, "恢复卡片误报已损坏的分段 \(detail ?? "")")
        }
        var corrupt = bytes
        corrupt[corrupt.count / 2] ^= 0xff
        try corrupt.write(to: file)
        try await cannotReuse()
        try manager.removeItem(at: file)
        try await cannotReuse()
        try bytes.write(to: file)
        var json = try JSONSerialization.jsonObject(with: original) as? [String: Any] ?? [:]
        var records = json["records"] as? [[String: Any]] ?? []
        guard !records.isEmpty else { throw TestFailure("检查点没有分段记录") }
        records[0]["frameCount"] = 601
        json["records"] = records
        try JSONSerialization.data(withJSONObject: json).write(to: checkpoint)
        try await cannotReuse()
        try original.write(to: checkpoint)
        let oldDate = try manager.attributesOfItem(atPath: input.path)[.modificationDate] as? Date
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: input.path)
        try await cannotReuse()
        if let oldDate { try manager.setAttributes([.modificationDate: oldDate], ofItemAtPath: input.path) }
        let lock = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: root), blocking: false)
        model.requestClearVideoCaches()
        try await wait("缓存占用检查") { !model.isCleaningRecoveryArtifacts }
        try require(manager.fileExists(atPath: file.path) && model.recoveryWorkDirectoryWarning != nil, "误删正在使用的缓存")
        lock.release()
        model.alertMessage = nil
        let link = root.appendingPathComponent("cover-0.jpg")
        let hardLink = root.appendingPathComponent("final.mp4")
        let originalOutput = try Data(contentsOf: output)
        try manager.linkItem(at: output, to: hardLink)
        try await cannotReuse()
        try require(try model.processingSessionStore.clearVideoCaches(for: session) == [root]
                    && Data(contentsOf: output) == originalOutput && manager.fileExists(atPath: hardLink.path), "硬链接保护失败")
        try manager.removeItem(at: hardLink)
        try manager.createSymbolicLink(at: link, withDestinationURL: output)
        try require(try model.processingSessionStore.clearVideoCaches(for: session) == [root]
                    && manager.fileExists(atPath: output.path), "链接保护失败")
        try manager.removeItem(at: link)
        model.requestClearVideoCaches()
        try await wait("清理未完成缓存") { !model.isCleaningRecoveryArtifacts }
        try require(!manager.fileExists(atPath: root.path) && manager.fileExists(atPath: output.path)
                    && model.interruptedSession == session && model.processingSessionStore.load()?.publishedVideoRanges == session.publishedVideoRanges,
                    "清理影响已完成成品或原始队列")
        print("实测同尺寸损坏、缺段、帧数错误、素材变化、占用锁和链接均受保护，清理保留队列与已发布成品")
    }

    private static func trial(_ model: AppModel, seconds: Int, cursor: Double, start: Int, duration: Double, slow: Int = 1) async throws {
        let options = model.options, files = model.selectedFiles, locks = model.queuePresetLocks
        model.browsingVideoTime = cursor
        model.sampleSeconds = seconds
        try require(model.canStartSample, "当前锁定配方不能试做")
        if cursor == 2 {
            try await shortcut("t", code: 17, flags: [.command, .shift], model: model)
            try await wait("主窗口 ⇧⌘T 开始试做") { model.isRunningSample || model.sampleComparison.window != nil }
        } else { model.startSample() }
        await model.processingTask?.value
        let player = model.sampleComparison
        try await wait("同步播放") { player.issue != nil || (player.playing && player.elapsed > 0) }
        guard let window = player.window, window.isVisible, let item = player.player.currentItem,
              let plan = player.plan, item.status == .readyToPlay, player.issue == nil else {
            throw TestFailure("没有自动弹出可播放的原生窗口 \(player.issue ?? "")")
        }
        try require(abs(player.duration - duration) < 0.05 && plan.sourceStart == Double(start)
                    && plan.slowMotion == slow && window.identifier?.rawValue == "video.sample.comparison",
                    "试做的时间轴错误 \(plan)，播放器长 \(player.duration)")
        let generator = AVAssetImageGenerator(asset: item.asset)
        generator.videoComposition = item.videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: CMTime(value: 1, timescale: 2)).image
        let frame = start * 24 + 12 / slow
        let sides = try readBars(image)
        try require(sides == [frame, frame], "同步对比的第 0.5 秒不是原片对应帧 \(sides)，期望 \(frame)，播放时长 \(player.duration) 秒，配方 \(plan)")
        player.player.pause()
        player.seek(0.25)
        try await wait("同步跳转") { abs(player.player.currentTime().seconds - 0.25) < 0.03 }
        player.toggle()
        try await wait("恢复播放") { player.player.rate > 0 }
        window.performClose(nil)
        try require(player.window == nil && player.player.currentItem == nil && player.player.rate == 0,
                    "关闭播放器后仍持有解码对象")
        try require(try model.processingSessionStore.load() == nil && model.options == options && model.queuePresetLocks == locks
                    && model.selectedFiles == files && model.completedOutputs.isEmpty && model.runningQueue == nil
                    && model.failedItems.isEmpty, "试做改变正式队列或恢复状态")
        print("实测 \(seconds) 秒试做 · 原片 \(plan.sourceRange.displayString()) · 播放 \(duration) 秒 · 对比帧 \(sides) · 已关闭")
    }

    private static func readBars(_ image: CGImage) throws -> [Int] {
        var pixels = [UInt8](repeating: 0, count: 22 * 3)
        try pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 22, height: 3, bitsPerComponent: 8,
                                          bytesPerRow: 22, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw TestFailure("不能读取对比画面") }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: 22, height: 3))
        }
        return [22, 33].map { base in
            var value = 0
            for bit in 0..<11 where pixels[base + bit] > 125 { value |= 1 << bit }
            return value
        }
    }
}
