import Foundation
import JiGuangVisionCore

extension AppModel {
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
        if let issue = updated.validationIssue(for: mode, inputs: selectedFiles) { alertMessage = issue; return false }
        options = updated
        return true
    }
}
