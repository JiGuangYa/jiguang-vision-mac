import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runQueueStateTests(into failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-queue-\(UUID())", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            checkRetryQueue(in: root, into: &failures)
            try checkParkedQueues(in: root, into: &failures)
            try checkDisplayQueue(in: root, into: &failures)
            try checkRecoveryRefresh(in: root, into: &failures)
        } catch {
            failures.append("队列与恢复状态夹具：\(error.localizedDescription)")
        }
    }

    private static func checkRetryQueue(in root: URL, into failures: inout [String]) {
        let a = root.appendingPathComponent("a.png")
        let b = root.appendingPathComponent("b.png")
        let c = root.appendingPathComponent("c.png")
        let d = root.appendingPathComponent("d.png")
        let video = root.appendingPathComponent("v.mp4")
        let failed = [a, b].map { BatchProcessingFailure(input: $0, message: "失败") }
        func plan(_ files: [URL], _ mode: TaskMode = .imageUpscale) -> FailedRetryPlan? {
            FailedRetryPlan(queue: MediaQueueState(files: files, folderDiscoveredInputPaths: [a.path, c.path]),
                            failures: failed, mode: mode)
        }
        check(plan([a, b])?.coversQueue == true && plan([a, b])?.inputs == [a, b],
              "重试：原失败队列沿用主按钮重试", into: &failures)
        let appended = plan([a, b, c])
        check(appended?.inputs == [a, b] && appended?.coversQueue == false,
              "重试：追加素材不参与本次重试，主按钮仍可处理全队列", into: &failures)
        let success = appended?.remainingQueue(after: [])
        check(success?.files == [c] && success?.folderDiscoveredInputPaths == [c.path],
              "重试：成功后保留追加素材和扫描来源", into: &failures)
        let retryA = FailedRetryPlan(queue: MediaQueueState(files: [a, b, c], browsingURL: c),
                                     failures: [failed[0]], mode: .imageUpscale)
        let remaining = retryA?.remainingQueue(after: [])
        // Pausing leaves only A. Replacing [A] with [B, C] moves the cursor to B by index.
        check(retryA?.inputs == [a] && remaining?.files == [b, c]
              && remaining?.browsingURLAfterRetry(reconciled: b) == c,
              "重试：追加 B、C 后浏览 C，仅重试 A 并暂停，继续完成后仍浏览 C", into: &failures)
        let retryB = FailedRetryPlan(queue: MediaQueueState(files: [a, b, c], browsingURL: b),
                                     failures: [failed[1]], mode: .imageUpscale)
        let removed = retryB?.remainingQueue(after: [])
        check(removed?.files == [a, c] && removed?.browsingURLAfterRetry(reconciled: c) == a,
              "重试：正在浏览的 B 已完成，按计划回退到剩余队列首项 A", into: &failures)
        check(appended?.remainingQueue(after: [failed[1]]).files == [b, c],
              "重试：再次失败后保留失败项与追加素材", into: &failures)
        let edited = plan([c, b, d, a])
        check(edited?.inputs == [b, a] && edited?.remainingQueue(after: failed).files == [c, b, d, a],
              "重试：按当前顺序重试并原位保留交错的未参与素材", into: &failures)
        check(plan([b, c])?.inputs == [b] && plan([b, c])?.remainingQueue(after: [failed[1]]).files == [b, c],
              "重试：手动移除的失败项不再参与或回到队列", into: &failures)
        check(plan([]) == nil && plan([c]) == nil, "重试：失败项全部移除后不可用", into: &failures)
        check(plan([video], .videoInterpolate) == nil && plan([a, b], .videoUpscale) == nil
              && plan([b, c])?.inputs == [b], "重试：跨媒体族禁用，切回仅重试仍在队列的项", into: &failures)
        check(FailedRetryPlan(queue: MediaQueueState(files: [video]), failures: [.init(input: video, message: "失败")],
                              mode: .videoEnhance)?.inputs == [video], "重试：视频族内仍可切换模式重试", into: &failures)
    }

    private static func checkParkedQueues(in root: URL, into failures: inout [String]) throws {
        let directory = root.appendingPathComponent("results", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        for mode in [TaskMode.imageUpscale, .videoUpscale] {
            let ext = mode.expectsImages ? "png" : "mp4"
            let otherMode: TaskMode = mode.expectsImages ? .videoInterpolate : .imageUpscale
            let outside = root.appendingPathComponent("outside.\(ext)")
            let scanned = directory.appendingPathComponent("scanned.\(ext)")
            let manual = directory.appendingPathComponent("manual.\(ext)")
            for file in [outside, scanned, manual] { try Data().write(to: file) }
            for boundary in [directory, alias] {
                let name = "停放\(mode.expectsImages ? "图片" : "视频")队列（\(boundary == alias ? "符号链接" : "真实目录")）"
                let outgoing = MediaQueueState(files: [outside, scanned, manual],
                    folderDiscoveredInputPaths: [outside.path, scanned.path], browsingURL: scanned)
                var parked = ParkedMediaQueues()
                let current = parked.swap(outgoing: outgoing, from: mode)
                let result = parked.applyOutputBoundary(boundary, current: current)
                let restored = parked.swap(outgoing: result.queue, from: otherMode)
                check(result.removedCount == 1 && restored.files == [outside, manual],
                      "\(name)移除扫描输出，保留手选文件与目录外素材", into: &failures)
                check(restored.folderDiscoveredInputPaths == [outside.path] && restored.browsingURL == outside,
                      "\(name)清理扫描标记并回退浏览位置", into: &failures)
                let active = parked.applyOutputBoundary(boundary, current: outgoing)
                check(active.removedCount == 1 && active.queue.files == [outside, manual],
                      "\(name)切回后当前队列只计一次移除", into: &failures)
            }
        }
    }

    private static func checkDisplayQueue(in root: URL, into failures: inout [String]) throws {
        let a = root.appendingPathComponent("framed.png")
        let b = root.appendingPathComponent("other.png")
        let selection = ImageProtectionSelection(input: a, sourceSHA256: String(repeating: "a", count: 64),
            rectangles: [ImageProtectionRectangle(x: 0, y: 0, width: 0.5, height: 0.5)])
        var options = ProcessingOptions(imageOutputSizing: .display(DisplayTarget.presets[0], .fit),
                                        imageProtectionSelections: [selection])
        check(!options.hasDisplaySizingConflict(for: [b]) && options.validationIssue(for: .imageUpscale, inputs: [b]) == nil,
              "显示器适配：A 有框时允许只处理 B", into: &failures)
        check(!options.hasDisplaySizingConflict(for: []), "显示器适配：空队列不受历史保护框影响", into: &failures)
        check(options.processingOptions(for: [b]).validationIssue(for: .imageUpscale) == nil,
              "显示器适配：B 的执行副本可通过流水线二次校验", into: &failures)
        check(options.hasDisplaySizingConflict(for: [b, a]) && options.validationIssue(for: .imageUpscale, inputs: [b, a]) != nil
              && options.processingOptions(for: [a]).requiresPhotoFidelityProcessing(for: a)
              && options.imageProtectionSelections == [selection], "显示器适配：重新加入 A 时仍拒绝并保留原框", into: &failures)
        options.protectImageText = true
        check(options.hasDisplaySizingConflict(for: [b]), "显示器适配：全局文字保护仍冲突", into: &failures)
        options.protectImageText = false
        options.imageAIStrength = 0.5
        check(options.hasDisplaySizingConflict(for: [b]), "显示器适配：降低 AI 强度仍冲突", into: &failures)
        options.imageAIStrength = 1
        for index in 1..<128 {
            options.imageProtectionSelections.append(.init(input: root.appendingPathComponent("saved-\(index).png"),
                sourceSHA256: selection.sourceSHA256, rectangles: selection.rectangles))
        }
        let session = PendingProcessingSession(mode: .imageUpscale, options: options, remainingInputs: [b])
        let restored = try JSONDecoder().decode(PendingProcessingSession.self, from: JSONEncoder().encode(session))
        check(restored.options == options && restored.options.validationIssue(for: .imageUpscale, inputs: [b]) == nil,
              "显示器适配：恢复记录保留 128 份历史选区且不阻止 B", into: &failures)
    }

    private static func checkRecoveryRefresh(in root: URL, into failures: inout [String]) throws {
        check(RecoveryCardAction.available(isPrepared: false, preflightFailed: false) == .restore
              && RecoveryCardAction.available(isPrepared: true, preflightFailed: false) == nil,
              "恢复卡片：初次可恢复，正常准备后保持锁定", into: &failures)
        check(RecoveryCardAction.available(isPrepared: true, preflightFailed: true) == .reload,
              "恢复卡片：接管预检失败后允许重新读取记录", into: &failures)
        let a = root.appendingPathComponent("reappeared.png")
        let b = root.appendingPathComponent("missing.png")
        let done = root.appendingPathComponent("original.png")
        let output = root.appendingPathComponent("done.png")
        try Data([1]).write(to: output)
        try Data([2]).write(to: b)
        let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("recovery.json"))
        let original = PendingProcessingSession(mode: .imageUpscale, options: ProcessingOptions(),
            remainingInputs: [a, b, done])
        try store.save(original)
        try store.append([.completed(input: done, output: output)], to: original.identifier)
        let before = try Data(contentsOf: store.fileURL)
        let journal = try Data(contentsOf: store.journalFileURL)
        let prepared = PendingProcessingSession(identifier: original.identifier, startedAt: original.startedAt,
            mode: original.mode, options: original.options, remainingInputs: [b], completedOutputs: [output])
        try FileManager.default.moveItem(at: b, to: a)
        let loaded = prepared.refreshed(from: try store.load())
        let readable = try loaded?.remainingInputs.filter { try ProcessingSessionStore.readableRegularFileExists(at: $0) }
        check(readable == [a] && loaded?.completedOutputs == [output],
              "恢复卡片：重新读取基线和增量日志，找回先前被过滤的素材并跳过已完成项", into: &failures)
        check(prepared.refreshed(from: nil) == nil && prepared.refreshed(from: PendingProcessingSession(
            mode: original.mode, options: original.options, remainingInputs: [b])) == nil
              && prepared.refreshed(from: PendingProcessingSession(identifier: original.identifier,
                mode: original.mode, options: ProcessingOptions(scale: 3), remainingInputs: [b])) == nil,
              "恢复卡片：缺失、不同任务或不同配方不替换已准备状态", into: &failures)
        check(try Data(contentsOf: store.fileURL) == before && Data(contentsOf: store.journalFileURL) == journal
              && Data(contentsOf: output) == Data([1]), "恢复卡片：刷新不改写基线、增量日志与已完成输出", into: &failures)
    }
}
