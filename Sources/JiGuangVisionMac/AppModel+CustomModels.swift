import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

extension AppModel {
    func refreshCustomModels() {
        customModels = (try? CustomModelStore().list()) ?? []
    }

    func chooseAndImportCustomModels() {
        guard !isImportingCustomModels else { return }
        let selected = dialogs.chooseItems(AppOpenPanel(
            title: "导入 ncnn 模型",
            message: "选择 .param 和 .bin，或选择包含成对文件的文件夹。模型会复制到应用的自定义模型目录。",
            prompt: "导入模型",
            allowsMultipleSelection: true,
            canChooseFiles: true,
            canChooseDirectories: true,
            allowedContentTypes: [UTType(filenameExtension: "param")!, UTType(filenameExtension: "bin")!]
        ))
        guard !selected.isEmpty else { return }
        let answer = dialogs.choose(AppDialog(
            style: .warning,
            message: "第三方模型提示",
            detail: "模型来自第三方，请先确认它的授权条款和使用范围。导入前会复制文件并执行实际推理验证。",
            buttons: ["继续导入", "取消"], escapeButton: 1
        ))
        guard answer == 0 else { return }
        isImportingCustomModels = true
        customModelImportProgress = 0
        customModelImportDetail = "准备导入"
        customModelImportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let store = CustomModelStore()
                let records = try await store.importModels(from: selected) { update in
                    Task { @MainActor in
                        self.customModelImportProgress = update.fraction
                        self.customModelImportDetail = update.detail
                    }
                }
                await MainActor.run {
                    self.refreshCustomModels()
                    self.refreshTools()
                    self.isImportingCustomModels = false
                    self.customModelImportTask = nil
                    self.customModelImportProgress = 1
                    self.customModelImportDetail = "已导入 \(records.count) 个模型"
                }
            } catch let error as CustomModelError {
                if case .duplicate(let name) = error,
                   self.dialogs.choose(AppDialog(style: .warning,
                     message: "模型名称已存在",
                     detail: "已存在同名模型“\(name)”。替换会先完成新模型验证，旧模型在原子交换后移除。",
                     buttons: ["替换", "取消"], escapeButton: 1)) == 0 {
                    do {
                        let records = try await CustomModelStore().importModels(from: selected, replace: true) { update in
                            Task { @MainActor in
                                self.customModelImportProgress = update.fraction
                                self.customModelImportDetail = update.detail
                            }
                        }
                        await MainActor.run {
                            self.refreshCustomModels()
                            self.refreshTools()
                            self.isImportingCustomModels = false
                            self.customModelImportTask = nil
                            self.customModelImportProgress = 1
                            self.customModelImportDetail = "已导入 \(records.count) 个模型"
                        }
                    } catch {
                        await MainActor.run {
                            self.isImportingCustomModels = false
                            self.customModelImportTask = nil
                            self.customModelImportDetail = error.localizedDescription
                            self.alertMessage = error.localizedDescription
                        }
                    }
                } else {
                    await MainActor.run {
                        self.isImportingCustomModels = false
                        self.customModelImportTask = nil
                        self.customModelImportDetail = error.localizedDescription
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    self.isImportingCustomModels = false
                    self.customModelImportTask = nil
                    self.customModelImportDetail = "导入已取消"
                }
            } catch {
                await MainActor.run {
                    self.isImportingCustomModels = false
                    self.customModelImportTask = nil
                    self.customModelImportDetail = error.localizedDescription
                    self.alertMessage = error.localizedDescription
                }
            }
        }
    }

    func cancelCustomModelImport() {
        customModelImportTask?.cancel()
        customModelImportDetail = "正在取消导入…"
    }

    func revealCustomModel(_ record: CustomModelRecord) {
        NSWorkspace.shared.activateFileViewerSelecting([CustomModelStore().directory(for: record)])
    }

    func renameCustomModel(_ record: CustomModelRecord) {
        guard !customModelIsReferenced(record.name) else {
            alertMessage = "处理期间、等待续跑或运行中队列仍引用模型“\(record.name)”，暂时不能重命名。"
            return
        }
        guard let input = dialogs.chooseText(
            AppDialog(style: .informational, message: "重命名自定义模型",
                      detail: "名称只能包含普通文件名字符，最长 80 字节。",
                      buttons: ["重命名", "取消"], escapeButton: 1),
            initialValue: record.name) else { return }
        guard !input.isEmpty else { return }
        do {
            let updated = try CustomModelStore().rename(named: record.name, to: input)
            refreshCustomModels()
            refreshTools()
            if options.customModelName == record.name { options.customModelName = updated.name }
        } catch { alertMessage = error.localizedDescription }
    }

    func removeCustomModel(_ record: CustomModelRecord) {
        guard !customModelIsReferenced(record.name) else {
            alertMessage = "处理期间、等待续跑或运行中队列仍引用模型“\(record.name)”，暂时不能删除。"
            return
        }
        let answer = dialogs.choose(AppDialog(
            style: .warning,
            message: "删除自定义模型“\(record.name)”？",
            detail: "模型文件会移到废纸篓，正在使用的原文件不会改变。",
            buttons: ["删除", "取消"], escapeButton: 1
        ))
        guard answer == 0 else { return }
        do {
            try CustomModelStore().remove(named: record.name)
            if options.customModelName == record.name { options.customModelName = nil }
            refreshCustomModels()
            refreshTools()
        } catch { alertMessage = error.localizedDescription }
    }

    private func customModelIsReferenced(_ name: String) -> Bool {
        [activeProcessingSession?.options.customModelName,
         interruptedSession?.options.customModelName,
         restoredSessionPendingTakeover?.options.customModelName]
            .compactMap { $0 }
            .contains(name)
    }
}
