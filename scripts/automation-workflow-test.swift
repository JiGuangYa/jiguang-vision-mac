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
        if stage == "first" {
            try require(!service.enabled && service.configuration == nil, "监视必须默认关闭")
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

        await service.configure(input: input, output: output, preset: movie, enabled: true)
        try require(service.enabled && service.configuration?.preset.mode == .videoUpscale, "视频预设未启用")
        let firstVideo = input.appendingPathComponent("第一段.mp4")
        try manager.copyItem(at: video, to: firstVideo)
        try await wait("视频队列启动") { model.isProcessing && model.runningQueue?.isSealed == false }
        try require(model.runningQueue?.session.mode == .videoUpscale && model.queuePresetLocks[firstVideo]?.id == movie.id,
                    "未通过真实带锁视频队列")
        model.togglePause()
        try await Task.sleep(for: .seconds(3))
        try require(model.isPaused && model.isProcessing && model.completedOutputs == previous, "自动监视覆盖了暂停")
        service.disable()
        try require(!service.enabled && model.isPaused && model.isProcessing, "停用不应取消已在运行的任务")
        model.togglePause()
        try await finished(3)
        try require(Set(previous).isSubset(of: Set(model.completedOutputs)), "视频任务丢失了已有成品")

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
        // Explicit user takeover is the only point allowed to apply a recovered recipe.
        model.restoreInterruptedSession()
        try require(model.canStart && model.isTaskConfigurationLocked, "原恢复流程未接管取消的监视任务")
        model.start()
        try await wait("手动恢复后完成提交") { !model.isProcessing && model.completedOutputs.count == 4 && service.heldCount == 0 }
        try await Task.sleep(for: .seconds(6))
        try require(model.selectedFiles.isEmpty && model.parkedQueues.files.isEmpty && model.canAdmitWatchedFile
                    && !model.isProcessing && model.completedOutputs.count == 4,
                    "手动恢复完成后重复提交")
        service.disable()
        try manager.copyItem(at: video, to: input.appendingPathComponent("停用后.mp4"))
        print("重启通过，同名替换、失败重试、暂停、运行中停用、取消与手动恢复，新增 2 张图和 2 段视频")
    }
}
