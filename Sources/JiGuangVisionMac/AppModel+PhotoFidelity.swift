import Foundation
import JiGuangVisionCore

extension AppModel {
    func setPhotoFocus(_ point: CGPoint, for input: URL) {
        guard canPointPhotoFocus(for: input), point.x.isFinite, point.y.isFinite else { return }
        var updated = options.photoAdjustments
        updated.crop.x = min(1, max(0, point.x))
        updated.crop.y = min(1, max(0, point.y))
        options.photoAdjustments = updated
    }

    func canPointPhotoFocus(for input: URL) -> Bool {
        mode.expectsImages && browsingURL == input && queuePresetLocks[input] == nil &&
            options.imageEngine == .faithful && options.photoAdjustments.crop.isActive &&
            options.photoAdjustments.crop.position == .focus && !isTaskConfigurationFrozen &&
            !isProcessing && !isGeneratingPreview && !isEditingImageProtection && !isScanningFiles &&
            !isInstallingGenerativeModels && !isWaitingForTermination && !isLoadingWorkspacePreview
    }

    var canEditPhotoFidelity: Bool {
        mode == .imageUpscale && options.imageEngine == .faithful && options.imageOutputSizing == .scale && !isProcessing && !isGeneratingPreview &&
        !isInstallingGenerativeModels && !isScanningFiles && !isTaskConfigurationFrozen && !isEditingImageProtection
    }

    func applyNaturalPhotoPreset() {
        guard canEditPhotoFidelity, allowTaskConfigurationEditing() else { return }
        var updated = options
        updated.model = .fidelity
        updated.imageAIStrength = 0.25
        updated.protectImageText = true
        updated.useTTA = false
        options = updated
    }

    func clearImageProtection(for input: URL) {
        guard canEditPhotoFidelity, allowTaskConfigurationEditing() else { return }
        var updated = options
        updated.imageProtectionSelections.removeAll { $0.input == input.standardizedFileURL }
        options = updated
    }

    func saveImageProtection(_ selection: ImageProtectionSelection, featherRadius: Int) -> Bool {
        guard isEditingImageProtection, !isProcessing, !isGeneratingPreview,
              mode == .imageUpscale, options.imageEngine == .faithful, options.imageOutputSizing == .scale,
              selectedFiles.contains(where: { $0.standardizedFileURL == selection.input.standardizedFileURL }),
              allowTaskConfigurationEditing() else { return false }
        var updated = options
        updated.imageProtectionFeatherRadius = featherRadius
        updated.imageProtectionSelections.removeAll { $0.input.standardizedFileURL == selection.input.standardizedFileURL }
        if !selection.rectangles.isEmpty { updated.imageProtectionSelections.append(selection) }
        if !selection.rectangles.isEmpty, let lock = queuePresetLocks[selection.input],
           lock.options.imageEngine != .faithful || lock.options.imageOutputSizing != .scale {
            alertMessage = "当前素材锁定的预设不支持区域保护，请先解除锁定或改用按倍率输出的忠实超分。"
            return false
        }
        if let issue = updated.validationIssue(for: mode, inputs: selectedFiles) { alertMessage = issue; return false }
        options = updated
        return true
    }
}
