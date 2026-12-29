import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

// Starting, retrying and cancelling runs, and applying their progress.
extension AppModel {
    func start() {
        if isRetryingFailedQueue && !hasPreparedSessionIdentity {
            retryFailed()
            return
        }
        Task { @MainActor in
            if await self.beginProcessing(preservingCompletedOutputs: self.preservesRecoveredOutputsOnNextStart) {
                self.preservesRecoveredOutputsOnNextStart = false
            }
        }
    }

    var retryPlan: FailedRetryPlan? {
        guard !isProcessing, !isScanningFiles else { return nil }
        return FailedRetryPlan(queue: currentQueue, failures: failedItems, mode: mode)
    }

    var canRetryFailed: Bool {
        guard isReadyForProcessing, let retryPlan else { return false }
        return queuePreflightIssue(inputs: retryPlan.inputs) == nil
    }

    func retryFailed() {
        if hasPreparedSessionIdentity {
            // Never replace a prepared continuation with the subset that
            // happened to fail before cancellation.
            start()
            return
        }
        Task { @MainActor in
            guard let plan = self.retryPlan else { return }
            await self.beginProcessing(retry: plan, preservingCompletedOutputs: true)
        }
    }

    func finishProcessingQueue(failures: [BatchProcessingFailure] = []) {
        if let activeRetryPlan = runningQueue?.session.retryPlan ?? activeRetryPlan {
            let remaining = activeRetryPlan.remainingQueue(after: failures)
            self.activeRetryPlan = nil
            var locks = remaining.locks
            let failed = failures.map(\.input)
            for input in failed { locks.assign(queuePresetLocks[input], to: [input]) }
            let scanned = folderDiscoveredInputPaths.intersection(failed.map { $0.standardizedFileURL.path })
            selectedFiles = remaining.files
            queuePresetLocks = locks
            browsingURL = remaining.browsingURLAfterRetry(reconciled: browsingURL)
            folderDiscoveredInputPaths = remaining.folderDiscoveredInputPaths.union(scanned)
            queueSelection = Set([browsingURL].compactMap { $0 })
        } else {
            selectedFiles = failures.map(\.input)
            retainFolderDiscoveryMarkersForCurrentQueue()
        }
    }

