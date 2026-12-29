import Foundation
import JiGuangVisionCore

/// Trying the current settings on a few seconds of the browsed video.
extension AppModel {
    /// A batch always has a running queue; a sample never does.
    var isRunningSample: Bool { isProcessing && runningQueue == nil }

    var canStartSample: Bool {
        guard !mode.expectsImages, let input = browsingURL, selectedFiles.contains(input), browsingVideoDuration != nil else { return false }
        return !isTaskConfigurationFrozen && isReadyForProcessing && VideoSamplePlan.durations.contains(sampleSeconds)
            && queuePreflightIssue(inputs: [input]) == nil
    }

    /// Processes the seconds after the picture on the canvas. The queue, the
    /// settings and the ranges are never touched, so nothing has to be put
    /// back when the sample ends, fails or is cancelled. It is no batch: it
    /// has no recovery record, and no completion action follows it.
    func startSample() {
        guard canStartSample, let input = browsingURL else { return }
        cancelCompletionAction()
        sampleComparison.close()
        let recipe = queuePresetLocks.recipe(for: input, mode: mode, options: queueOptionsWithRoots)
        let cursor = browsingVideoTime
        let seconds = sampleSeconds

        isProcessing = true
        isPaused = false
        completionCounts = CompletionBadge(total: 1)
        completionNotifier.batchStarted()
        completionNotifier.updateBadge(remaining: 1)
        beginProcessingActivity()
        live.progress = 0
        live.stage = "准备试做"
        live.stageDetail = input.lastPathComponent
        live.logLines.removeAll()
        terminalDiagnosticFailure = nil
        softwareEncoderFallbackDecision = nil
        let mailbox = ProgressUpdateMailbox()
        activeProgressMailbox = mailbox

        processingTask = Task { [weak self] in
            guard let self else { return }
            do {
                let source = try await processor.probeForVideoSample(input)
                try Task.checkCancellation()
                var sampleOptions = recipe.options.scopedToQueueInputs([input])
                guard let ffmpeg = toolStatus.ffmpeg else { throw ProcessorError.missingTools("缺少 FFmpeg") }
                let geometry = try await processor.resolveVideoGeometry(input, probe: source,
                    settings: sampleOptions.videoInputHandling.geometry, ffmpeg: ffmpeg)
                let plan = try VideoSamplePlan(probe: source, cursor: cursor, seconds: seconds, mode: recipe.mode,
                                               options: sampleOptions, geometry: geometry)
                // Pin this scan in the temporary trial recipe only. The
                // comparison player uses exactly the same oriented rectangle.
                if let geometry { sampleOptions.videoInputHandling.geometry.crop = .margins(geometry.margins) }
                sampleOptions.setVideoRange(plan.range, for: input)
                sampleOptions.outputNaming.suffix = "-试做\(seconds)秒"
                sampleOptions.resumeVideoSegments = false
                let outputs = try await processor.process(
                    inputs: [input],
                    mode: recipe.mode,
                    options: sampleOptions,
                    encoderFallbackHandler: { [weak self] request in
                        await self?.confirmSoftwareEncoderFallback(request) ?? false
                    }
                ) { [weak self] update in
                    guard mailbox.submit(update) else { return }
                    Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(33))
                        await self?.drainProgressUpdates(from: mailbox)
                    }
                }
                self.drainProgressUpdates(from: mailbox)
                self.live.progress = 1
                self.live.stage = "试做完成"
                self.live.stageDetail = outputs.first?.lastPathComponent ?? ""
                if let output = outputs.first, !self.isWaitingForTermination, !Task.isCancelled {
                    self.sampleComparison.show(input: input, output: output, plan: plan, ffmpeg: self.toolStatus.ffmpeg)
                }
                self.notifyBatchFinished(.succeeded)
            } catch {
                self.drainProgressUpdates(from: mailbox)
                self.live.progress = 0
                self.finishFailedSample(error)
            }
            if !self.preservesSessionForTermination { self.announceTerminalState() }
            self.isProcessing = false
            self.isPaused = false
            self.processingTask = nil
            self.activeProgressMailbox = nil
            self.endProcessingActivity()
        }
    }

    private func finishFailedSample(_ error: Error) {
        switch error {
        case is CancellationError, ProcessorError.cancelled, ProcessorError.encoderFallbackDeclined:
            live.stage = "试做已取消"
            live.stageDetail = "队列和设置没有改变"
            notifyBatchFinished(.cancelled)
        default:
            if case ProcessorError.missingTools = error { refreshTools() }
            let summary = DiagnosticPrivacy.safeFailureSummary(error.localizedDescription)
            terminalDiagnosticFailure = error.localizedDescription
            live.stage = "试做没有完成"
            live.stageDetail = summary
            alertMessage = "试做没有完成：\(summary)"
            appendLog(error.localizedDescription)
            notifyBatchFinished(.interrupted)
        }
    }
}
