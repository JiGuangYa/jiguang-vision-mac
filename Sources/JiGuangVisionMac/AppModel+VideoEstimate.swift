import Foundation
import JiGuangVisionCore

extension AppModel {
    var initialProcessingEstimateSeconds: Double? {
        if mode.expectsImages {
            return imageWorkloadTask == nil && activeRetryPlan == nil ? imageUpscaleEstimate?.seconds : nil
        }
        return videoQueueTimeEstimate?.seconds(
            selected: selectedFiles, queued: runningQueue?.unstartedInputs, mode: mode,
            options: options, tools: toolStatus, computing: videoWorkloadTask != nil, retrying: activeRetryPlan != nil
        )
    }

    /// Recomputes the AI upscaling estimate for the queued videos. Metadata is
    /// read once per file with ffprobe; speeds come from this Mac's
    /// measurements when present, otherwise from the reference table.
    func refreshVideoUpscaleEstimate() {
        videoWorkloadTask?.cancel()
        videoWorkloadTask = nil
        videoQueueTimeEstimate = nil
        guard !isProcessing else { return }
        guard !mode.expectsImages, !selectedFiles.isEmpty,
              let ffprobe = toolStatus.ffprobe else {
            if videoUpscaleEstimate != nil { videoUpscaleEstimate = nil }
            if interpolationEstimateSeconds != nil { interpolationEstimateSeconds = nil }
            return
        }
        let mode = mode
        if !mode.performsUpscale, videoUpscaleEstimate != nil { videoUpscaleEstimate = nil }
        if !mode.performsInterpolation, interpolationEstimateSeconds != nil { interpolationEstimateSeconds = nil }
        let files = Array(selectedFiles.prefix(VideoQueueTimeEstimate.limit))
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
                if let workload = await WorkspaceVideoMetadata.shared.workload(
                    for: url, ffprobe: ffprobe, inspectingWith: url == input ? ffmpeg : nil
                ) {
                    workloads.append(workload.limited(to: options.videoRange(for: url)))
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
            if completeQueue {
                self.videoQueueTimeEstimate = VideoQueueTimeEstimate(
                    inputs: files, mode: mode, options: options, tools: tools,
                    workloads: workloads, upscale: estimate, interpolation: interpolation
                )
            }
            if self.videoUpscaleEstimate != estimate { self.videoUpscaleEstimate = estimate }
            if self.interpolationEstimateSeconds != interpolation { self.interpolationEstimateSeconds = interpolation }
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
