import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

// Interrupted-run recovery: restoring, dismissing, saving checkpoints and cleaning up.
extension AppModel {
    var recoveryCardAction: RecoveryCardAction? {
        RecoveryCardAction.available(isPrepared: isTaskConfigurationLocked, preflightFailed: takeoverPreflightFailed)
    }

    func refreshVideoRecoverySummary(for session: PendingProcessingSession) {
        let previous = videoRecoveryCheck
        previous?.cancel()
        videoSegmentRecoverySummary = nil
        guard !session.mode.expectsImages, !session.remainingInputs.isEmpty else { return }
        videoSegmentRecoverySummary = "正在核对素材、参数和分段…"
        videoRecoveryCheck = Task(priority: .utility) { [weak self, tools = toolStatus] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let summary = await MediaProcessor().videoRecoverySummary(for: session, tools: tools)
            guard !Task.isCancelled, let self, self.interruptedSession?.identifier == session.identifier else { return }
            self.videoSegmentRecoverySummary = summary
            self.videoRecoveryCheck = nil
        }
    }

    func stopVideoRecoveryCheck() async {
        videoRecoveryCheck?.cancel()
        await videoRecoveryCheck?.value
        videoRecoveryCheck = nil
    }

    func continueInterruptedVideo() {
        guard !isProcessing, !isCleaningRecoveryArtifacts, !takeoverPreflightFailed,
              let session = interruptedSession, !session.mode.expectsImages, !session.remainingInputs.isEmpty,
              allowWatchRecovery(session) else { return }
        if !isTaskConfigurationLocked {
            guard prepareInterruptedSession(session, action: .restore) else { return }
        }
        guard isTaskConfigurationLocked, !selectedFiles.isEmpty else { return }
        start()
    }

    func requestClearVideoCaches() {
        guard let session = interruptedSession, !session.mode.expectsImages, !isProcessing, !isCleaningRecoveryArtifacts,
              allowWatchRecovery(session) else { return }
        guard dialogs.choose(AppDialog(style: .warning, message: "清理本任务未完成的视频缓存？",
            detail: "只移除本任务的临时帧和已编码分段。队列、原片和已发布的成品都会保留，未完成区间将从第一段重新计算。",
            buttons: ["保留缓存", "清理未完成缓存"])) == 1 else { return }
        performRecoveryAction {
            await self.stopVideoRecoveryCheck()
            defer { self.refreshVideoRecoverySummary(for: session) }
            do {
                let failures = try await self.recoveryStoreWork { try $0.clearVideoCaches(for: session) }
                guard failures.isEmpty else {
                    self.reportRecoveryWorkDirectoryCleanupFailure(failures, context: "缓存被占用或无法安全清理，已保留恢复记录")
                    return
                }
                self.recoveryWorkDirectoryWarning = nil
                self.live.stageDetail = "已清理未完成缓存，队列和已发布成品仍保留"
                self.appendLog(self.live.stageDetail)
            } catch {
                self.reportRecoveryCleanupFailure("未完成缓存清理失败，已保留恢复记录", error: error)
            }
        }
    }

    func reportTakeoverPreflightFailure(_ reason: String, path: URL, error: Error? = nil) {
        takeoverPreflightFailed = true
        let detail = error.map { "\n\($0.localizedDescription)" } ?? ""
        alertMessage = "\(reason)，任务尚未开始，原恢复记录仍保留。请点击“重新读取恢复记录”刷新队列和结果：\n\(path.path)\(detail)"
    }

    func restoreInterruptedSession() {
        guard !isProcessing, !isCleaningRecoveryArtifacts, let session = interruptedSession,
              let action = recoveryCardAction else { return }
        switch action {
        case .restore:
            // A crash can follow the final exclusive rename. There is
            // nothing left to run, but the actual completed files should
            // still be visible and their orphaned cache must be retired.
            if prepareInterruptedSession(session, action: action), !session.mode.expectsImages,
               session.remainingInputs.isEmpty, !session.completedOutputs.isEmpty {
                performRecoveryAction { await self.dismissInterruptedSession() }
            }
        case .reload:
            performRecoveryAction {
                do {
                    let stored = try await self.recoveryStoreWork { try $0.load() }
                    guard let refreshed = session.refreshed(from: stored) else {
                        self.alertMessage = "原恢复记录已不存在或任务设置已改变，已保留当前队列和结果。"
                        return
                    }
                    self.prepareInterruptedSession(refreshed, action: action)
                } catch {
                    self.alertMessage = "暂时无法重新读取恢复记录，已保留当前队列和结果。请稍后重试。\n\(error.localizedDescription)"
                }
            }
        }
    }

