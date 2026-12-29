import AppKit
import Foundation
import JiGuangVisionCore

/// Compiled only into the temporary app by automation-workflow-test.py.
/// Uses the app delegate's own connected service, actual queue and processors.
@MainActor
enum AutomationFixture {
    private static var started = false

    static func start(_ model: AppModel) {
        guard !started else { return }
        started = true
        Task {
            let service = model.watchFolder
            do {
                let environment = ProcessInfo.processInfo.environment
                guard let home = environment["JGV_UI_SMOKE_TEST_ROOT"], !home.isEmpty, model.settingsStore == nil,
                      model.processInstanceLease.isHeld, model.toolStatus.coreMLUpscaleReady
                else { throw WatchFolderIssue("验收环境没有隔离或未发现模型") }
                let root = URL(fileURLWithPath: home, isDirectory: true).standardizedFileURL
                try await wait("读取本地配置和中断认领") { !service.isLoading }
                try await exercise(model, root: root, stage: environment["AUTOMATION_STAGE"] ?? "")
                service.stop()
                print("WATCH_WORKFLOW_OK")
                exit(0)
            } catch {
                print("监视验收失败，\(error.localizedDescription)，\(service.status)，\(service.issue ?? "")")
                print("队列，\(model.live.stage)，\(model.live.stageDetail)，\(model.alertMessage ?? "")")
                for line in model.live.logLines.suffix(8) { print(line) }
                service.stop()
                model.cancel()
                await model.processingTask?.value
                exit(1)
            }
        }
    }

