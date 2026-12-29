import AppKit
import Foundation
import JiGuangVisionCore

/// Only the file panel and modal choices need scripted responses. The
/// application, menus, key events, status item and processors are real.
@MainActor
final class QueueFixtureDialogs: AppDialogPresenting {
    static let shared = QueueFixtureDialogs()
    var picked: [URL] = []
    var conflicts = 0
    func choose(_ dialog: AppDialog) -> Int {
        if dialog.buttons.contains("保留两份") { conflicts += 1; return 1 }
        return 0
    }
    func chooseItems(_ panel: AppOpenPanel) -> [URL] { picked }
    func chooseText(_ dialog: AppDialog, initialValue: String) -> String? { nil }
    func chooseSaveLocation(_ panel: AppSavePanel) -> URL? { nil }
}

private struct QueueFixtureError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ success: Bool, _ detail: @autoclosure () -> String) throws {
    if !success { throw QueueFixtureError(detail()) }
}

private final class QueueObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var maximum = 0
    private var policyObserved = false
    private var priorityObserved = false
    private var terminal: [URL] = []

    func record(_ update: ProgressUpdate, queue: RunningQueue, policy: QueueExecutionPolicy) {
        lock.withLock {
            maximum = max(maximum, queue.activeInputs.count)
            if QueueExecutionPolicy.current == policy { policyObserved = true }
            if Task.currentPriority == policy.priority { priorityObserved = true }
            if update.kind == .completedFile, let input = update.input { terminal.append(input) }
        }
    }

    func check(limit: Int, files: [URL]) throws {
        try lock.withLock {
            try require(maximum == limit && policyObserved && priorityObserved && terminal == files,
                        "调度错误，并发 \(maximum)，策略 \(policyObserved)，优先级 \(priorityObserved)，终态 \(terminal.count)")
        }
    }
}

@MainActor
enum QueueFixture {
    private static var started = false

    static func start(_ model: AppModel) {
        guard !started else { return }
        started = true
        Task {
            do {
                guard let path = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"],
                      !path.isEmpty, model.settingsStore == nil, model.processInstanceLease.isHeld else {
                    throw QueueFixtureError("未隔离用户配置")
                }
                let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
                try await run(model, root: root)
                print("QUEUE_PRODUCTIVITY_OK")
                exit(0)
            } catch {
                print("原生验收失败，\(error)；\(model.live.stage)，\(model.live.stageDetail)，\(model.alertMessage ?? "")")
                for line in model.live.logLines.suffix(8) { print(line) }
                model.cancel()
                await model.processingTask?.value
                exit(1)
            }
        }
    }

    private static func wait(_ message: String, timeout: Double = 15, _ predicate: () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < end { try await Task.sleep(for: .milliseconds(15)) }
        try require(predicate(), "超时，\(message)")
    }

