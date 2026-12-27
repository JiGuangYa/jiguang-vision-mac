import Foundation
import JiGuangVisionCore

extension AppModel {
    /// Recomputes the AI upscaling estimate for the queued videos. Metadata is
    /// read once per file with ffprobe; speeds come from this Mac's
    /// measurements when present, otherwise from the reference table.
    func refreshVideoUpscaleEstimate() {
        videoWorkloadTask?.cancel()
        guard !isProcessing else { return }
        guard !mode.expectsImages, mode.performsUpscale, !selectedFiles.isEmpty,
              let ffprobe = toolStatus.ffprobe else {
            videoUpscaleEstimate = nil
            return
        }
        let files = Array(selectedFiles.prefix(500))
        let options = self.options
        var known = videoWorkloads.filter { files.contains($0.key) }
        videoWorkloadTask = Task { [weak self] in
            for url in files where known[url] == nil {
                if Task.isCancelled { return }
                if let workload = await VideoUpscaleEstimate.workload(for: url, ffprobe: ffprobe) {
                    known[url] = workload
                }
            }
            guard !Task.isCancelled, let self else { return }
            self.videoWorkloads = known
            self.videoUpscaleEstimate = VideoUpscaleEstimate.summary(
                for: files.compactMap { url in known[url].map { $0.limited(to: options.videoRange(for: url)) } },
                options: options,
                measured: { self.aiCalibration.secondsPerInputMegapixel(for: $0) }
            )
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