    @discardableResult
    private func prepareInterruptedSession(_ session: PendingProcessingSession, action: RecoveryCardAction) -> Bool {
        guard allowWatchRecovery(session) else { return false }
        let mountedVolumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: nil,
            options: []
        ) ?? []
        let unavailableVolumes = ProcessingSessionStore.unmountedVolumeRoots(
            for: session,
            mountedVolumeURLs: mountedVolumes
        )
        guard unavailableVolumes.isEmpty else {
            let paths = unavailableVolumes.map(\.path).joined(separator: "\n")
            alertMessage = """
            上次任务使用的外置磁盘尚未挂载，恢复记录和卡片已完整保留。请先重新连接磁盘后再恢复：

            \(paths)
            """
            return false
        }

        var remaining: [URL] = []
        var missingCount = 0
        for input in session.remainingInputs {
            do {
                if try ProcessingSessionStore.readableRegularFileExists(at: input),
                   SupportedMedia.accepts(input, for: session.mode) {
                    remaining.append(input)
                } else {
                    missingCount += 1
                }
            } catch {
                alertMessage = """
                暂时无法读取待恢复素材，恢复记录和卡片已完整保留。请修复磁盘、权限或文件系统问题后重试：

                \(input.path)
                \(error.localizedDescription)
                """
                return false
            }
        }
        var outputs: [URL] = []
        var missingOutputCount = 0
        for output in session.completedOutputs {
            do {
                if try ProcessingSessionStore.readableRegularFileExists(at: output) {
                    outputs.append(output)
                } else {
                    missingOutputCount += 1
                }
            } catch {
                alertMessage = """
                暂时无法读取上次任务的已完成输出，恢复记录和卡片已完整保留。请修复磁盘、权限或文件系统问题后重试：

                \(output.path)
                \(error.localizedDescription)
                """
                return false
            }
        }

        let preparedSession = PendingProcessingSession(
            identifier: session.identifier,
            startedAt: session.startedAt,
            mode: session.mode,
            options: session.options,
            remainingInputs: remaining,
            completedOutputs: outputs,
            publishedVideoRanges: session.publishedVideoRanges,
            workDirectories: session.workDirectories,
            presetLocks: session.presetLocks,
            retryPlan: session.retryPlan,
            queueRevision: session.queueRevision
        )