    @discardableResult
    func beginProcessing(retry: FailedRetryPlan? = nil, preservingCompletedOutputs: Bool,
                         reviewRanges: [URL: [VideoRange]] = [:]) async -> Bool {
        await historyRecoveryTask?.value
        let inputs = retry?.inputs ?? selectedFiles
        guard isReadyForProcessing, !inputs.isEmpty else { return false }
        let watched = currentWatchClaim
        let selectedMode = watched?.configuration.preset.mode ?? mode
        if watched == nil, !selectedMode.expectsImages, let edit = pendingVideoRangeEdit, inputs.contains(edit.input),
           edit.original == options.videoRanges(for: edit.input), !isTaskConfigurationFrozen {
            commitVideoRanges(edit.updated, for: edit.input)
        }
        if watched == nil, !selectedMode.expectsImages, let invalidVideoRangeInput, inputs.contains(invalidVideoRangeInput) {
            alertMessage = "请先修正处理范围，或清除无效的区间标记。"
            return false
        }
        var taskOptions = watched?.configuration.options ?? queueOptionsWithRoots
        if watched == nil {
            for (input, ranges) in reviewRanges { taskOptions.setVideoRanges(ranges, for: input) }
        }
        let recipe = taskOptions
        let locks = queuePresetLocks.keeping(inputs)
        var executionOptions = recipe
        executionOptions.resumeVideoSegments = !selectedMode.expectsImages
        let preflight: MediaProcessor.QueuePreflight
        do {
            preflight = try processor.preflightQueue(inputs: inputs, locks: locks, mode: selectedMode,
                                                       options: executionOptions,
                                                       revision: restoredSessionPendingTakeover?.queueRevision ?? 0)
        } catch {
            if watchFolder.run != nil {
                finishWatchFolderRun(startIssue: error.localizedDescription)
                return false
            }
            alertMessage = "无法开始处理，\(error.localizedDescription)"
            return false
        }
        cancelCompletionAction()
        let resumedSession = restoredSessionPendingTakeover.flatMap { restored in
            interruptedSession?.identifier == restored.identifier ? restored : nil
        }
        if let resumedSession {
            for input in inputs {
                do {
                    guard try ProcessingSessionStore.readableRegularFileExists(at: input) else {
                        reportTakeoverPreflightFailure("待恢复素材已不存在", path: input)
                        return false
                    }
                } catch {
                    reportTakeoverPreflightFailure("待恢复素材暂时不可读", path: input, error: error)
                    return false
                }
            }
            for output in completedOutputs {
                do {
                    guard try ProcessingSessionStore.readableRegularFileExists(at: output) else {
                        reportTakeoverPreflightFailure("已完成输出在接管前已不存在", path: output)
                        return false
                    }
                } catch {
                    reportTakeoverPreflightFailure("已完成输出在接管前暂时不可读", path: output, error: error)
                    return false
                }
            }
            do {
                isCleaningRecoveryArtifacts = true
                defer { isCleaningRecoveryArtifacts = false }
                await stopVideoRecoveryCheck()
                let cleanupFailures = try await recoveryStoreWork {
                    try watched?.verifyForProcessing()
                    return try $0.prepareSessionForResume(resumedSession, preserveVideoCheckpoints: !selectedMode.expectsImages)
                }
                guard cleanupFailures.isEmpty else {
                    reportRecoveryWorkDirectoryCleanupFailure(
                        cleanupFailures,
                        context: "恢复任务尚未开始；旧暂存目录无法安全清理，恢复记录与卡片均已保留"
                    )
                    return false
                }
            } catch {
                reportRecoveryCleanupFailure(
                    "恢复任务尚未开始；无法验证或准备原恢复记录，记录与卡片均已保留",
                    error: error
                )
                return false
            }
        }

        let existingOutputs = resumedSession == nil
            ? (preservingCompletedOutputs ? completedOutputs : [])
            : completedOutputs
        let retryContext = resumedSession?.retryPlan ?? retry
        activeProcessingSession = PendingProcessingSession(
            identifier: resumedSession?.identifier ?? watched?.identifier ?? UUID(),
            startedAt: resumedSession?.startedAt ?? Date(),
            mode: selectedMode,
            options: recipe,
            remainingInputs: inputs,
            completedOutputs: existingOutputs,
            publishedVideoRanges: resumedSession?.publishedVideoRanges ?? [],
            workDirectories: resumedSession?.workDirectories ?? [],
            presetLocks: locks,
            retryPlan: retryContext,
            queueRevision: resumedSession?.queueRevision ?? 0
        )
        recoverySnapshotNeedsRewrite = false
        recoveryCleanupPending = false
        guard persistActiveProcessingSession(
            failureContext: "无法创建任务恢复记录，处理没有开始"
        ) else {
            self.activeProcessingSession = nil
            recoverySnapshotNeedsRewrite = false
            live.stage = "无法开始处理"
            live.stageDetail = "请解决恢复记录写入问题后重试"
            return false
        }
        if !preservingCompletedOutputs || lastAttemptedDiagnosticInputs == nil {
            lastAttemptedDiagnosticInputs = DiagnosticPrivacy.summarizeInputs(
                inputs,
                totalCount: inputs.count + existingOutputs.count
            )
        }
        if resumedSession != nil {
            interruptedSession = nil
            videoSegmentRecoverySummary = nil
            restoredSessionPendingTakeover = nil
            takeoverPreflightFailed = false
        } else {
            if retry != nil { closePreview() }
        }
        activeRetryPlan = retryContext
        continuationSavePending = false
        preservesSessionForTermination = false
        recoveryRecordCleanupWarning = nil
        let history = QueueHistoryWriter(store: historyStore, ffprobe: toolStatus.ffprobe)
        let queue = RunningQueue(session: activeProcessingSession!, store: processingSessionStore,
                                 onCommit: watchFolder.commitHandler(history, session: activeProcessingSession!))
        activeQueuePolicy = energySaving ? .energySaving : .standard
        runningQueue = queue
        startedInputs = []
        isProcessing = true
        isPaused = false
        completionCounts = CompletionBadge(total: inputs.count)
        completionNotifier.batchStarted()
        completionNotifier.updateBadge(remaining: completionCounts.remaining)
        beginProcessingActivity()
        live.progress = 0
        activeVideoSegmentSummary = nil
        live.stage = "准备处理"
        live.stageDetail = inputs.first?.lastPathComponent ?? ""
        live.logLines.removeAll()
        if !preservingCompletedOutputs {
            completedOutputs.removeAll()
            completedOutputPaths.removeAll(keepingCapacity: true)
        }
        let review = beginBatchReview()
        failedItems.removeAll()
        terminalDiagnosticFailure = nil
        softwareEncoderFallbackDecision = nil
        let progressMailbox = ProgressUpdateMailbox()
        activeProgressMailbox = progressMailbox

        processingTask = Task(priority: activeQueuePolicy.priority) { [weak self] in
            guard let self else { return }
            var finishedWithFailures: Bool?
            var receivedReport = false
            // Do not drop the last durable copy of a commit before history
            // has consumed it. The queue must be sealed even if metadata
            // loading threw before processQueue took ownership.
            @MainActor func finishHistory() async {
                queue.seal()
                self.isFinishingQueue = true
                if let issue = await history.finish() {
                    self.appendLog(issue)
                    self.alertMessage = issue
                }
            }
            do {
                if let watched { try await Task.detached(priority: .utility) { try watched.verifyForProcessing() }.value }
                let sourceSizes = selectedMode.expectsImages
                    ? try await WorkspaceImageMetadata.shared.sourceSizes(for: inputs) : [:]
                let report = try await processor.processQueue(
                    queue,
                    mode: selectedMode,
                    options: executionOptions,
                    policy: activeQueuePolicy,
                    preflight: preflight,
                    encoderFallbackHandler: { [weak self] request in
                        guard watched == nil || resumedSession != nil else { return false }
                        guard let self else { return false }
                        return await self.confirmSoftwareEncoderFallback(request)
                    },
                    recoveryCheckpointHandler: { change in
                        // This synchronous append is the durable acknowledgement
                        // for a work-directory intent or committed output. Core
                        // does not create/clean the directory or return from the
                        // output commit boundary until this call succeeds.
                        try queue.record(change)
                    }
                ) { [weak self] update in
                    review.record(update)
                    let shouldScheduleDrain = progressMailbox.submit(update)
                    let requiresImmediateDrain: Bool
                    switch update.kind {
                    case .completedFile, .failedFile, .workingDirectory:
                        requiresImmediateDrain = true
                    case .stage, .log:
                        requiresImmediateDrain = false
                    }
                    guard shouldScheduleDrain || requiresImmediateDrain else { return }
                    Task { [weak self] in
                        if !requiresImmediateDrain {
                            try? await Task.sleep(for: .milliseconds(33))
                        }
                        await self?.drainProgressUpdates(from: progressMailbox)
                    }
                }
                self.drainProgressUpdates(from: progressMailbox)
                self.captureBatchReview(review.finish(report: report, session: queue.session))
                receivedReport = true
                await finishHistory()
                self.completedOutputs = Array(Set(existingOutputs + self.completedOutputs + report.outputs)).sorted {
                    $0.path.localizedStandardCompare($1.path) == .orderedAscending
                }
                self.completedOutputPaths = Set(self.completedOutputs.map { $0.standardizedFileURL.path })
                let hasDeferredInputs = self.activeRetryPlan?.coversQueue == false
                if selectedMode.expectsImages {
                    let effectiveLocks = self.queuePresetLocks
                    let results = await Task.detached(priority: activeQueuePolicy.priority) {
                        report.completions.map { completion in
                            let effective = effectiveLocks.recipe(for: completion.input, mode: selectedMode, options: recipe)
                            let executionSizing = effective.options.imageOutputSizing
                            let executionScale = effective.options.scale
                            let source = sourceSizes[completion.input]
                                ?? ComparisonImagePipeline.pixelSize(at: completion.input)
                            let region = source.map {
                                ImageTargetPlan.plan(sourceWidth: $0.width, sourceHeight: $0.height,
                                    sizing: executionSizing, scale: executionScale,
                                    crop: effective.options.photoAdjustments.crop).normalizedSourceRegion
                            } ?? CGRect(x: 0, y: 0, width: 1, height: 1)
                            return ImageResult(input: completion.input, output: completion.output,
                                sizing: executionSizing, sourceRegion: region, completedAt: Date(),
                                sourceSize: source, outputSize: ComparisonImagePipeline.pixelSize(at: completion.output),
                                reviewModelTitle: Self.reviewModelTitle(effective.options))
                        }
                    }.value
                    self.imageResults.append(contentsOf: results)
                    if report.failures.isEmpty, !results.isEmpty, !hasDeferredInputs, watched == nil {
                        self.selectedImageResultID = results.first?.id
                        self.showsImageResults = true
                    } else if self.selectedImageResultID == nil {
                        self.selectedImageResultID = results.first?.id
                    }
                }
                if !selectedMode.expectsImages, !report.failures.isEmpty,
                   await Task.detached(priority: .utility, operation: { queue.session.hasPendingVideoProgress() }).value {
                    // Preserve the cursor even across relaunch after a media
                    // failure. The next retry must skip the committed prefix.
                    await self.applyInterruptedSessionState(terminalStage: "视频处理已暂停",
                                                            failureDetail: report.failures.first?.message)
                    self.failedItems = report.failures
                } else {
                    self.failedItems = report.failures
                    self.finishProcessingQueue(failures: report.failures)
                    self.live.progress = 1
                    if report.failures.isEmpty {
                        self.live.stage = hasDeferredInputs ? "重试完成" : "全部完成"
                        self.live.stageDetail = hasDeferredInputs
                            ? "还有 \(self.selectedFiles.count) 个素材未参与本次重试，已留在队列中"
                            : "累计完成 \(self.completedOutputs.count) 个文件"
                    } else if report.outputs.isEmpty {
                        self.live.stage = "本批文件均未完成"
                        self.live.stageDetail = "\(report.failedCount) 个失败；可展开原因后只重试失败项"
                    } else {
                        self.live.stage = "批量处理完成，部分文件失败"
                        self.live.stageDetail = "成功 \(report.succeededCount) 个，失败 \(report.failedCount) 个"
                    }
                    self.appendLog("[批量汇总] 尝试 \(report.attemptedCount) 个，成功 \(report.succeededCount) 个，失败 \(report.failedCount) 个")
                    if !self.preservesSessionForTermination { self.announceTerminalState() }
                    self.notifyBatchFinished(report.failures.isEmpty ? .succeeded : .failed)
                    finishedWithFailures = !report.failures.isEmpty
                    await self.finishActiveProcessingSession()
                }
            } catch is CancellationError {
                self.drainProgressUpdates(from: progressMailbox)
                await finishHistory()
                await self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.cancelled {
                self.drainProgressUpdates(from: progressMailbox)
                await finishHistory()
                await self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.encoderFallbackDeclined {
                self.drainProgressUpdates(from: progressMailbox)
                await finishHistory()
                self.appendLog("硬件视频编码不可用，用户取消了本次 CPU 编码回退")
                await self.applyInterruptedSessionState(terminalStage: "任务已取消")
            } catch ProcessorError.recoveryCheckpointFailed(let change, let detail) {
                self.drainProgressUpdates(from: progressMailbox)
                // A completed change means the output rename has already
                // linearized. Fold it into memory before rewriting the full
                // snapshot so retry can never process that input again.
                self.applyRecoveryCheckpointChange(change)
                if case .completed(let input, _) = change,
                   self.activeProcessingSession?.nextVideoRange(for: input) == nil {
                    // Commit succeeded, but the checkpoint error prevented
                    // the normal completedFile event from being emitted.
                    self.completionCounts.receive(ProgressUpdate(fraction: 0, stage: "", kind: .completedFile))
                    self.completionNotifier.updateBadge(remaining: self.completionCounts.remaining)
                }
                let technicalDetail = ProcessorError.recoveryCheckpointFailed(
                    change: change,
                    detail: detail
                ).localizedDescription
                let safeSummary = DiagnosticPrivacy.safeFailureSummary(technicalDetail)
                self.terminalDiagnosticFailure = technicalDetail
                self.alertMessage = "\(safeSummary)\n\n已立即停止后续文件；完整技术信息已保留在折叠的处理日志中。"
                self.appendLog(technicalDetail)
                // Even when this was the final input, never enter the
                // remaining-is-empty cleanup branch until a full snapshot has
                // replaced the failed journal append. Otherwise a crash during
                // record cleanup could resurrect the just-committed input.
                let repaired = self.persistActiveProcessingSession(
                    failureContext: "恢复检查点写入失败，且无法改写包含已发布输出的完整续跑点"
                )
                await finishHistory()
                if repaired {
                    await self.applyInterruptedSessionState(
                        terminalStage: "处理已暂停",
                        failureDetail: safeSummary
                    )
                } else {
                    self.restoredSessionPendingTakeover = nil
                    self.preservesRecoveredOutputsOnNextStart = false
                    self.continuationSavePending = true
                    let completedCount = self.completedOutputs.count
                    let remainingCount = self.activeProcessingSession?.remainingInputs.count ?? 0
                    self.live.stage = "续跑点尚未保存"
                    self.live.stageDetail = "已完成 \(completedCount) 个，仍有 \(remainingCount) 个；请重试保存后再继续"
                    if !self.preservesSessionForTermination { self.announceTerminalState() }
                    self.notifyBatchFinished(.interrupted)
                }
            } catch {
                self.drainProgressUpdates(from: progressMailbox)
                await finishHistory()
                if let processorError = error as? ProcessorError,
                   case .missingTools = processorError {
                    self.refreshTools()
                }
                let technicalDetail = error.localizedDescription
                let safeSummary = DiagnosticPrivacy.safeFailureSummary(technicalDetail)
                self.terminalDiagnosticFailure = technicalDetail
                self.alertMessage = "\(safeSummary)\n\n完整技术信息已保留在折叠的处理日志中。"
                self.appendLog(technicalDetail)
                await self.applyInterruptedSessionState(
                    terminalStage: "处理已暂停",
                    failureDetail: safeSummary
                )
            }
            if self.isPaused { self.processor.resume() }
            if !receivedReport {
                self.captureBatchReview(review.finish(report: nil, session: queue.session,
                    interrupted: self.terminalDiagnosticFailure != nil || self.continuationSavePending))
            }
            self.finishReviewRetry()
            self.isProcessing = false
            self.isFinishingQueue = false
            self.isPaused = false
            self.processingTask = nil
            self.activeProgressMailbox = nil
            self.runningQueue = nil
            self.activeQueuePolicy = .standard
            self.startedInputs = []
            self.activeVideoSegmentSummary = nil
            self.endProcessingActivity()
            self.finishWatchFolderRun()
            // The choice belongs to this batch, however it ended.
            let completionAction = self.completionAction
            self.completionAction = .none
            if let finishedWithFailures {
                self.scheduleCompletionAction(completionAction, hasFailures: finishedWithFailures)
            }
            if !self.isTaskConfigurationFrozen && !self.selectedFiles.isEmpty {
                self.refreshModelRecommendation()
            }
        }
        return true
    }

    /// Every configuration mutator passes through here, so controls outside
    /// the disabled settings form (such as the recommendation panel) cannot
    /// change the saved options while a run uses an earlier snapshot.
    func allowTaskConfigurationEditing() -> Bool {
        guard !isWaitingForTermination, !isCleaningRecoveryArtifacts else { return false }
        guard !isProcessing else {
            alertMessage = "任务正在处理，处理设置已锁定。请等待完成或先取消任务。"
            return false
        }
        guard !isTaskConfigurationFrozen else {
            alertMessage = continuationSavePending
                ? "最新续跑点尚未保存。请先点击“重试保存续跑点”，避免已完成素材被重复处理。"
                : "当前队列是已暂停任务的安全续跑点。请直接继续，或先选择“放弃剩余任务”再创建新任务。"
            return false
        }
        return true
    }

    func notifyBatchFinished(_ outcome: CompletionBadge.Outcome) {
        completionNotifier.batchFinished(outcome, counts: completionCounts,
            preservingSessionForTermination: preservesSessionForTermination)
    }

    func announceTerminalState() {
        let message = live.stageDetail.isEmpty ? live.stage : "\(live.stage)。\(live.stageDetail)"
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    func confirmSoftwareEncoderFallback(_ request: EncoderFallbackRequest) -> Bool {
        if let decision = softwareEncoderFallbackDecision { return decision }

        let failedChecks = request.failedHardwareChecks
            .map { "• \($0)" }
            .joined(separator: "\n")
        let decision = dialogs.choose(AppDialog(
            style: .warning,
            message: "Apple 硬件编码未通过预检",
            detail: """
            目标视频：\(request.targetSize.description)（\(request.requestedCodec.title)）

            未通过的硬件预检：
            \(failedChecks)

            可以仅为本次任务改用 \(request.softwareEncoderTitle)。处理会更慢、耗电可能增加，但不会修改已保存的编码设置。
            """,
            buttons: ["仅本次改用 CPU", "取消任务"]
        )) == 0
        softwareEncoderFallbackDecision = decision
        return decision
    }

    func cancel() {
        guard isProcessing, !isWaitingForTermination, runningQueue?.isSealed != true,
              processingTask?.isCancelled != true else { return }
        preservesSessionForTermination = false
        if runningQueue != nil { isFinishingQueue = true }
        isPaused = false
        processor.cancel()
        processingTask?.cancel()
        live.stage = "正在取消…"
    }

    /// Starts the countdown for the action chosen for the batch that just ended.
    func scheduleCompletionAction(_ action: CompletionAction, hasFailures: Bool) {
        cancelCompletionAction()
        guard CompletionActionPlanner.allows(action, hasFailures: hasFailures) else { return }
        pendingCompletionAction = action
        completionActionRemainingSeconds = CompletionActionPlanner.countdownSeconds
        completionActionTask = Task { [weak self] in
            while let self, self.completionActionRemainingSeconds > 0 {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self.completionActionRemainingSeconds -= 1
            }
            guard let self, !Task.isCancelled else { return }
            self.cancelCompletionAction()
            guard !self.isProcessing, !self.isGeneratingPreview, !self.isInstallingGenerativeModels,
                  !self.isScanningFiles, !self.isWaitingForTermination, self.completionActionEnvironmentIsIdle() else {
                self.appendLog("应用仍在工作，没有执行“\(action.title)”")
                return
            }
            self.completionActionExecutor(action)
        }
    }

    func cancelCompletionAction() {
        completionActionTask?.cancel()
        completionActionTask = nil
        if completionActionRemainingSeconds != 0 { completionActionRemainingSeconds = 0 }
        if pendingCompletionAction != .none { pendingCompletionAction = .none }
    }

    func updateQueueTotal(by count: Int) {
        guard count != 0 else { return }
        let completedShare = live.progress * Double(completionCounts.total)
        completionCounts.changeTotal(by: count)
        completionNotifier.updateBadge(remaining: completionCounts.remaining)
        live.progress = min(1, completedShare / Double(max(1, completionCounts.total)))
    }

    func togglePause() {
        guard isProcessing, !isWaitingForTermination, runningQueue?.isSealed != true,
              processingTask?.isCancelled != true else { return }
        isPaused.toggle()
        runningQueue?.setTimingPaused(isPaused)
        if isPaused {
            processor.pause()
            // Nothing runs while paused, so the Mac may sleep.
            endProcessingActivity()
            live.stage = "已暂停"
            live.stageDetail = "继续后从原处接着处理"
        } else {
            beginProcessingActivity()
            live.stage = "继续处理"
            live.stageDetail = ""
            processor.resume()
        }
    }

    func beginProcessingActivity() {
        endProcessingActivity()
        processingActivity = ProcessInfo.processInfo.beginActivity(
            options: activeQueuePolicy == .energySaving
                ? [.background, .idleSystemSleepDisabled] : [.userInitiated, .idleSystemSleepDisabled],
            reason: "JiGuang Vision 正在处理图片或视频"
        )
    }

    func drainProgressUpdates(from mailbox: ProgressUpdateMailbox) {
        receive(mailbox.drain())
    }

    func receive(_ updates: [ProgressUpdate]) {
        guard !updates.isEmpty else { return }
        // Rows of started inputs lose their move and remove controls.
        if let active = runningQueue?.activeInputs, active != startedInputs { startedInputs = active }
        var newLogEntries: [String] = []

        for update in updates {
            if let segment = update.videoSegments, let input = update.input, !isRunningSample {
                let position = update.videoRange.map { "\($0.title) · " } ?? ""
                activeVideoSegmentSummary = "《\(input.lastPathComponent)》\(position)\(segment.activeSummary)"
                if update.fraction > live.progress { live.progress = update.fraction }
            }
            if update.kind == .completedFile || update.kind == .failedFile { activeVideoSegmentSummary = nil }
            switch update.kind {
            case .stage:
                if let sample = update.aiCostSample { aiCalibration.record(sample) }
                if update.fraction > 0, update.fraction > live.progress { live.progress = update.fraction }
                guard !isPaused, processingTask?.isCancelled != true else { continue }
                if live.stage != update.stage { live.stage = update.stage }
                if !update.detail.isEmpty, live.stageDetail != update.detail { live.stageDetail = update.detail }
            case .log:
                newLogEntries.append("[\(update.stage)] \(update.detail)")
            case .completedFile:
                if update.finishesInput {
                    completionCounts.receive(update)
                    completionNotifier.updateBadge(remaining: completionCounts.remaining)
                }
                newLogEntries.append("[完成] \(update.detail)")
                if !isRunningSample, let input = update.input {
                    applyRecoveryCheckpointChange(.completed(
                        input: input,
                        output: URL(fileURLWithPath: update.detail)
                    ))
                }
            case .failedFile:
                completionCounts.receive(update)
                completionNotifier.updateBadge(remaining: completionCounts.remaining)
                newLogEntries.append("[失败] \(update.detail)")
            case .workingDirectory:
                guard !isRunningSample else { continue }
                applyRecoveryCheckpointChange(.workDirectory(
                    URL(fileURLWithPath: update.detail)
                ))
            }
        }
        if completionCounts.total > 0 {
            let done = completionCounts.completed + completionCounts.failed
            let floor = Double(done) / Double(completionCounts.total)
            if floor > live.progress { live.progress = floor }
        }
        appendLogs(newLogEntries)
        if recoverySnapshotNeedsRewrite {
            _ = persistActiveProcessingSession(
                failureContext: "无法更新任务恢复记录；当前任务仍在运行，请勿强制退出"
            )
        }
    }

    func endProcessingActivity() {
        if let processingActivity {
            ProcessInfo.processInfo.endActivity(processingActivity)
            self.processingActivity = nil
        }
    }

    func appendLog(_ text: String) {
        appendLogs([text])
    }

    func appendLogs(_ entries: [String]) {
        let newLines = entries.flatMap { text in
            text.split(whereSeparator: { $0.isNewline }).map(String.init)
        }
        guard !newLines.isEmpty else { return }
        var lines = live.logLines
        if newLines.count >= 800 {
            lines = Array(newLines.suffix(800))
        } else {
            let overflow = max(0, lines.count + newLines.count - 800)
            if overflow > 0 { lines.removeFirst(overflow) }
            lines.append(contentsOf: newLines)
        }
        live.logLines = lines
    }
}
