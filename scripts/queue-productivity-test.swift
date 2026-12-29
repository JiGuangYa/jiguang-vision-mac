import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

/// Only the file panel and modal choices need scripted responses. The
/// application, menus, key events, status item and processors are real.
@MainActor
final class QueueFixtureDialogs: AppDialogPresenting {
    static let shared = QueueFixtureDialogs()
    var picked: [URL] = []
    var conflicts = 0
    var pickCount = 0
    var onConflict: (() -> Void)?
    var conflictChoice = 1
    var presetTypes: [String] = []
    func choose(_ dialog: AppDialog) -> Int {
        if dialog.buttons.contains("保留两份") {
            conflicts += 1
            onConflict?()
            return conflictChoice
        }
        return 0
    }
    func chooseItems(_ panel: AppOpenPanel) -> [URL] {
        pickCount += 1
        if panel.title == "导入预设" { presetTypes = panel.allowedContentTypes.compactMap(\.preferredFilenameExtension) }
        return picked
    }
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
    private var policyObserved = 0
    private var priorityObserved = 0
    private var utilityQoS = 0
    private var terminal: [URL] = []

    func record(_ update: ProgressUpdate, queue: RunningQueue, policy: QueueExecutionPolicy) {
        lock.withLock {
            maximum = max(maximum, queue.activeInputs.count)
            if update.kind == .completedFile, let input = update.input {
                if QueueExecutionPolicy.current == policy { policyObserved += 1 }
                if Task.currentPriority == policy.priority { priorityObserved += 1 }
                if qos_class_self() == QOS_CLASS_UTILITY { utilityQoS += 1 }
                terminal.append(input)
            }
        }
    }

