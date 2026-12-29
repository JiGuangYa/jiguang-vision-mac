import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

// Match the dynamic type Finder assigns to an unregistered extension.
private let presetFileType = UTType(filenameExtension: "jgvpreset") ?? .data

extension AppModel {
    func selectMatchingPreset() {
        let normalized = options.withoutPresetExcludedValues
        selectedPresetID = availablePresets.first(where: { $0.mode == mode && $0.options == normalized })?.id
        presetIsModified = false
    }

    var selectedPreset: ProcessingPreset? {
        availablePresets.first { $0.id == selectedPresetID }
    }

    func markPresetModifiedIfNeeded() {
        guard !isApplyingPreset, let preset = selectedPreset else { return }
        let modified = mode != preset.mode || options.withoutPresetExcludedValues != preset.options
        if presetIsModified != modified { presetIsModified = modified }
    }

    func reloadPresets() {
        let report = presetStore.loadReport()
        availablePresets = report.presets
        presetLoadIssue = report.issue
        if let issue = report.issue, !presetLoadIssueReported {
            alertMessage = issue
            presetLoadIssueReported = true
        }
        if let selectedPresetID, availablePresets.contains(where: { $0.id == selectedPresetID }) { return }
        self.selectedPresetID = nil
        presetIsModified = false
    }

    func applyPreset(_ preset: ProcessingPreset) {
        guard allowTaskConfigurationEditing(), !isProcessing else { return }
        if let issue = preset.validationIssue {
            alertMessage = "预设无效：\(issue)"
            return
        }
        presetUndoSnapshot = (mode, options, selectedPresetID)
        isApplyingPreset = true
        if mode != preset.mode { mode = preset.mode }
        options = preset.applying(to: options)
        isApplyingPreset = false
        selectedPresetID = preset.id
        presetIsModified = false
        announcePreset("已套用预设“\(preset.name)”")
    }

    func undoPresetApplication() {
        guard let snapshot = presetUndoSnapshot, allowTaskConfigurationEditing(), !isProcessing else { return }
        let currentOutputDirectory = options.outputDirectory
        let currentProtectionSelections = options.imageProtectionSelections
        let currentVideoRanges = options.videoRangeSelections
        var restoredOptions = snapshot.options
        restoredOptions.outputDirectory = currentOutputDirectory
        restoredOptions.outputNaming = options.outputNaming
        restoredOptions.imageProtectionSelections = currentProtectionSelections
        restoredOptions.videoRangeSelections = currentVideoRanges
        isApplyingPreset = true
        if mode != snapshot.mode { mode = snapshot.mode }
        options = restoredOptions
        selectedPresetID = snapshot.selectedPresetID
        isApplyingPreset = false
        presetUndoSnapshot = nil
        markPresetModifiedIfNeeded()
        announcePreset("已撤销预设套用")
    }

    @discardableResult
    func saveCurrentAsPreset(name: String, reason: String? = nil) -> Bool {
        guard allowTaskConfigurationEditing(), !isProcessing else { return false }
        let preset = ProcessingPreset(name: name, mode: mode, options: options, reason: reason)
        do {
            try presetStore.saveCustom(preset)
            reloadPresets()
            selectedPresetID = preset.id
            presetIsModified = false
            announcePreset("已保存预设“\(preset.name)”")
            return true
        } catch {
            alertMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func renamePreset(_ preset: ProcessingPreset, to name: String) -> Bool {
        guard !presetStore.isBuiltIn(preset) else {
            alertMessage = "内置预设不能改名"
            return false
        }
        let renamed = ProcessingPreset(id: preset.id, name: name, mode: preset.mode, options: preset.options, reason: preset.reason)
        do {
            try presetStore.saveCustom(renamed, replacingID: preset.id)
            reloadPresets(); selectedPresetID = renamed.id
            announcePreset("已重命名预设为“\(renamed.name)”")
            return true
        } catch { alertMessage = error.localizedDescription; return false }
    }

    @discardableResult
    func updateSelectedPreset() -> Bool {
        guard let preset = selectedPreset else { return false }
        let updated = ProcessingPreset(id: preset.id, name: preset.name, mode: mode, options: options, reason: preset.reason)
        do {
            try presetStore.saveCustom(updated, replacingID: preset.id)
            reloadPresets(); selectedPresetID = updated.id; presetIsModified = false
            announcePreset("已更新预设“\(updated.name)”")
            return true
        } catch { alertMessage = error.localizedDescription; return false }
    }

    func deletePreset(_ preset: ProcessingPreset) {
        guard !presetStore.isBuiltIn(preset) else {
            alertMessage = "内置预设不能删除"
            return
        }
        do { try presetStore.deleteCustom(id: preset.id); reloadPresets(); announcePreset("已删除预设“\(preset.name)”") }
        catch { alertMessage = error.localizedDescription }
    }

    func exportPreset(_ preset: ProcessingPreset) {
        guard let url = dialogs.chooseSaveLocation(AppSavePanel(
            title: "导出预设", prompt: "导出", allowedContentTypes: [presetFileType],
            suggestedName: "\(OutputNaming.sanitize(preset.name, maxUTF8Bytes: 200)).jgvpreset")) else { return }
        do { try presetStore.export(preset, to: url); announcePreset("预设已导出") }
        catch { alertMessage = error.localizedDescription }
    }

    func importPreset() {
        let urls = dialogs.chooseItems(AppOpenPanel(title: "导入预设", prompt: "导入", allowedContentTypes: [presetFileType, .json]))
        guard let url = urls.first else { return }
        importPreset(from: url)
    }

    func importPreset(from url: URL) {
        guard allowTaskConfigurationEditing() else { return }
        do {
            let incoming = try presetStore.readForImport(from: url)
            let preset: ProcessingPreset
            do {
                preset = try presetStore.importPreset(incoming)
            } catch ProcessingPresetError.duplicateName {
                guard dialogs.choose(AppDialog(style: .informational, message: "已有同名预设",
                    detail: "保留两份会给导入的预设加上序号，已有预设和锁定的素材都将保持不变。",
                    buttons: ["取消", "保留两份"], escapeButton: 0)) == 1 else { return }
                preset = try presetStore.importPreset(incoming, keepBoth: true)
            }
            reloadPresets()
            announcePreset("已导入预设“\(preset.name)”")
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    private func announcePreset(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                              userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func promptRenamePreset(_ preset: ProcessingPreset) {
        let field = NSTextField(string: preset.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        let alert = NSAlert(); alert.messageText = "重命名预设"; alert.accessoryView = field
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = renamePreset(preset, to: field.stringValue)
    }

    func promptSaveCurrentPreset() {
        let field = NSTextField(string: "我的预设")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        let alert = NSAlert(); alert.messageText = "保存当前设置为预设"; alert.informativeText = "预设不包含输出目录、文件命名和手动保护框。"; alert.accessoryView = field
        alert.addButton(withTitle: "保存"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        _ = saveCurrentAsPreset(name: field.stringValue)
    }
}
