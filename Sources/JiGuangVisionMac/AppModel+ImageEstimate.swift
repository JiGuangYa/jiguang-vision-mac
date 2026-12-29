import Foundation
import JiGuangVisionCore

extension AppModel {
    func refreshUpscaleEstimates() {
        refreshImageUpscaleEstimate()
        refreshVideoUpscaleEstimate()
    }

    func refreshImageUpscaleEstimate() {
        imageWorkloadTask?.cancel()
        imageWorkloadTask = nil
        imageQueueTimeEstimate = nil
        guard !isProcessing || !queuePresetLocks.isEmpty else { return }
        guard mode.expectsImages, queuePresetLocks.isEmpty, options.imageEngine == .faithful,
              options.imageAIStrength > 0, !selectedFiles.isEmpty else {
            if imageUpscaleEstimate != nil { imageUpscaleEstimate = nil }
            return
        }
        let files = selectedFiles
        let options = options
        let calibration = aiCalibration
        let tools = toolStatus
        imageWorkloadTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            let workloads = await WorkspaceImageMetadata.shared.workloads(for: files)
            guard !Task.isCancelled else { return }
            let estimate = await Task.detached(priority: .utility) {
                ImageUpscaleEstimate.summary(for: workloads, options: options, tools: tools, measured: calibration.secondsPerInputMegapixel)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.imageQueueTimeEstimate = QueueTimeEstimate(inputs: files, options: options, tools: tools, image: estimate)
            if self.imageUpscaleEstimate != estimate { self.imageUpscaleEstimate = estimate }
            self.imageWorkloadTask = nil
        }
    }

    func useFastImageModel() {
        guard mode.expectsImages, !usesGenerativeImageEngine, !isProcessing,
              options.customModelName == nil, options.model != .photoFast,
              imageUpscaleEstimate?.suggestsFastModel == true, allowTaskConfigurationEditing() else { return }
        options.model = .photoFast
    }
}
