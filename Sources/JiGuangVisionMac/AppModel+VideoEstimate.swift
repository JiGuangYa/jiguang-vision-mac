import Foundation
import JiGuangVisionCore

extension AppModel {
    var initialProcessingEstimateSeconds: Double? {
        guard queuePresetLocks.isEmpty else { return nil }
        let estimate = mode.expectsImages ? imageQueueTimeEstimate : videoQueueTimeEstimate
        let computing = mode.expectsImages ? imageWorkloadTask != nil : videoWorkloadTask != nil
        return estimate?.seconds(
            selected: selectedFiles, queued: runningQueue?.unstartedInputs, mode: mode,
            options: options, tools: toolStatus, computing: computing, retrying: activeRetryPlan != nil
        )
    }

    /// Recomputes the AI upscaling estimate for the queued videos. Metadata is
    /// read once per file with ffprobe; speeds come from this Mac's
    /// measurements when present, otherwise from the reference table.
    func refreshVideoUpscaleEstimate() {
        videoWorkloadTask?.cancel()
        videoWorkloadTask = nil
        videoQueueTimeEstimate = nil
        guard !isProcessing || !queuePresetLocks.isEmpty else { return }
        guard !mode.expectsImages, queuePresetLocks.isEmpty, !selectedFiles.isEmpty,
              let ffprobe = toolStatus.ffprobe else {
            if videoUpscaleEstimate != nil { videoUpscaleEstimate = nil }
            if interpolationEstimateSeconds != nil { interpolationEstimateSeconds = nil }
            return
        }
        let mode = mode
        if videoUpscaleEstimate != nil { videoUpscaleEstimate = nil }
        if interpolationEstimateSeconds != nil { interpolationEstimateSeconds = nil }
        let files = Array(selectedFiles.prefix(QueueTimeEstimate.limit))
        let completeQueue = files.count == selectedFiles.count
        let options = options
        let input = browsingURL
        let ffmpeg = toolStatus.ffmpeg
        let calibration = aiCalibration
        let tools = toolStatus
        videoWorkloadTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            var workloads: [VideoWorkload] = []
            for url in files {
                guard !Task.isCancelled else { return }
                let estimate: VideoWorkload?
                let settings = options.videoInputHandling.geometry
                if settings != .init(), let ffmpeg {
                    guard let source = try? await WorkspaceVideoMetadata.shared.source(for: url, ffprobe: ffprobe, ffmpeg: ffmpeg),
                          let plan = try? await VideoGeometryInspection.shared.plan(input: url, probe: source.probe,
                              settings: settings, ffmpeg: ffmpeg) else { continue }
                    estimate = VideoWorkload(frameCount: source.probe.frameCount, width: plan.width,
                                             height: plan.height, duration: source.probe.duration)
                } else {
                    estimate = await WorkspaceVideoMetadata.shared.workload(
                        for: url, ffprobe: ffprobe, inspectingWith: url == input ? ffmpeg : nil)
                }
                if let workload = estimate {
                    let ranges = options.videoRanges(for: url)
                    if !ranges.isEmpty, workload.duration <= 0 ||
                        VideoRangeSelection.issue(ranges, duration: workload.duration) != nil { continue }
                    if ranges.count <= 1 { workloads.append(workload.limited(to: ranges.first)) }
                    else {
                        let clips = ranges.map { workload.limited(to: $0) }
                        workloads.append(VideoWorkload(frameCount: clips.reduce(0) { $0 + $1.frameCount },
                            width: workload.width, height: workload.height, duration: clips.reduce(0) { $0 + $1.duration }))
                    }
                }
            }
            guard !Task.isCancelled else { return }
            let (estimate, interpolation) = await Task.detached(priority: .utility) { [workloads] in
                let upscale = mode.performsUpscale ? VideoUpscaleEstimate.summary(
                    for: workloads, options: options, tools: tools, measured: calibration.secondsPerInputMegapixel
                ) : nil
                return (upscale, VideoUpscaleEstimate.interpolationSeconds(
                    for: workloads, mode: mode, options: options, report: calibration.benchmarkReport
                ))
            }.value
            guard !Task.isCancelled, let self else { return }
            let complete = completeQueue && workloads.count == files.count
            if complete {
                self.videoQueueTimeEstimate = QueueTimeEstimate(
                    inputs: files, mode: mode, options: options, tools: tools,
                    workloads: workloads, upscale: estimate, interpolation: interpolation
                )
            }
            if self.videoUpscaleEstimate != estimate { self.videoUpscaleEstimate = estimate }
            let displayed = complete ? interpolation : nil
            if self.interpolationEstimateSeconds != displayed { self.interpolationEstimateSeconds = displayed }
            self.videoWorkloadTask = nil
        }
    }

    /// Switches video upscaling to the fast animation model.
    func useFastVideoModel() {
        guard !mode.expectsImages, allowTaskConfigurationEditing() else { return }
        options.model = .anime
    }

    /// Whether to suggest the fast model: the selected one is at least twice
    /// as slow and the queue would take ten minutes or more.
    var suggestsFastVideoModel: Bool {
        guard options.customModelName == nil, options.model != .anime, let estimate = videoUpscaleEstimate,
              let fast = estimate.fastModelSeconds else { return false }
        return estimate.seconds >= 600 && fast * 2 <= estimate.seconds
    }
}
