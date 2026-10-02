import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

extension AppModel {
    func chooseAndInstallGenerativeModels() {
        guard !isProcessing, !isGeneratingPreview, !isInstallingGenerativeModels, !isScanningFiles else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 VOSR Core ML 模型包"
        panel.message = "可选择 JiGuang-VOSR-CoreML.zip，或包含 models/vosr-coreml 的已解压目录。安装前会进行完整 SHA-256 校验。"
        panel.prompt = "校验并安装"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.zip]
        if panel.runModal() == .OK, let source = panel.url {
            installGenerativeModels(from: source)
        }
    }

    func installGenerativeModels(from source: URL) {
        guard !isProcessing, !isGeneratingPreview, !isInstallingGenerativeModels, !isScanningFiles else { return }
        isInstallingGenerativeModels = true
        isCancellingGenerativeModelInstall = false
        modelInstallRequiresAttention = false
        modelInstallGeneration += 1
        let generation = modelInstallGeneration
        modelInstallProgress = 0
        modelInstallStage = "准备模型安装"
        modelInstallDetail = source.lastPathComponent
        modelInstallTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isInstallingGenerativeModels = false
                self.isCancellingGenerativeModelInstall = false
                self.modelInstallTask = nil
                if !self.modelInstallTerminationRequested { self.announceModelInstallStatus() }
            }
            do {
                let result = try await generativeModelInstaller.install(
                    from: source, destination: generativeModelDestinationURL
                ) { update in
                    Task { @MainActor in
                        guard self.modelInstallGeneration == generation,
                              self.isInstallingGenerativeModels,
                              !self.isCancellingGenerativeModelInstall else { return }
                        self.modelInstallProgress = update.fraction
                        self.modelInstallStage = update.stage
                        self.modelInstallDetail = update.detail
                    }
                }
                // A successful return means the installer crossed its
                // non-cancellable atomic replacement boundary and completed
                // post-install validation. Do not relabel that durable success
                // as cancelled merely because the UI task was cancelled late.
                self.refreshTools()
                self.modelInstallProgress = 1
                self.modelInstallStage = result.wasAlreadyInstalled ? "模型已安装" : "模型安装完成"
                self.modelInstallDetail = result.wasAlreadyInstalled
                    ? "现有模型与所选模型包完全一致" : "已完成完整性校验与安全提交"
                let successMessage: String
                if result.wasAlreadyInstalled {
                    successMessage = "VOSR Core ML 模型已经完整安装，无需重复复制。"
                } else if let backup = result.backupURL {
                    successMessage = "VOSR Core ML 模型安装并复核完成。\n旧模型已安全备份到：\n\(backup.path)"
                } else {
                    successMessage = "VOSR Core ML 模型安装并复核完成，现在可以使用生成式重绘和双引擎局部对比。"
                }
                if let warning = result.warning {
                    self.modelInstallRequiresAttention = true
                    self.modelInstallStage = "模型安装完成（有警告）"
                    self.modelInstallDetail = warning
                    self.alertMessage = "\(successMessage)\n\n安装警告\n\(warning)"
                } else if !self.modelInstallTerminationRequested {
                    self.alertMessage = successMessage
                }
            } catch is CancellationError {
                self.modelInstallStage = "模型安装已取消"
                self.modelInstallDetail = "临时文件已清理"
            } catch ProcessorError.cancelled {
                self.modelInstallStage = "模型安装已取消"
                self.modelInstallDetail = "临时文件已清理"
            } catch {
                self.modelInstallRequiresAttention = true
                self.modelInstallStage = "模型安装失败"
                if case ProcessorError.processFailed(_, let code, _) = error {
                    // Archive-tool stderr can contain many repeated paths and
                    // pages of English diagnostics. Keep the native alert
                    // actionable; CLI diagnostics retain their original form.
                    self.modelInstallDetail = "无法读取或解压模型 ZIP（工具退出码 \(code)）。请重新下载同版本的完整模型包，确认文件已下载到本机、空间充足且有读取权限，然后重新选择安装。"
                } else {
                    // Preserve integrity and rollback warnings verbatim: they
                    // describe the real state of the existing model store.
                    self.modelInstallDetail = error.localizedDescription
                }
                self.alertMessage = self.modelInstallDetail
            }
        }
    }

    func cancelGenerativeModelInstall() {
        guard isInstallingGenerativeModels, !isCancellingGenerativeModelInstall else { return }
        isCancellingGenerativeModelInstall = true
        generativeModelInstaller.cancel()
        modelInstallTask?.cancel()
        modelInstallStage = "正在安全结束安装…"
        modelInstallDetail = "正在取消尚未提交的安装；若已开始替换模型，会先完成校验与收尾。"
    }

    /// Cancellation is cooperative. Await the owning task, including any
    /// detached validation/commit work and the extraction process's exit.
    func prepareForModelInstallTermination() async -> Bool {
        guard let task = modelInstallTask else { return true }
        modelInstallTerminationRequested = true
        cancelGenerativeModelInstall()
        await task.value
        modelInstallTerminationRequested = false
        // Keep unexpected errors and durability warnings visible to the user.
        return !modelInstallRequiresAttention
    }

    private func announceModelInstallStatus() {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: "\(modelInstallStage)。\(modelInstallDetail)",
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

}
