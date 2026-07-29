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
        modelInstallProgress = 0
        modelInstallStage = "准备模型安装"
        modelInstallDetail = source.lastPathComponent
        modelInstallTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await generativeModelInstaller.install(from: source) { [weak self] update in
                    Task { @MainActor in
                        self?.modelInstallProgress = update.fraction
                        self?.modelInstallStage = update.stage
                        self?.modelInstallDetail = update.detail
                    }
                }
                // A successful return means the installer crossed its
                // non-cancellable atomic replacement boundary and completed
                // post-install validation. Do not relabel that durable success
                // as cancelled merely because the UI task was cancelled late.
                self.refreshTools()
                let successMessage: String
                if result.wasAlreadyInstalled {
                    successMessage = "VOSR Core ML 模型已经完整安装，无需重复复制。"
                } else if let backup = result.backupURL {
                    successMessage = "VOSR Core ML 模型安装并复核完成。\n旧模型已安全备份到：\n\(backup.path)"
                } else {
                    successMessage = "VOSR Core ML 模型安装并复核完成，现在可以使用生成式重绘和双引擎局部对比。"
                }
                if let warning = result.warning {
                    self.modelInstallStage = "模型安装完成（有警告）"
                    self.modelInstallDetail = "⚠️ \(warning)"
                    self.alertMessage = "\(successMessage)\n\n⚠️ 安装警告\n\(warning)"
                } else {
                    self.alertMessage = successMessage
                }
            } catch is CancellationError {
                self.modelInstallStage = "模型安装已取消"
                self.modelInstallDetail = "临时文件已清理"
            } catch ProcessorError.cancelled {
                self.modelInstallStage = "模型安装已取消"
                self.modelInstallDetail = "临时文件已清理"
            } catch {
                self.modelInstallStage = "模型安装失败"
                self.modelInstallDetail = error.localizedDescription
                self.alertMessage = error.localizedDescription
            }
            self.isInstallingGenerativeModels = false
            self.modelInstallTask = nil
        }
    }

    func cancelGenerativeModelInstall() {
        guard isInstallingGenerativeModels else { return }
        generativeModelInstaller.cancel()
        modelInstallTask?.cancel()
        modelInstallStage = "正在取消模型安装…"
    }

}