    func check(limit: Int, files: [URL]) throws {
        try lock.withLock {
            try require(maximum == limit && policyObserved == files.count && priorityObserved == files.count
                        && terminal == files && (limit > 1 || utilityQoS == files.count),
                        "调度错误，并发 \(maximum)，策略 \(policyObserved)，优先级 \(priorityObserved)，低优先级线程 \(utilityQoS)，终态 \(terminal.count)")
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
                if let scenario = ProcessInfo.processInfo.environment["JGV_QUEUE_CASE"] {
                    try await testRelaunch(model, root: root, scenario: scenario)
                    print("QUEUE_RECOVERY_OK")
                    exit(0)
                }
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

    private static func testRelaunch(_ model: AppModel, root: URL, scenario: String) async throws {
        let files = ["a", "b", "c", "d"].map { root.deletingLastPathComponent().appendingPathComponent("mixed/\($0).png") }
        let store = model.processingSessionStore
        if scenario == "crash" {
            let options = ProcessingOptions(model: .photoFast, outputDirectory: root.appendingPathComponent("out"))
            let preset = ProcessingPreset(name: "重启保留", mode: .imageUpscale,
                options: .init(imageOutputFormat: .jpeg, scale: 3, model: .anime))
            var locks = QueuePresetLocks()
            locks.assign(preset, to: [files[0], files[2], files[3]])
            let plan = FailedRetryPlan(queue: .init(files: files, browsingURL: files[3], locks: locks),
                failures: files.prefix(3).map { .init(input: $0, message: "重试") }, mode: .imageUpscale)
            let session = PendingProcessingSession(mode: .imageUpscale, options: options,
                remainingInputs: Array(files.prefix(3)), presetLocks: locks, retryPlan: plan)
            try store.save(session)
            let queue = RunningQueue(session: session, store: store, onCommit: { _ in _exit(83) })
            _ = try await MediaProcessor().processQueue(queue, mode: session.mode, options: options) { _ in }
            throw QueueFixtureError("首次提交没有中断")
        }
        try require(scenario == "resume" && model.interruptedSession != nil, "重启未发现恢复记录")
        model.restoreInterruptedSession()
        await model.historyRecoveryTask?.value
        let before = try await model.historyStore.load()
        try require(before.count == 1 && before[0].input == files[0] && before[0].outputSize?.description == "384×288"
                    && before[0].presetName == "重启保留" && model.isTaskConfigurationLocked
                    && model.selectedFiles == [files[1], files[2]] && model.queuePresetLocks[files[0]] == nil,
                    "重启漏补历史或复活已完成的锁")
        let frozen = model.options
        model.options.scale = 4
        model.mode = .videoInterpolate
        model.selectQueueItems([files[2]])
        model.lockQueueSelection(to: nil)
        model.remove(files[2])
        model.addURLs([files[3]])
        try require(model.options == frozen && model.mode == .imageUpscale && model.isTaskConfigurationLocked
                    && model.queuePresetLocks[files[2]]?.options.scale == 3 && model.alertMessage != nil,
                    "恢复后可越过冻结状态修改配方或队列")
        while model.alertMessage != nil { model.alertMessage = nil }
        try require(await model.beginProcessing(preservingCompletedOutputs: true), "重启后无法开始")
        await model.processingTask?.value
        let after = try await model.historyStore.load()
        try require(after.map(\.input) == [files[2], files[1], files[0]] && after.map(\.options.scale) == [3, 2, 3]
                    && model.completedOutputs.count == 3 && model.selectedFiles == [files[3]]
                    && model.queuePresetLocks[files[3]]?.name == "重启保留" && model.browsingURL == files[3]
                    && (try? store.load()) == nil, "重试接管后延后项、锁或顺序错误")
        print("通过 进程提交后立即退出，重启补写历史 1 条，冻结、续做 2 项、保留延后锁 1 项")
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
        try require(model.imageWorkloadTask == nil && model.imageUpscaleEstimate == nil
                    && model.initialProcessingEstimateSeconds == nil, "混合预设误用了全局参数的整批估时")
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
        let labels = Dictionary(uniqueKeysWithValues: model.imageResults.map { ($0.input, $0.reviewModelTitle) })
        try require(labels[photos[0]] == UpscaleModel.anime.title
                    && labels[photos[1]] == UpscaleModel.anime.title && labels[photos[2]] == UpscaleModel.photoFast.title,
                    "审片标签未采用各自实际执行的模型")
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
        try await testDynamicRecipes(root, photos: photos, preset: alternate)
        try await testCheckpointFailure(root, photos: photos, preset: alternate)
        try await testVideoModes(model, root: root)
    }

    private static func testDynamicRecipes(_ root: URL, photos: [URL], preset: ProcessingPreset) async throws {
        let model = AppModel(dialogs: QueueFixtureDialogs.shared)
        let destination = root.appendingPathComponent("live")
        model.options = .init(model: .photoFast, outputDirectory: destination)
        model.addURLs(Array(photos.prefix(3)))
        let initial = model.selectedFiles
        model.moveQueueItems(from: [12], to: 0)
        model.moveQueueItems(from: [0], to: 9)
        try require(model.selectedFiles == initial, "过期拖拽位置改变队列")
        model.energySaving = true
        try require(await model.beginProcessing(preservingCompletedOutputs: false), "无法开始运行时改配方测试")
        model.togglePause()
        model.energySaving = false
        try await Task.sleep(for: .milliseconds(400))
        try require(model.runningQueue?.unstartedInputs == initial && model.activeQueuePolicy == .energySaving,
                    "暂停时提前认领素材，或设置变动影响了本批")
        let square = ProcessingPreset(name: "居中正方形", mode: .imageUpscale,
            options: .init(imageOutputSizing: .display(.init(width: 192, height: 192, name: "方形"), .fill), model: .anime))
        let wide = ProcessingPreset(name: "指定宽度", mode: .imageUpscale,
            options: .init(imageOutputSizing: .width(160), model: .photoFast))
        model.selectQueueItems([photos[2]])
        model.lockQueueSelection(to: square)
        model.moveQueueItem(photos[2], .first)
        model.remove(photos[1])
        model.addURLs([photos[3]])
        model.selectQueueItems([photos[3]])
        model.lockQueueSelection(to: wide)
        model.selectQueueItems([photos[0]])
        model.lockQueueSelection(to: preset)
        let expected = [photos[2], photos[0], photos[3]]
        try require(model.selectedFiles == expected && model.runningQueue?.unstartedInputs == expected
                    && (try? model.processingSessionStore.load())?.remainingInputs == expected, "三份运行时队列顺序不一致")
        model.togglePause()
        await model.processingTask?.value
        let results = model.imageResults
        let records = try await model.historyStore.load()
        try require(results.map(\.input) == expected && results.map(\.dimensions) == ["192×192", "384×288", "160×120"]
                    && results[0].sourceRegion == CGRect(x: 0.125, y: 0, width: 0.75, height: 1)
                    && results[1].sourceRegion == CGRect(x: 0, y: 0, width: 1, height: 1)
                    && results[2].sizing == .width(160) && model.selectedImageResult?.id == results[0].id
                    && records.prefix(3).map(\.input) == expected.reversed()
                    && records.prefix(3).map(\.presetName) == [wide.name, preset.name, square.name],
                    "运行时预设混排、首条尺寸或裁切映射错误，\(results.map(\.dimensions))")
        print("通过 运行中换配方并重排、增删，实际 c 192×192 裁切 x=0.125、a 384×288、d 160×120")
    }

    private static func testCheckpointFailure(_ root: URL, photos: [URL], preset: ProcessingPreset) async throws {
        let model = AppModel(dialogs: QueueFixtureDialogs.shared)
        let output = root.appendingPathComponent("repair")
        let store = model.processingSessionStore
        model.options = .init(customModelName: "不存在的自定义模型", outputDirectory: output)
        model.addURLs(Array(photos.prefix(2)))
        model.selectQueueItems(Set(model.selectedFiles))
        model.lockQueueSelection(to: preset)
        model.energySaving = true
        let observer = DurableFileSystem.Observer { event in
            let outputs = try? FileManager.default.contentsOfDirectory(atPath: output.path)
            guard outputs?.contains(where: { $0.hasSuffix(".jpg") }) == true else { return nil }
            switch event {
            case .synchronize(let path, _) where path == store.journalFileURL.path: return EIO
            case .rename(_, let path, _) where path == store.fileURL.path: return EIO
            default: return nil
            }
        }
        let started = await DurableFileSystem.$observer.withValue(observer) {
            await model.beginProcessing(preservingCompletedOutputs: false)
        }
        try require(started, "全锁定配方被无关的缺失全局模型阻塞")
        model.togglePause()
        model.addURLs([photos[3]])
        model.selectQueueItems([photos[1]])
        model.lockQueueSelection(to: nil)
        try require(model.selectedFiles == Array(photos.prefix(2)) && model.queuePresetLocks[photos[1]] != nil
                    && model.alertMessage != nil && (try? store.load())?.queueRevision == 0, "运行中追加或解锁没有重新预检")
        while model.alertMessage != nil { model.alertMessage = nil }
        model.togglePause()
        await model.processingTask?.value
        let canQuit = await model.prepareForRecoveryTermination()
        try require(!canQuit && model.canRetryContinuationSave && model.completedOutputs.count == 1
                    && model.activeProcessingSession?.remainingInputs == [photos[1]] && !model.canStart,
                    "写入失败时允许退出、重跑或继续处理，\(model.live.stage)，\(model.alertMessage ?? "")")
        model.retryContinuationSave()
        try await wait("重新保存续跑点") { !model.isCleaningRecoveryArtifacts }
        let saved = try store.load()
        try require(model.isTaskConfigurationLocked && model.canStart && saved?.remainingInputs == [photos[1]]
                    && saved?.presetLocks[photos[1]]?.name == preset.name && saved?.presetLocks[photos[0]] == nil,
                    "修复续跑点后已提交项重现或剩余锁丢失")
        await model.dismissInterruptedSession()
        try require((try? store.load()) == nil && model.completedOutputs.count == 1
                    && FileManager.default.fileExists(atPath: model.completedOutputs[0].path), "放弃续做错误清理成品")
        print("通过 运行时追加或解锁复检，提交后日志与快照写失败阻止退出，重试保存跳过已提交项")
    }

    private static func testVideoModes(_ model: AppModel, root: URL) async throws {
        model.mode = .videoUpscale
        model.options = .init(model: .anime, outputDirectory: root.appendingPathComponent("modes"), videoCodec: .h264)
        let files = (0..<3).map { root.appendingPathComponent("extra/part\($0).mp4") }
        let modes: [TaskMode] = [.videoInterpolate, .videoUpscale, .videoEnhance]
        model.addURLs(files)
        for index in [0, 2] {
            var options = model.options
            options.interpolationSettings.engine = SystemInterpolationEngineAvailability.isSupported ? .system : .rife
            model.selectQueueItems([files[index]])
            model.lockQueueSelection(to: .init(name: modes[index].title, mode: modes[index], options: options))
        }
        model.showsMenuBarProgress = true
        try require(await model.beginProcessing(preservingCompletedOutputs: false), "视频混合模式启动失败")
        try await wait("视频菜单栏显示具体剩余时间", timeout: 100) {
            model.queueStatusItem.item?.menu?.items.contains { $0.title.hasPrefix("预计剩余 ") } == true || !model.isProcessing
        }
        guard let before = model.queueStatusItem.item?.menu?.items.first(where: { $0.title.hasPrefix("预计剩余 ") })?.title else {
            throw QueueFixtureError("视频进行时没有可读 ETA，\(model.live.stage)，\(model.failedItems)")
        }
        try pressStatus("pause", model: model)
        let paused = model.live.timing?.elapsed
        try await Task.sleep(for: .milliseconds(1200))
        try require(model.isPaused && model.processor.isPaused && paused == model.live.timing?.elapsed
                    && model.live.stage == "已暂停", "菜单栏暂停后计时继续前进")
        try pressStatus("pause", model: model)
        await model.processingTask?.value
        let records = Array(try await model.historyStore.load().prefix(3).reversed())
        try require(model.failedItems.isEmpty && records.map(\.input) == files && records.map(\.mode) == modes
                    && records.map { $0.outputSize?.description } == ["96×64", "192×128", "192×128"]
                    && model.queueStatusItem.item == nil, "同队列不同任务模式混用，\(model.failedItems)")
        print("通过 视频混排 补帧/超分/超分并补帧，菜单栏 \(before)，暂停 1.2 秒计时冻结")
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
        let digest = String(repeating: "1", count: 64)
        let selection = ImageProtectionSelection(input: photos[0], sourceSHA256: digest,
            rectangles: [.init(x: 0, y: 0, width: 0.5, height: 0.5)])
        let full = (0..<128).map { index in
            ImageProtectionSelection(input: root.appendingPathComponent("saved-\(index).png"),
                                     sourceSHA256: digest, rectangles: selection.rectangles)
        }
        model.options.imageProtectionSelections = full
        let prior = ProcessingHistoryEntry(input: photos[0], output: photos[1], elapsed: 1, grouped: false,
            session: .init(mode: .imageUpscale, options: .init(imageProtectionSelections: [selection]),
                           remainingInputs: [photos[0]]))
        model.reuseHistory(prior)
        try require(model.alertMessage != nil && model.options.imageProtectionSelections == full,
                    "复用历史超出选区上限或删除了其他素材的保护框")
        model.alertMessage = nil
        model.options.imageProtectionSelections = []
        let url = root.appendingPathComponent("portable.jgvpreset")
        var personal = preset
        personal.options.outputDirectory = root
        personal.options.outputNaming.folderRoots = [mixed]
        personal.options.setVideoRange(.init(start: 0.5), for: video)
        try model.presetStore.export(personal, to: url)
        let raw = try String(contentsOf: url, encoding: .utf8)
        try require(!raw.contains("video.mp4") && !raw.contains("outputNaming") && !raw.contains(root.lastPathComponent),
                    "独立预设泄露私人路径")
        let dialogs = QueueFixtureDialogs.shared
        dialogs.picked = [url]
        model.importPreset()
        try require(Set(dialogs.presetTypes).isSuperset(of: ["jgvpreset", "json"]), "预设文件面板无法同时选取两种扩展名")
        let original = try Data(contentsOf: model.presetStore.fileURL)
        dialogs.conflictChoice = 0
        model.openExternalURLs([url])
        try require((try? Data(contentsOf: model.presetStore.fileURL)) == original, "取消同名导入改写了库")
        dialogs.conflictChoice = 1
        dialogs.onConflict = { try? Data("替换后的无效文件".utf8).write(to: url) }
        model.openExternalURLs([url])
        dialogs.onConflict = nil
        try require(dialogs.conflicts == 2 && model.presetStore.preset(named: "三倍照片（2）")?.options.scale == 3
                    && model.presetStore.preset(named: preset.name)?.id != preset.id, "同名冲突没有保留最初确认的快照")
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
            // Both modes are called from the same high-priority task. Only
            // the production queue is responsible for lowering its priority.
            let report = try await Task.detached(priority: .userInitiated) {
                try await MediaProcessor().processQueue(queue, mode: .imageUpscale, options: options,
                    policy: policy, recoveryCheckpointHandler: { try queue.record($0) }) {
                    observed.record($0, queue: queue, policy: policy)
                }
            }.value
            try require(report.succeededCount == 3 && queue.session.remainingInputs.isEmpty && queue.activeInputs.isEmpty,
                        "调度队列失败，\(report.failures)")
            try observed.check(limit: normal ? 2 : 1, files: inputs)
            try require(try store.load()?.remainingInputs.isEmpty == true, "已完成任务未清理恢复状态")
            print("通过 \(normal ? "标准" : "节能") 调度，最大同时认领 \(normal ? 2 : 1)，完成任务优先级 \(policy.priority)\(normal ? "" : "，实测线程 QoS utility")")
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
        let picks = QueueFixtureDialogs.shared.pickCount
        NSApp.sendEvent(event("o", 31, in: window, flags: .command))
        try await Task.sleep(for: .milliseconds(90))
        try require(!model.showsImageResults && (field.currentEditor()?.string ?? field.stringValue) == " ",
                    "空格被从文本编辑器截走")
        try require(picks == QueueFixtureDialogs.shared.pickCount, "编辑文本时误开文件面板")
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
        try await wait("菜单栏打开主窗口") { window.isVisible && window.isKeyWindow }
        try await Task.sleep(for: .milliseconds(300))
        try require(model.processor.isPaused && model.runningQueue?.unstartedInputs == expected
                    && model.completedOutputs.isEmpty, "打开窗口时暂停失效")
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