    private static func settingsWindow(_ model: AppModel) async throws {
        NSApp.activate(ignoringOtherApps: true)
        try await wait("连接原生窗口") { model.queueStatusItem.mainWindow != nil }
        guard let window = model.queueStatusItem.mainWindow, let menu = NSApp.mainMenu?.items.first?.submenu,
              let index = menu.items.firstIndex(where: { $0.keyEquivalent == "," })
        else { throw WatchFolderIssue("未找到应用设置菜单") }
        window.makeKeyAndOrderFront(nil)
        try await wait("主窗口获取焦点") { window.isKeyWindow }
        menu.performActionForItem(at: index)
        try await wait("打开系统设置窗口", seconds: 10) {
            NSApp.keyWindow != nil && NSApp.keyWindow !== window
        }
        guard let settings = NSApp.keyWindow else { throw WatchFolderIssue("没有设置窗口") }
        func send(_ key: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags, to target: NSWindow) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                                               context: nil, characters: text, charactersIgnoringModifiers: text,
                                               isARepeat: false, keyCode: key) else { throw WatchFolderIssue("无法构造快捷键") }
            NSApp.sendEvent(event)
        }
        try await Task.sleep(for: .milliseconds(150))
        try send(13, "w", [.control, .command], to: settings)
        try await wait("快捷键打开监视面板", seconds: 10) { settings.attachedSheet?.isKeyWindow == true }
        guard let sheet = settings.attachedSheet else { throw WatchFolderIssue("缺少监视面板") }
        try require(sheet.frame.height <= 550 && sheet.frame.width <= 620, "监视面板超出小屏可用范围")
        try await Task.sleep(for: .milliseconds(150))
        try send(53, "\u{1b}", [], to: sheet)
        try await wait("Esc 关闭监视面板", seconds: 10) { settings.attachedSheet == nil }
        settings.performClose(nil)
        window.makeKeyAndOrderFront(nil)
        try await wait("返回原生窗口") { !settings.isVisible && window.isKeyWindow }
        print("设置菜单、⌃⌘W 与 Esc 可达，面板 \(Int(sheet.frame.width))×\(Int(sheet.frame.height))")
    }

    private static func rejectEdits(_ model: AppModel, image: URL, video: URL, target: URL,
                                    preset: ProcessingPreset, output: URL) throws {
        guard let session = model.runningQueue?.session else { throw WatchFolderIssue("没有真实处理队列") }
        func expectAlert(_ note: String) throws {
            try require(model.alertMessage != nil, note + "没有反馈")
            model.alertMessage = nil
        }
        model.addURLs([image, video])
        try expectAlert("混合素材追加")
        model.openExternalURLs([video])
        try expectAlert("访达打开")
        model.addDirectory(image.deletingLastPathComponent())
        try expectAlert("文件夹追加")
        model.removeQueueItems(model.selectedFiles)
        try expectAlert("整批移除")
        model.lockQueueSelection(to: nil)
        model.applyPreset(preset)
        try expectAlert("应用预设")
        model.mode = .videoEnhance
        try expectAlert("切换模式")
        model.options.outputDirectory = image.deletingLastPathComponent()
        try expectAlert("更改输出")
        try require(model.selectedFiles == [target] && model.parkedQueues.files.isEmpty && !model.isScanningFiles &&
                    !model.canEditQueueItem(target) && model.queuePresetLocks[target]?.id == preset.id &&
                    model.runningQueue?.session.identifier == session.identifier &&
                    model.runningQueue?.session.remainingInputs == [target] &&
                    model.runningQueue?.session.options.outputDirectory == output &&
                    model.runningQueue?.session.queueRevision == session.queueRevision,
                    "监视队列被手动追加、移除、切换或预设改动污染")
    }

    private static func require(_ condition: Bool, _ detail: String) throws {
        if !condition { throw WatchFolderIssue(detail) }
    }

    private static func wait(_ detail: String, seconds: Int = 60, until ready: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !ready() {
            if .now >= limit { throw WatchFolderIssue("等待超时，\(detail)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Three independent app launches use the same support directory. A and
    /// B have identical names, bytes, sizes and modification dates.
    private static func claimCases(_ model: AppModel, stage: String, input: URL, output: URL,
                                   video: URL, movie: ProcessingPreset) async throws {
        let service = model.watchFolder
        let manager = FileManager.default
        let target = input.appendingPathComponent("同路径.mp4")
        let manualOutput = video.deletingLastPathComponent().appendingPathComponent("手动视频成品", isDirectory: true)
        let stamp = Date(timeIntervalSince1970: 1_650_000_000)
        func replace() throws {
            let next = input.appendingPathComponent("传输.tmp.mp4")
            try manager.copyItem(at: video, to: next)
            try manager.setAttributes([.modificationDate: stamp], ofItemAtPath: next.path)
            try require(rename(next.path, target.path) == 0, "同名视频替换失败")
        }
        func cancelAndHold() async throws {
            try await wait("监视视频实际认领") { model.runningQueue?.activeInputs == [target] && model.isProcessing }
            guard let id = service.run?.identifier else { throw WatchFolderIssue("实际队列缺少监视归属") }
            model.cancel()
            await model.processingTask?.value
            try require(model.interruptedSession?.identifier == id && model.selectedFiles.isEmpty &&
                        model.parkedQueues.files.isEmpty && !model.canStart, "中断时丢失会话或污染前台队列")
            await service.disable()
        }
        if stage == "claims-cancel" {
            try replace()
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: target.path)
            await service.configure(input: input, output: output, preset: movie, enabled: true)
            try await wait("不可读状态") { service.scanFailed && service.status.contains("同路径") }
            try await Task.sleep(for: .seconds(5))
            try require(!model.isProcessing && service.store.heldCount == 0, "不可读素材提前认领")
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            try await cancelAndHold()
            print("不可读跳过，权限恢复后真实认领 A 并取消，停用并退出")
            return
        }
        guard let session = model.interruptedSession, let owner = service.owner(of: session),
              owner.matches(session), !service.enabled else { throw WatchFolderIssue("停用后重启未恢复原认领归属") }
        if stage == "claims-manual" {
            await model.dismissInterruptedSession()
            model.applyPreset(movie)
            model.options.outputDirectory = manualOutput
            model.addURLs([target])
            model.lockQueueSelection(to: movie)
            try require(await model.beginProcessing(preservingCompletedOutputs: false), "忽略监视恢复后不能手动处理同一文件")
            try require(model.runningQueue?.session.identifier != owner.identifier && service.run == nil,
                        "手动任务继承了监视认领")
            await model.processingTask?.value
            try require(try model.completedOutputs.count == 1 && model.completedOutputs[0].deletingLastPathComponent() == manualOutput
                        && service.store.claim(for: owner.identifier) == owner, "手动任务写错目录或错误结算同 URL 的 A")
            try replace()
            await service.configure(input: input, output: output, preset: movie, enabled: true)
            try await cancelAndHold()
            try require(try service.store.heldCount == 2 && service.store.claim(for: owner.identifier) == owner
                        && model.options.outputDirectory == manualOutput, "替换版本 B 覆盖了 A 或手动目录")
            print("忽略恢复后同路径手动提交，A 保留，同名替换 B 再次认领、取消和停用")
            return
        }
        try require(stage == "claims-resume" && service.store.heldCount == 2, "重启仅保留了一个同名版本")
        let foreground = model.options
        model.restoreInterruptedSession()
        try require(model.canStart && model.isTaskConfigurationLocked && model.options == foreground && model.mode == .imageUpscale,
                    "重启恢复覆盖了前台设置")
        try require(await model.beginProcessing(preservingCompletedOutputs: true), "停用后不能手动接管 B")
        await model.processingTask?.value
        try require(try service.store.claim(for: owner.identifier) == nil && service.store.heldCount == 1
                    && model.completedOutputs.count == 2 && !service.enabled && model.options == foreground,
                    "停用中恢复错误结算同名旧版本，或丢失此前手动结果")
        try replace()
        await service.configure(input: input, output: output, preset: movie, enabled: true)
        try await cancelAndHold()
        model.restoreInterruptedSession()
        try require(model.canStart && model.isTaskConfigurationLocked, "待替换视频的恢复卡片不可接管")
        try replace()
        let started = await model.beginProcessing(preservingCompletedOutputs: true)
        try require(!started && model.alertMessage != nil && model.interruptedSession != nil &&
                    service.store.heldCount == 2 && !model.isProcessing, "未阻止恢复卡片接管被替换的不同版本")
        model.alertMessage = nil
        await model.dismissInterruptedSession()
        await service.configure(input: input, output: output, preset: movie, enabled: true)
        try await wait("有待核实的历史认领") { service.canRetry }
        await service.retry()
        try await wait("重新确认后的新版本") { !model.isProcessing && model.completedOutputs.count == 3 && service.store.heldCount == 0 }
        let moved = input.appendingPathComponent("移走的输出", isDirectory: true)
        try manager.moveItem(at: output, to: moved)
        try await wait("输出目录离线暂停扫描") { service.scanFailed }
        await service.disable()
        try require(try !service.enabled && service.store.loadConfiguration()?.enabled == false,
                    "输出离线阻塞了持久停用")
        try manager.moveItem(at: moved, to: output)
        print("停用重启只结算 B，拒绝恢复已替换输入，显式重试后输出离线仍可停用")
    }

    private static func exercise(_ model: AppModel, root: URL, stage: String) async throws {
        let service = model.watchFolder
        let manager = FileManager.default
        let input = root.appendingPathComponent("监视", isDirectory: true)
        let output = input.appendingPathComponent("已完成", isDirectory: true)
        let image = root.appendingPathComponent("原图.png")
        let video = root.appendingPathComponent("视频.mp4")
        let target = input.appendingPathComponent("第一张.png")
        let picture = try Data(contentsOf: image)
        guard let photo = model.availablePresets.first(where: { $0.options.model == .photoFast && $0.mode == .imageUpscale }),
              let movie = model.availablePresets.first(where: { $0.options.model == .anime && $0.mode == .videoUpscale }),
              let manual = model.availablePresets.first(where: { $0.mode == .imageUpscale && $0.options.model == .general })
        else { throw WatchFolderIssue("缺少图像或视频预设") }
        model.applyPreset(manual)
        model.options.outputDirectory = root.appendingPathComponent("手动输出", isDirectory: true)
        let original = model.options
        func intact() throws {
            try require(model.options == original && model.selectedPresetID == manual.id && model.mode == .imageUpscale
                        && !manager.fileExists(atPath: original.outputDirectory!.path), "自动任务改动了手动预设或目标目录")
        }
        func finished(_ count: Int) async throws {
            try await wait("完成 \(count) 个成品") {
                !model.isProcessing && service.run == nil && model.completedOutputs.count == count
            }
            try require(model.failedItems.isEmpty && model.interruptedSession == nil && model.selectedFiles.isEmpty,
                        "监视任务结束后仍占用队列")
            try intact()
        }
        if stage == "crash" {
            try manager.copyItem(at: image, to: target)
            await service.configure(input: input, output: output, preset: photo, enabled: true)
            try await finished(1)
            throw WatchFolderIssue("没有在真实提交边界退出")
        }
        if stage == "after-crash" {
            await model.historyRecoveryTask?.value
            guard let session = model.interruptedSession else { throw WatchFolderIssue("未发现队列提交日志") }
            try require(session.pendingHistory.count == 1 && session.remainingInputs.isEmpty &&
                        service.owner(of: session)?.matchesCompleted(session) == true && service.store.heldCount == 0,
                        "重启没有重放已发布的真实监视成品")
            model.restoreInterruptedSession()
            try require(model.completedOutputs.count == 1 && model.isTaskConfigurationLocked, "未能恢复已发布成品")
            try intact()
            await model.dismissInterruptedSession()
            try await Task.sleep(for: .seconds(7))
            try await finished(1)
            await service.disable()
            print("提交日志已持久化时强制退出，重启补写监视与历史，未重复生成成品")
            return
        }
        if stage.hasPrefix("claims-") {
            try await claimCases(model, stage: stage, input: input, output: output, video: video, movie: movie)
            if stage != "claims-manual" { try intact() }
            return
        }
        if stage == "first" {
            try require(!service.enabled && service.configuration == nil, "监视必须默认关闭")
            try await settingsWindow(model)
            await service.configure(input: input, output: input, preset: photo, enabled: true)
            try require(!service.enabled && service.issue != nil, "未拒绝监视同一输出目录")
            await service.configure(input: input, output: output, preset: photo, enabled: true)
            try require(service.enabled && service.issue == nil, "嵌套输出目录未能启用")
            // Longer than a whole stability window, with no manual queue in the way.
            try Data().write(to: target)
            let handle = try FileHandle(forWritingTo: target)
            for n in 0..<7 {
                try handle.write(contentsOf: picture[(n * picture.count / 8)..<((n + 1) * picture.count / 8)])
                try await Task.sleep(for: .seconds(1))
                try require(!model.isProcessing && model.completedOutputs.isEmpty && service.store.heldCount == 0,
                            "仍在写入的文件被提交")
            }
            try handle.write(contentsOf: picture[(7 * picture.count / 8)...])
            try handle.close()
            model.addURLs([image])
            model.lockQueueSelection(to: manual)
            try await Task.sleep(for: .seconds(7))
            try require(!model.isProcessing && model.selectedFiles == [image] && model.queuePresetLocks[image]?.id == manual.id
                        && model.completedOutputs.isEmpty && service.store.heldCount == 0, "监视抢占或启动了手动队列")
            try await wait("手动图片可以生成预览") { model.canGeneratePreview }
            model.generatePreview()
            await model.previewTask?.value
            try require(model.hasPreviewComparison, "生产预览未生成")
            model.selectedFiles = []
            try await Task.sleep(for: .seconds(3))
            try require(!model.isProcessing && service.store.heldCount == 0 && model.hasPreviewComparison, "监视抢占预览")
            model.closePreview()
            try await finished(1)
            let selected = model.selectedImageResultID
            let temporary = input.appendingPathComponent("上传.part.png")
            try await Task.sleep(for: .seconds(5))
            try require(model.completedOutputs.count == 1 && service.heldCount == 0, "临时文件、默认目录或输出目录自循环")
            try manager.moveItem(at: temporary, to: input.appendingPathComponent("第二张.png"))
            try await finished(2)
            try require(model.selectedImageResultID == selected && model.imageResults.count == 2, "监视打断了旧结果选择")
            print("首轮通过，半写、手动队列、真实预览、重命名和嵌套输出，完成 2 张图")
            return
        }
        if stage == "disabled" {
            try require(!service.enabled && service.configuration?.preset.id == movie.id, "停用或预设未持久化")
            try await Task.sleep(for: .seconds(5))
            try require(!model.isProcessing && model.completedOutputs.isEmpty, "已停用监视仍提交任务")
            print("第三次启动保持停用")
            return
        }
        try require(stage == "restart" && service.enabled && service.configuration?.preset.id == photo.id,
                    "重启未读取配置与授权")
        try await Task.sleep(for: .seconds(7))
        try require(model.completedOutputs.isEmpty && !model.isProcessing && service.heldCount == 0, "重启后重复处理")
        let replacement = input.appendingPathComponent("替换.tmp.png")
        let savedDate = try manager.attributesOfItem(atPath: target.path)[.modificationDate] as! Date
        try picture.write(to: replacement)
        try manager.setAttributes([.modificationDate: savedDate], ofItemAtPath: replacement.path)
        try require(rename(replacement.path, target.path) == 0, "同名原子替换失败")
        try await finished(1)

        let broken = input.appendingPathComponent("坏图.png")
        try Data("损坏的图片".utf8).write(to: broken)
        try await wait("失败后可重试") { service.canRetry }
        let records = root.appendingPathComponent("Library/Application Support/JiGuang Vision Mac/watch-records.json")
        let modified = try manager.attributesOfItem(atPath: records.path)[.modificationDate] as! Date
        try await Task.sleep(for: .seconds(7))
        try require(try manager.attributesOfItem(atPath: records.path)[.modificationDate] as? Date == modified
                    && service.heldCount == 1 && !model.isProcessing, "坏图持续热重试")
        try picture.write(to: broken, options: .atomic)
        await service.retry()
        try await finished(2)
        let previous = model.completedOutputs

        try require(model.imageResults.count == 2, "缺少可切换的原图对比结果")
        model.showsImageResults = true
        let firstResult = model.imageResults[0].id
        let secondResult = model.imageResults[1].id
        model.selectImageResult(firstResult)
        await service.configure(input: input, output: output, preset: movie, enabled: true)
        try require(service.enabled && service.configuration?.preset.mode == .videoUpscale, "视频预设未启用")
        let firstVideo = input.appendingPathComponent("第一段.mp4")
        try manager.copyItem(at: video, to: firstVideo)
        try await wait("视频队列启动") { model.isProcessing && model.runningQueue?.isSealed == false }
        try require(model.runningQueue?.session.mode == .videoUpscale && model.queuePresetLocks[firstVideo]?.id == movie.id,
                    "未通过真实带锁视频队列")
        model.togglePause()
        try require(model.selectedImageResult?.id == firstResult, "监视在启动时切走了当前结果")
        try rejectEdits(model, image: image, video: video, target: firstVideo, preset: movie, output: output)
        model.selectImageResult(secondResult)
        try await Task.sleep(for: .seconds(3))
        try require(model.isPaused && model.isProcessing && model.completedOutputs == previous, "自动监视覆盖了暂停")
        await service.disable()
        try require(!service.enabled && model.isPaused && model.isProcessing, "停用不应取消已在运行的任务")
        model.togglePause()
        try await finished(3)
        try require(Set(previous).isSubset(of: Set(model.completedOutputs)) && model.selectedImageResult?.id == secondResult,
                    "视频任务丢失了已有成品或覆盖了用户新选择的结果")

        let secondVideo = input.appendingPathComponent("第二段.mp4")
        try manager.copyItem(at: video, to: secondVideo)
        try await Task.sleep(for: .seconds(6))
        try await finished(3)
        await service.configure(input: input, output: output, preset: movie, enabled: true)
        try await wait("可取消的视频队列") { model.isProcessing && model.runningQueue?.isSealed == false }
        model.cancel()
        await model.processingTask?.value
        try require(model.interruptedSession?.remainingInputs == [secondVideo] && !model.canStart && !service.canRetry,
                    "取消后没有保留独立的恢复记录")
        try await Task.sleep(for: .seconds(5))
        try require(!model.isProcessing && service.heldCount == 1 && model.completedOutputs.count == 3, "监视抢占恢复任务")
        try intact()
        model.addURLs([image])
        model.lockQueueSelection(to: manual)
        model.restoreInterruptedSession()
        try require(model.alertMessage != nil && model.selectedFiles == [image] && model.parkedQueues.files.isEmpty
                    && model.queuePresetLocks[image]?.id == manual.id && !model.canStart,
                    "恢复监视任务错误移动、替换或启动了手动队列")
        model.alertMessage = nil
        model.removeQueueItems([image])
        model.showsImageResults = true
        model.selectImageResult(firstResult)
        model.restoreInterruptedSession()
        try require(model.canStart && model.isTaskConfigurationLocked, "原恢复流程未接管取消的监视任务")
        model.addURLs([image])
        try require(model.alertMessage?.contains("监视任务") == true && model.selectedFiles == [secondVideo]
                    && model.parkedQueues.files.isEmpty, "已准备恢复的监视会话未明确提示拒绝手动追加")
        model.alertMessage = nil
        try intact()
        model.start()
        try await wait("手动恢复后的真实视频队列") { model.isProcessing && model.runningQueue?.isSealed == false }
        try rejectEdits(model, image: image, video: video, target: secondVideo, preset: movie, output: output)
        try require(model.selectedImageResult?.id == firstResult, "恢复切走了旧结果")
        model.selectImageResult(secondResult)
        try await wait("手动恢复后完成提交") { !model.isProcessing && model.completedOutputs.count == 4 && service.heldCount == 0 }
        try require(model.selectedImageResult?.id == secondResult, "恢复任务完成时覆盖了用户切换的结果")
        try intact()
        try await Task.sleep(for: .seconds(6))
        try require(model.selectedFiles.isEmpty && model.parkedQueues.files.isEmpty && model.canAdmitWatchedFile
                    && !model.isProcessing && model.completedOutputs.count == 4,
                    "手动恢复完成后重复提交")
        await service.disable()
        try manager.copyItem(at: video, to: input.appendingPathComponent("停用后.mp4"))
        print("重启通过，同名替换、失败重试、暂停、交错追加、整批移除、切换结果、运行中停用、取消与手动恢复，新增 2 张图和 2 段视频")
    }
}
