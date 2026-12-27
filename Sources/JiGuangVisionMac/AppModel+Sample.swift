import Foundation
import JiGuangVisionCore

/// Trying the current settings on a few seconds of the browsed video.
extension AppModel {
    static let sampleSeconds = 5.0

    /// A batch always has a running queue; a sample never does.
    var isRunningSample: Bool { isProcessing && runningQueue == nil }

    var canStartSample: Bool {
        guard !mode.expectsImages, let input = browsingURL, selectedFiles.contains(input), browsingVideoDuration != nil else { return false }
        return isReadyForProcessing && !isTaskConfigurationFrozen
            && options.validationIssue(for: mode, inputs: [input]) == nil
    }

    /// Processes the seconds after the picture on the canvas. The queue, the
    /// settings and the ranges are never touched, so nothing has to be put
    /// back when the sample ends, fails or is cancelled. It is no batch: it
    /// has no recovery record, and no completion action follows it.
    func startSample() {
        guard canStartSample, let input = browsingURL, let duration = browsingVideoDuration else { return }
        cancelCompletionAction()
        let mode = mode
        var options = options
        // Near the end the last seconds are used, not just what is left.
        let start = max(0, min(browsingVideoTime, duration - Self.sampleSeconds))
        options.setVideoRange(VideoRange(start: start, end: start + Self.sampleSeconds), for: input)
        options.outputNaming.suffix = "-试做"
        if options.outputNaming.preserveFolderStructure { options.outputNaming.folderRoots = folderRoots }
        var sampleOptions = options.processingOptions(for: [input])
        sampleOptions.resumeVideoSegments = false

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
                let outputs = try await processor.process(
                    inputs: [input],
                    mode: mode,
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
                self.sampleOutputs.formUnion(outputs.map(\.standardizedFileURL))
                self.live.progress = 1
                self.live.stage = "试做完成"
                self.live.stageDetail = outputs.first?.lastPathComponent ?? ""
                self.selectedCompletedOutput = outputs.first?.standardizedFileURL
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
            self.completionAction = .none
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