    private static func event(_ char: String, _ key: UInt16, in window: NSWindow,
                              flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: char, charactersIgnoringModifiers: char,
                         isARepeat: false, keyCode: key)!
    }

    private static func command(_ char: String, _ key: UInt16, in window: NSWindow, shift: Bool = false) async throws {
        try await Task.sleep(for: .milliseconds(150))
        let command = event(char, key, in: window, flags: shift ? [.command, .shift] : .command)
        try require(window.isKeyWindow && window.attachedSheet == nil, "主窗口不能接收快捷键 \(key)")
        NSApp.sendEvent(command)
    }

    private static func pressStatus(_ id: String, model: AppModel) throws {
        guard let menu = model.queueStatusItem.item?.menu,
              let index = menu.items.firstIndex(where: { $0.identifier?.rawValue == "queue.status." + id }) else {
            throw QueueFixtureError("菜单栏缺少 \(id)")
        }
        menu.performActionForItem(at: index)
    }

    private static func run(_ model: AppModel, root: URL) async throws {
        NSApp.activate(ignoringOtherApps: true)
        try await wait("主窗口未连接") { model.queueStatusItem.mainWindow != nil }
        guard let window = model.queueStatusItem.mainWindow else { throw QueueFixtureError("无主窗口") }
        window.makeKeyAndOrderFront(nil)
        try await wait("主窗口未获取焦点") { window.isKeyWindow }
        let mixed = root.appendingPathComponent("mixed", isDirectory: true)
        let photos = ["a", "b", "c", "d", "e"].map { mixed.appendingPathComponent("\($0).png") }
        let video = mixed.appendingPathComponent("video.mp4")
        let bad = root.appendingPathComponent("broken.png"), reset = root.appendingPathComponent("reset.png")
        let alternate = ProcessingPreset(name: "三倍照片", mode: .imageUpscale,
            options: .init(imageOutputFormat: .jpeg, scale: 3, model: .anime))
        let base = ProcessingOptions(scale: 2, model: .photoFast, outputDirectory: root.appendingPathComponent("outputs"))
        try await testIntakeAndPresets(root, mixed: mixed, photos: photos, video: video, preset: alternate)
        try await testPolicies(root, inputs: Array(photos.prefix(3)), preset: alternate)
        let dialogs = QueueFixtureDialogs.shared
        dialogs.picked = photos + [bad, reset]
        try await command("o", 31, in: window)
        try await wait("⌘O 添加文件") { model.selectedFiles == dialogs.picked }
        model.options = base
        model.selectQueueItems(Set(photos.suffix(2)))
        model.removeQueueItems(model.selectedQueueItems)
        try require(model.selectedFiles == Array(photos.prefix(3)) + [bad, reset], "多选移除改变其他行")
        model.selectQueueItems([photos[0], photos[1], bad, reset])
        model.lockQueueSelection(to: alternate)
        model.options.scale = 99
        try require(!model.canStart, "无效的未锁定项未阻止开始")
        model.selectQueueItems([photos[2]])
        model.lockQueueSelection(to: alternate)
        try require(model.canStart, "所有项锁定时错误校验未使用的全局参数")
        model.options = base
        model.lockQueueSelection(to: nil)
        try require(model.queuePresetLocks[photos[2]] == nil && model.queuePresetLocks[bad] != nil, "解锁越界")
        try require(model.canStart, "开始按钮无效，\(model.queuePreflightIssue(inputs: model.selectedFiles) ?? "状态异常")")
        try await command("\r", 36, in: window)
        try await wait("⌘↩ 启动") { model.isProcessing || !model.failedItems.isEmpty }
        await model.processingTask?.value
        try require(model.completedOutputs.count == 3 && model.failedItems.map(\.input) == [bad, reset]
                    && model.selectedFiles == [bad, reset], "混合队列成功或失败状态不符，\(model.failedItems)")
        let records = try await model.historyStore.load()
        let images = Dictionary(uniqueKeysWithValues: records.map { ($0.input, $0) })
        try require(images[photos[0]]?.outputSize?.description == "384×288"
                    && images[photos[1]]?.output.pathExtension == "jpg" && images[photos[0]]?.grouped == true
                    && images[photos[2]]?.outputSize?.description == "256×192" && images[photos[2]]?.options.model == .photoFast
                    && images[photos[2]]?.output.pathExtension == "png" && records.count == 3,
                    "混合输出或历史配方不符，\(records.map { $0.output.lastPathComponent })")
        model.selectQueueItems([reset])
        model.resetQueueSelection()
        try require(model.failedItems.map(\.input) == [bad] && model.queuePresetLocks[reset] != nil, "重置失败状态丢失配方")
        try Data(contentsOf: photos[2]).write(to: bad, options: .atomic)
        try await command("R", 15, in: window, shift: true)
        try await wait("⌘⇧R 重试") { model.isProcessing || model.completedOutputs.count > 3 }
        await model.processingTask?.value
        let retried = try await model.historyStore.load()
        try require(model.failedItems.isEmpty && model.selectedFiles == [reset] && model.queuePresetLocks[reset] != nil
                    && retried.count == 4 && retried.first?.input == bad && retried.first?.options.scale == 3,
                    "重试重复处理或遗失延后素材")
        print("通过 ⌘O / ⌘↩ / ⌘⇧R，真实 3 成功 + 2 失败，多选、重置、仅重试 1 项")
        model.remove(reset)
        try await testSpace(model, window: window)
        try await testRecovery(model, window: window, photos: photos, preset: alternate)
        model.mode = .videoUpscale
        model.addURLs([video])
        model.options = ProcessingOptions(scale: 2, model: .anime, outputDirectory: base.outputDirectory, videoCodec: .h264)
        try require(await model.beginProcessing(preservingCompletedOutputs: false), "无法启动视频")
        await model.processingTask?.value
        let restored = try await ProcessingHistoryStore(fileURL: model.historyStore.fileURL).load()
        try require(restored.first?.input == video && restored.first?.inputSize?.description == "96×64"
                    && restored.first?.outputSize?.description == "192×128", "视频输入输出尺寸或历史错误")
        // The same source was later rerun using the global 2× recipe.
        // Reopen the exact earlier result, not the newest job for that URL.
        let sourceHistory = restored.filter { $0.input == photos[0] }
        try require(sourceHistory.count == 2 && sourceHistory.first?.options.scale == 2
                    && sourceHistory.first?.output.pathExtension == "png", "同源重跑未保留各自的历史")
        guard let originalID = images[photos[0]]?.id,
              let old = sourceHistory.first(where: { $0.id == originalID }) else {
            throw QueueFixtureError("首次处理的历史标识丢失")
        }
        model.reuseHistory(sourceHistory[0])
        try require(model.options.scale == 2 && model.options.imageOutputFormat == .png
                    && model.options.model == .photoFast, "历史未恢复后一次处理的参数")
        model.reuseHistory(old)
        try require(model.mode == .imageUpscale && model.options.scale == 3 && model.options.imageOutputFormat == .jpeg
                    && model.options.model == .anime && model.options.outputDirectory == base.outputDirectory,
                    "历史未恢复当时的处理配方")
        print("通过 视频真实尺寸与跨任务历史复用")
    }

    private static func testIntakeAndPresets(_ root: URL, mixed: URL, photos: [URL], video: URL,
                                              preset: ProcessingPreset) async throws {
        let model = AppModel(dialogs: QueueFixtureDialogs.shared)
        model.openExternalURLs([mixed])
        await model.fileScanTask?.value
        try require(model.selectedFiles == photos && model.parkedQueues.files == [video]
                    && model.alertMessage?.contains("视频队列") == true, "混合文件夹分流或提示失败")
        model.alertMessage = nil
        model.selectQueueItems([photos[1]])
        model.lockQueueSelection(to: preset)
        model.mode = .videoUpscale
        try require(model.selectedFiles == [video] && model.queuePresetLocks.isEmpty, "切换后配方串用")
        model.mode = .imageUpscale
        try require(model.queuePresetLocks[photos[1]]?.options == preset.options, "切回丢失锁定配方")
        let url = root.appendingPathComponent("portable.jgvpreset")
        var personal = preset
        personal.options.outputDirectory = root
        personal.options.outputNaming.folderRoots = [mixed]
        personal.options.setVideoRange(.init(start: 0.5), for: video)
        try model.presetStore.export(personal, to: url)
        let raw = try String(contentsOf: url, encoding: .utf8)
        try require(!raw.contains("video.mp4") && !raw.contains("outputNaming") && !raw.contains(root.lastPathComponent),
                    "独立预设泄露私人路径")
        model.openExternalURLs([url])
        model.openExternalURLs([url])
        try require(QueueFixtureDialogs.shared.conflicts == 1 && model.presetStore.preset(named: "三倍照片（2）") != nil
                    && model.presetStore.preset(named: preset.name)?.id != preset.id, "同名冲突没有安全保留两份")
        let before = try Data(contentsOf: model.presetStore.fileURL)
        for invalid in [raw.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":-1"),
                        raw.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3,\"scale\":3"),
                        raw.replacingOccurrences(of: "\"kind\":\"scale\"", with: "\"kind\":\"bad\"")] {
            try Data(invalid.utf8).write(to: url)
            model.importPreset(from: url)
            try require(model.alertMessage != nil && (try? Data(contentsOf: model.presetStore.fileURL)) == before,
                        "导入无效预设改写了库")
            model.alertMessage = nil
        }
        try Data(raw.utf8).write(to: url)
        print("通过 混合目录 5 图 + 1 视频，跳过输出目录，安全导入与重名保留")
    }

    private static func testPolicies(_ root: URL, inputs: [URL], preset: ProcessingPreset) async throws {
        for policy: QueueExecutionPolicy in [.standard, .energySaving] {
            var locks = QueuePresetLocks()
            locks.assign(preset, to: [inputs[0], inputs[1]])
            let normal = policy == .standard
            let folder = root.appendingPathComponent(normal ? "normal" : "quiet")
            let options = ProcessingOptions(model: .photoFast, outputDirectory: folder)
            let session = PendingProcessingSession(mode: .imageUpscale, options: options, remainingInputs: inputs, presetLocks: locks)
            let store = ProcessingSessionStore(fileURL: folder.appendingPathComponent("pending.json"))
            try store.save(session)
            let queue = RunningQueue(session: session, store: store)
            let observed = QueueObservation()
            // Avoid boosting the utility task's priority by awaiting its value.
            let report: BatchProcessingReport = try await withCheckedThrowingContinuation { continuation in
                Task.detached(priority: policy.priority) {
                    do {
                        let report = try await MediaProcessor().processQueue(queue, mode: .imageUpscale, options: options,
                            policy: policy, recoveryCheckpointHandler: { try queue.record($0) }) {
                            observed.record($0, queue: queue, policy: policy)
                        }
                        continuation.resume(returning: report)
                    } catch { continuation.resume(throwing: error) }
                }
            }
            try require(report.succeededCount == 3 && queue.session.remainingInputs.isEmpty && queue.activeInputs.isEmpty,
                        "调度队列失败，\(report.failures)")
            try observed.check(limit: normal ? 2 : 1, files: inputs)
            try require(try store.load()?.remainingInputs.isEmpty == true, "已完成任务未清理恢复状态")
            print("通过 \(normal ? "标准" : "节能") 调度，最大同时认领 \(normal ? 2 : 1)，实际任务优先级 \(policy.priority)")
        }
    }

    private static func testSpace(_ model: AppModel, window: NSWindow) async throws {
        model.showsImageResults = false
        try await Task.sleep(for: .milliseconds(150))
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 120, height: 24))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        let space = event(" ", 49, in: window)
        NSApp.sendEvent(space)
        try await Task.sleep(for: .milliseconds(90))
        try require(!model.showsImageResults && (field.currentEditor()?.string ?? field.stringValue) == " ",
                    "空格被从文本编辑器截走")
        field.removeFromSuperview()
        let other = NSWindow(contentRect: NSRect(x: 30, y: 30, width: 260, height: 160),
                             styleMask: [.titled], backing: .buffered, defer: false)
        other.makeKeyAndOrderFront(nil)
        NSApp.sendEvent(event(" ", 49, in: other))
        try require(!model.showsImageResults, "其他窗口误触发空格")
        other.orderOut(nil)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(nil)
        try await wait("空格焦点") { window.isKeyWindow }
        NSApp.sendEvent(event(" ", 49, in: window))
        try await wait("空格打开对比") { model.selectedImageResult != nil }
        let prior = model.selectedImageResultID
        NSApp.sendEvent(event(" ", 49, in: window))
        try require(!model.canOpenQueueComparison && model.selectedImageResultID == prior && model.showsImageResults,
                    "已打开对比时空格重复启动")
        model.showsImageResults = false
        print("通过 空格打开对比，输入框、其他窗口与对比内空格隔离")
    }

    private static func testRecovery(_ model: AppModel, window: NSWindow, photos: [URL], preset: ProcessingPreset) async throws {
        model.energySaving = true
        model.showsMenuBarProgress = true
        model.addURLs(Array(photos.prefix(4)))
        model.selectQueueItems([photos[2], photos[3]])
        model.lockQueueSelection(to: preset)
        try require(await model.beginProcessing(preservingCompletedOutputs: false), "无法开始低打扰任务")
        try pressStatus("pause", model: model)
        try require(model.queueStatusItem.item?.button?.title.hasPrefix("暂停") == true
                    && model.queueStatusItem.item?.menu?.items.contains { $0.title == "继续任务" } == true
                    && model.queueStatusItem.item?.menu?.items.contains { $0.title.contains("剩余") } == true,
                    "状态菜单没有同步暂停或剩余时间")
        try require(model.isPaused && model.processor.isPaused && model.activeQueuePolicy == .energySaving,
                    "状态栏未真实暂停处理器")
        model.selectQueueItems([photos[2], photos[3]])
        model.lockQueueSelection(to: nil)
        model.selectQueueItems([photos[1], photos[2]])
        model.removeQueueItems(model.selectedQueueItems)
        model.addURLs([photos[4]])
        model.selectQueueItems([photos[3], photos[4]])
        model.lockQueueSelection(to: preset)
        let expected = [photos[0], photos[3], photos[4]]
        let stored = try model.processingSessionStore.load()
        try require(stored?.remainingInputs == expected && stored?.presetLocks[photos[3]]?.options == preset.options
                    && stored?.presetLocks[photos[4]]?.options == preset.options, "运行中编辑未进入恢复记录")
        window.orderOut(nil)
        try pressStatus("open", model: model)
        try await wait("菜单栏打开主窗口") { window.isVisible }
        try pressStatus("hide", model: model)
        try require(model.queueStatusItem.item == nil && !model.showsMenuBarProgress, "状态项未关闭")
        model.showsMenuBarProgress = true
        try await command(".", 47, in: window)
        await model.processingTask?.value
        try require(model.isTaskConfigurationLocked && model.selectedFiles == expected && model.queueStatusItem.item == nil,
                    "⌘. 没有保留原续跑点")
        let relaunched = AppModel(dialogs: QueueFixtureDialogs.shared)
        relaunched.restoreInterruptedSession()
        try require(relaunched.isTaskConfigurationLocked && relaunched.queuePresetLocks == model.queuePresetLocks
                    && relaunched.selectedFiles == expected, "重新载入恢复记录丢失锁定配方")
        try require(await model.beginProcessing(preservingCompletedOutputs: true), "无法接管取消后的队列")
        try pressStatus("pause", model: model)
        try pressStatus("pause", model: model)
        try require(!model.isPaused && !model.processor.isPaused, "菜单栏未真正继续处理")
        await model.processingTask?.value
        let records = try await model.historyStore.load()
        try require(model.completedOutputs.count == 3 && model.failedItems.isEmpty && records.count == 7
                    && records.first(where: { $0.input == photos[4] })?.options.scale == 3
                    && model.queueStatusItem.item == nil && model.runningQueue == nil, "恢复后处理不符")
        print("通过 菜单栏暂停、继续、打开窗口、隐藏、⌘. 取消、运行中编辑及恢复 3 项")
    }
}