        // Keep the on-disk session and its recovery card until Start has
        // removed stale work directories and durably saved an owned takeover
        // snapshot with this exact identifier.
        recoveryCleanupPending = false
        recoveryRecordCleanupWarning = nil
        recoveryWorkDirectoryWarning = nil
        closePreview()
        // Reload keeps the prepared configuration locked. Reassigning even
        // identical options would trigger the settings-store observers.
        if action == .restore, watchFolder.owner(of: session) == nil {
            restoredSessionPendingTakeover = nil
            mode = session.mode
            var restored = session.options
            folderRoots = restored.outputNaming.folderRoots
            restored.outputNaming.folderRoots = []
            options = restored
            folderDiscoveredInputPaths.removeAll(keepingCapacity: true)
        }
        setRecoveryInputs(remaining, session: session)
        queuePresetLocks = preparedSession.presetLocks
        activeRetryPlan = preparedSession.retryPlan
        retainFolderDiscoveryMarkersForCurrentQueue()
        continuationSavePending = false
        completedOutputs = outputs
        completedOutputPaths = Set(outputs.map { $0.standardizedFileURL.path })
        interruptedSession = preparedSession
        refreshVideoRecoverySummary(for: preparedSession)
        restoredSessionPendingTakeover = preparedSession
        preservesRecoveredOutputsOnNextStart = !outputs.isEmpty
        failedItems.removeAll()
        terminalDiagnosticFailure = nil
        lastAttemptedDiagnosticInputs = DiagnosticPrivacy.summarizeInputs(
            remaining,
            totalCount: remaining.count + outputs.count
        )
        live.progress = outputs.isEmpty ? 0 : Double(outputs.count) / Double(max(1, outputs.count + remaining.count))
        live.stage = remaining.isEmpty ? "已恢复完成结果" : "已恢复上次未完成任务"
        live.stageDetail = remaining.isEmpty
            ? "找到 \(outputs.count) 个已完成文件；恢复点仍安全保留"
            : "待继续 \(remaining.count) 个，已完成 \(outputs.count) 个；开始时安全接管恢复点"
        var notices: [String] = []
        if missingCount > 0 { notices.append("恢复时有 \(missingCount) 个源文件已移动或删除，未加入队列。") }
        if missingOutputCount > 0 {
            notices.append("恢复时有 \(missingOutputCount) 个已完成输出已移动或删除，未加入结果列表。")
        }
        if !notices.isEmpty { alertMessage = notices.joined(separator: "\n\n") }
        refreshModelRecommendation()
        return notices.isEmpty
    }

    func requestDismissInterruptedSession() {
        guard !isCleaningRecoveryArtifacts, let session = interruptedSession else { return }
        let dialog = hasPreparedSessionIdentity
            ? AppDialog(
                style: .warning,
                message: "放弃剩余 \(session.remainingInputs.count) 个任务？",
                detail: "已完成的 \(session.completedOutputs.count) 个输出不会被删除，但安全续跑点和剩余队列会被清除。此操作无法撤销。",
                buttons: ["继续保留", "放弃剩余任务"]
            )
            : AppDialog(
                style: .warning,
                message: "忽略这份任务恢复记录？",
                detail: "已完成输出不会被删除，但剩余队列和恢复点会被清除。此操作无法撤销。",
                buttons: ["继续保留", "忽略恢复记录"]
            )
        guard dialogs.choose(dialog) == 1 else { return }
        performRecoveryAction { await self.dismissInterruptedSession() }
    }

    /// Runs a user-initiated recovery action whose file work happens off the
    /// main thread. Start and the other recovery actions wait until it ends.
    func performRecoveryAction(_ action: @escaping @MainActor () async -> Void) {
        guard !isCleaningRecoveryArtifacts else { return }
        isCleaningRecoveryArtifacts = true
        Task { @MainActor in
            await action()
            self.isCleaningRecoveryArtifacts = false
        }
    }

    /// Recovery-store work that may delete large work directories (video
    /// frames can take seconds) runs off the main thread. The store
    /// serializes its own file access.
    func recoveryStoreWork<T: Sendable>(
        _ work: @escaping @Sendable (ProcessingSessionStore) throws -> T
    ) async throws -> T {
        let store = processingSessionStore
        return try await Task.detached(priority: .userInitiated) { try work(store) }.value
    }

    func dismissInterruptedSession() async {
        await historyRecoveryTask?.value
        await stopVideoRecoveryCheck()
        guard let session = interruptedSession else { return }
        let discardingPreparedContinuation = hasPreparedSessionIdentity
        let retainedOutputCount = completedOutputs.count
        let cleanupFailures: [URL]
        do {
            cleanupFailures = try await recoveryStoreWork { try $0.clearSessionArtifacts(for: session) }
        } catch ProcessingSessionStoreError.unmountedVolumes(let paths) {
            // Without this escape a disk that never comes back (failed,
            // reformatted, renamed) blocks every new task: Start stays
            // disabled while an unprepared record exists.
            guard confirmDiscardingRecordOnUnmountedVolumes(paths) else {
                reportRecoveryCleanupFailure(
                    "无法清除旧恢复记录，因此尚未忽略该任务。记录与恢复卡片均保持不变，可稍后重试",
                    error: ProcessingSessionStoreError.unmountedVolumes(paths)
                )
                return
            }
            do {
                cleanupFailures = try await recoveryStoreWork {
                    try $0.clearSessionArtifacts(for: session, discardingUnmountedVolumes: true)
                }
            } catch {
                reportRecoveryCleanupFailure(
                    "无法清除旧恢复记录，因此尚未忽略该任务。记录与恢复卡片均保持不变，可稍后重试",
                    error: error
                )
                return
            }
        } catch {
            reportRecoveryCleanupFailure(
                "无法清除旧恢复记录，因此尚未忽略该任务。记录与恢复卡片均保持不变，可稍后重试",
                error: error
            )
            return
        }
        guard cleanupFailures.isEmpty else {
            reportRecoveryWorkDirectoryCleanupFailure(
                cleanupFailures,
                context: "尚未忽略该任务；部分旧暂存目录无法清理，恢复记录与卡片均已保留"
            )
            return
        }
        interruptedSession = nil
        videoSegmentRecoverySummary = nil
        restoredSessionPendingTakeover = nil
        takeoverPreflightFailed = false
        preservesRecoveredOutputsOnNextStart = false
        continuationSavePending = false
        if activeProcessingSession?.identifier == session.identifier {
            activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
        }
        recoveryCleanupPending = false
        recoveryRecordCleanupWarning = nil
        recoveryWorkDirectoryWarning = nil
        if discardingPreparedContinuation {
            finishProcessingQueue()
            live.progress = retainedOutputCount > 0 ? 1 : 0
            live.stage = session.remainingInputs.isEmpty ? "已恢复完成结果" : "剩余任务已放弃"
            live.stageDetail = retainedOutputCount > 0
                ? "已完成的 \(retainedOutputCount) 个输出仍然保留"
                : "没有输出文件被删除"
            refreshModelRecommendation()
        }
    }

    /// Second confirmation, shown only after the user already chose to
    /// discard the record and the store refused because a disk is missing.
    private func confirmDiscardingRecordOnUnmountedVolumes(_ paths: [String]) -> Bool {
        dialogs.choose(AppDialog(
            style: .warning,
            message: "外置磁盘未连接，仍要放弃这份恢复记录？",
            detail: """
            记录中的以下磁盘当前未挂载：
            \(paths.joined(separator: "\n"))

            如果磁盘还会重新连接，请先保留记录，连接后再恢复或放弃。仍要放弃时，只清理已连接磁盘上的暂存目录；未连接磁盘上由本应用创建、以 .jgv- 开头的隐藏暂存目录需要在重新连接后手动删除。已完成的输出不会被删除。
            """,
            buttons: ["保留记录", "仍然放弃"]
        )) == 1
    }

    func applyInterruptedSessionState(
        terminalStage: String,
        failureDetail: String? = nil
    ) async {
        // An in-flight scan must never append to the frozen continuation
        // after a cancellation, even if its directory walk finishes late.
        if isScanningFiles { cancelFileScan(resetStatus: false) }
        guard let session = activeProcessingSession else {
            finishProcessingQueue()
            preservesRecoveredOutputsOnNextStart = false
            continuationSavePending = false
            live.stage = terminalStage
            live.stageDetail = "无法确认剩余队列；为避免重复处理，请重新添加仍需处理的素材"
            appendLog("[任务续跑] 活动任务缺少恢复状态，已阻止原队列直接重跑")
            if !preservesSessionForTermination { announceTerminalState() }
            notifyBatchFinished(failureDetail == nil ? .cancelled : .interrupted)
            return
        }

        var outputsByPath: [String: URL] = [:]
        for output in completedOutputs + session.completedOutputs {
            let normalized = output.standardizedFileURL
            outputsByPath[normalized.path] = normalized
        }
        completedOutputs = outputsByPath.values.sorted {
            $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        completedOutputPaths = Set(completedOutputs.map { $0.path })
        failedItems.removeAll()

        let remaining = session.remainingInputs
        let completedCount = completedOutputs.count
        if remaining.isEmpty {
            finishProcessingQueue()
            preservesRecoveredOutputsOnNextStart = false
            continuationSavePending = false
            live.progress = 1
            live.stage = "全部完成"
            live.stageDetail = "取消生效前，\(completedCount) 个文件均已完成并提交"
            appendLog("[任务续跑] 取消边界前所有输出均已提交，无剩余队列")
            if !preservesSessionForTermination { announceTerminalState() }
            notifyBatchFinished(failureDetail == nil ? .cancelled : .interrupted)
            preservesSessionForTermination = false
            await finishActiveProcessingSession()
            return
        }

        guard persistActiveProcessingSession(
            failureContext: "任务已停止，但无法保存最新续跑点；为避免重复处理，已阻止再次开始"
        ) else {
            restoredSessionPendingTakeover = nil
            preservesRecoveredOutputsOnNextStart = false
            continuationSavePending = true
            live.stage = "续跑点尚未保存"
            live.stageDetail = "已完成 \(completedCount) 个，仍有 \(remaining.count) 个；请重试保存后再继续"
            if !preservesSessionForTermination { announceTerminalState() }
            notifyBatchFinished(.interrupted)
            return
        }

        continuationSavePending = false
        interruptedSession = session
        activeRetryPlan = session.retryPlan
        refreshVideoRecoverySummary(for: session)
        restoredSessionPendingTakeover = session
        setRecoveryInputs(remaining, session: session)
        queuePresetLocks = session.presetLocks
        if session.options.outputNaming.preserveFolderStructure {
            folderRoots = session.options.outputNaming.folderRoots
        }
        retainFolderDiscoveryMarkersForCurrentQueue()
        preservesRecoveredOutputsOnNextStart = !completedOutputs.isEmpty
        live.progress = completedOutputs.isEmpty
            ? 0
            : Double(completedOutputs.count) / Double(max(1, completedOutputs.count + remaining.count))
        live.stage = terminalStage
        let continuationDetail = "已完成 \(completedCount) 个，剩余 \(remaining.count) 个已安全保存；继续时不会重复处理"
        live.stageDetail = failureDetail.map { "\($0)；\(continuationDetail)" } ?? continuationDetail
        recommendationTask?.cancel()
        recommendationTask = nil
        isAnalyzingRecommendation = false
        modelRecommendation = nil
        appendLog("[任务续跑] \(continuationDetail)")
        if !preservesSessionForTermination { announceTerminalState() }
        notifyBatchFinished(failureDetail == nil ? .cancelled : .interrupted)
    }

    func retryContinuationSave() {
        guard canRetryContinuationSave else { return }
        performRecoveryAction { await self.applyInterruptedSessionState(terminalStage: "任务已暂停") }
    }

    func prepareForRecoveryTermination() async -> Bool {
        guard isProcessing else { return !continuationSavePending }
        if isRunningSample {
            let task = processingTask
            processor.cancel()
            task?.cancel()
            await processor.cancelAndWait()
            await task?.value
            return true
        }
        if isFinishingQueue || runningQueue?.isSealed == true {
            await processingTask?.value
            return !continuationSavePending && !recoveryCleanupPending
        }
        if let activeProgressMailbox { drainProgressUpdates(from: activeProgressMailbox) }
        guard persistActiveProcessingSession(
            failureContext: "无法保存退出恢复点，已取消退出"
        ) else {
            preservesSessionForTermination = false
            return false
        }
        preservesSessionForTermination = true
        let task = processingTask
        processor.cancel()
        task?.cancel()
        await processor.cancelAndWait()
        await task?.value
        if let remainingInputs = activeProcessingSession?.remainingInputs {
            if remainingInputs.isEmpty {
                preservesSessionForTermination = false
                await finishActiveProcessingSession()
            } else {
                await applyInterruptedSessionState(terminalStage: "任务已暂停")
            }
        }
        guard !continuationSavePending, !recoveryCleanupPending else {
            preservesSessionForTermination = false
            return false
        }
        return true
    }

    func retryRecoveryCleanup() {
        guard canRetryRecoveryCleanup else { return }
        performRecoveryAction { await self.retryRecoveryCleanupNow() }
    }

    func retryRecoveryCleanupNow() async {
        guard let activeProcessingSession else {
            let message = "无法确认残留恢复记录的任务所有者，未执行无主清理；请重启应用重新读取记录。"
            recoveryRecordCleanupWarning = message
            alertMessage = message
            appendLog("[任务恢复] \(message)")
            return
        }
        do {
            let cleanupFailures = try await recoveryStoreWork { try $0.clearSessionArtifacts(for: activeProcessingSession) }
            guard cleanupFailures.isEmpty else {
                reportRecoveryWorkDirectoryCleanupFailure(
                    cleanupFailures,
                    context: "仍有暂存目录无法清理；恢复记录继续保留，可修复权限或占用后重试"
                )
                return
            }
            self.activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
            recoveryCleanupPending = false
            continuationSavePending = false
            recoveryPersistenceWarning = nil
            recoveryRecordCleanupWarning = nil
            recoveryWorkDirectoryWarning = nil
            live.stageDetail = "残留暂存目录与恢复记录已清理"
            appendLog("[任务恢复] 残留暂存目录与恢复记录已清除")
        } catch {
            reportRecoveryCleanupFailure("仍无法清除残留恢复记录，可修复权限或磁盘问题后重试", error: error)
        }
    }

    /// Mirrors a checkpoint that is already durable, or preserves a change
    /// carried by `recoveryCheckpointFailed` so the full-snapshot fallback can
    /// safely take over. This method never performs I/O itself.
    func applyRecoveryCheckpointChange(_ change: ProcessingSessionChange) {
        // The queue knows the exact per-range history ID and publication
        // proof. A progress message alone only carries a path. Take the
        // durable state even when the completion append failed after rename,
        // then apply that one missing acknowledgement below.
        if let runningQueue, activeProcessingSession?.mode.expectsImages == false {
            activeProcessingSession = runningQueue.session
        }
        switch change {
        case .completed(let input, let output):
            let normalizedOutput = output.standardizedFileURL
            if FileManager.default.fileExists(atPath: normalizedOutput.path),
               completedOutputPaths.insert(normalizedOutput.path).inserted {
                completedOutputs.append(normalizedOutput)
            }
            activeProcessingSession?.markCompleted(
                input: input,
                output: normalizedOutput
            )
        case .workDirectory(let directory):
            activeProcessingSession?.registerWorkDirectory(directory)
        case .appendedInputs, .reorderedInputs, .removedInput:
            break // Queue edits copy the running queue's session instead.
        }
    }

    @discardableResult
    func persistActiveProcessingSession(failureContext: String) -> Bool {
        guard let activeProcessingSession else { return true }
        do {
            try processingSessionStore.save(activeProcessingSession)
            recoverySnapshotNeedsRewrite = false
            if recoveryPersistenceWarning != nil { recoveryPersistenceWarning = nil }
            return true
        } catch {
            let message = "\(failureContext)：\(error.localizedDescription)"
            let shouldAlert = recoveryPersistenceWarning != message
            recoverySnapshotNeedsRewrite = true
            if shouldAlert { recoveryPersistenceWarning = message }
            appendLog("[任务恢复] \(message)")
            if shouldAlert { alertMessage = message }
            return false
        }
    }

    func finishActiveProcessingSession() async {
        guard !preservesSessionForTermination else { return }
        guard let activeProcessingSession else { return }
        do {
            let cleanupFailures = try await recoveryStoreWork { try $0.clearSessionArtifacts(for: activeProcessingSession) }
            guard cleanupFailures.isEmpty else {
                recoveryCleanupPending = true
                if live.stageDetail.contains("临时文件已清理") {
                    live.stageDetail = "部分暂存目录尚未清理；恢复记录已保留，可重试清理"
                }
                reportRecoveryWorkDirectoryCleanupFailure(
                    cleanupFailures,
                    context: "任务已经结束，但部分暂存目录无法清理；恢复记录已保留，已完成输出不会受影响"
                )
                return
            }
            self.activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
            recoveryCleanupPending = false
            continuationSavePending = false
            recoveryPersistenceWarning = nil
            recoveryRecordCleanupWarning = nil
            recoveryWorkDirectoryWarning = nil
        } catch {
            recoveryCleanupPending = true
            reportRecoveryCleanupFailure(
                "任务已经结束，但残留恢复记录无法清除；下次启动前请重试清理，已完成输出不会受影响",
                error: error
            )
        }
    }

    func reportRecoveryCleanupFailure(_ context: String, error: Error) {
        let message = "\(context)：\(error.localizedDescription)"
        recoveryRecordCleanupWarning = message
        alertMessage = message
        appendLog("[任务恢复] \(message)")
    }

    func reportRecoveryWorkDirectoryCleanupFailure(_ failures: [URL], context: String) {
        let message = cleanupFailureMessage(failures, prefix: context)
        recoveryWorkDirectoryWarning = message
        alertMessage = message
        appendLog("[任务恢复] \(message)")
    }

    func cleanupFailureMessage(_ failures: [URL], prefix: String) -> String {
        let paths = failures.prefix(3).map(\.path).joined(separator: "\n")
        let remainder = failures.count > 3 ? "\n另有 \(failures.count - 3) 个目录" : ""
        return "\(prefix)（\(failures.count) 个）：\n\(paths)\(remainder)"
    }
}
