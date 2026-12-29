import AppKit
import Foundation
import JiGuangVisionCore
import UniformTypeIdentifiers

extension AppModel {
    func openOutputFolder() {
        if !completedOutputs.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(completedOutputs)
        } else if let directory = options.outputDirectory {
            NSWorkspace.shared.open(directory)
        }
    }

    func revealOutput(_ output: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([output])
    }

    private var diagnosticPasteboard: NSPasteboard {
        let prefix = "--jgv-ui-smoke-token="
        guard let root = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"], !root.isEmpty,
              let argument = CommandLine.arguments.first(where: { $0.hasPrefix(prefix) }),
              let token = UUID(uuidString: String(argument.dropFirst(prefix.count))),
              token.uuid.6 >> 4 == 4, token.uuid.8 >> 6 == 2 else { return .general }
        return NSPasteboard(name: .init("com.jiguang.visionmac.diagnostics.\(token.uuidString)"))
    }

    func copyLog() {
        let report = diagnosticReport()
        let pasteboard = diagnosticPasteboard
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)
        alertMessage = "已复制脱敏诊断摘要。文件名、路径、工具命令与原始日志均未进入剪贴板。"
    }

    func copyFullLog() {
        guard dialogs.choose(AppDialog(
            style: .warning,
            message: "复制包含隐私信息的完整日志？",
            detail: "完整日志可能包含文件名、绝对路径、用户名、工具命令及原始输出。系统剪贴板还可能被其他应用或跨设备同步读取。",
            buttons: ["复制完整日志", "取消"],
            escapeButton: 1
        )) == 0 else { return }

        let pasteboard = diagnosticPasteboard
        pasteboard.clearContents()
        pasteboard.setString(live.logLines.joined(separator: "\n"), forType: .string)
        alertMessage = "已按你的选择复制完整日志。"
    }

    func exportDiagnostics() {
        let disclosure: DiagnosticDisclosure
        switch dialogs.choose(AppDialog(
            style: .informational,
            message: "导出哪一种诊断报告？",
            detail: "脱敏报告会保留版本、设置、工具状态、匿名素材与错误分类，同时隐藏文件名、绝对路径、工具命令和原始日志。建议先发送脱敏报告。",
            buttons: ["导出脱敏报告（推荐）", "导出完整报告…", "取消"],
            escapeButton: 2
        )) {
        case 0:
            disclosure = .redacted
        case 1:
            guard confirmFullDiagnosticExport() else { return }
            disclosure = .full
        default:
            return
        }

        let privacySuffix = disclosure == .redacted ? "Redacted" : "Full"
        guard let url = dialogs.chooseSaveLocation(AppSavePanel(
            title: disclosure == .redacted ? "导出脱敏诊断报告" : "导出完整诊断报告",
            prompt: "导出",
            allowedContentTypes: [.plainText],
            suggestedName: "JiGuang-Vision-Diagnostics-\(privacySuffix)-\(Self.fileTimestamp()).txt"
        )) else { return }

        do {
            try DiagnosticReportFileWriter.write(diagnosticReport(disclosure: disclosure), to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
            let privacyLabel = disclosure == .redacted ? "脱敏诊断报告" : "完整诊断报告"
            alertMessage = "\(privacyLabel)已导出到：\n\(url.path)"
        } catch {
            alertMessage = "诊断报告导出失败：\(error.localizedDescription)"
        }
    }

    private func confirmFullDiagnosticExport() -> Bool {
        dialogs.choose(AppDialog(
            style: .warning,
            message: "确认导出完整诊断报告？",
            detail: "报告将包含文件与文件夹名、绝对路径、工具位置、完整命令、错误输出和逐行日志。仅在可信支持人员明确需要时分享。",
            buttons: ["继续导出完整报告", "返回"],
            escapeButton: 1
        )) == 0
    }

    private func diagnosticReport(disclosure: DiagnosticDisclosure = .redacted) -> String {
        switch disclosure {
        case .redacted:
            return DiagnosticPrivacy.redactedReport(from: redactedDiagnosticSnapshot())
        case .full:
            return fullDiagnosticReport()
        }
    }

    private func redactedDiagnosticSnapshot() -> RedactedDiagnosticSnapshot {
        let processInfo = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        let recoveryWarnings = [
            recoveryPersistenceWarning,
            recoveryRecordCleanupWarning,
            recoveryWorkDirectoryWarning,
        ].compactMap { $0 }.count
        var diagnosticFailures = failedItems.map(\.message)
        if let terminalDiagnosticFailure, diagnosticFailures.isEmpty {
            diagnosticFailures.append(terminalDiagnosticFailure)
        }
        let inputSummary = lastAttemptedDiagnosticInputs
            ?? DiagnosticPrivacy.summarizeInputs(selectedFiles)
        return DiagnosticPrivacy.makeSnapshot(
            applicationVersion: version,
            applicationBuild: build,
            operatingSystem: processInfo.operatingSystemVersionString,
            mode: mode,
            options: options,
            isProcessing: isProcessing,
            isScanning: isScanningFiles,
            inputSummary: inputSummary,
            completedOutputCount: completedOutputs.count,
            failureMessages: diagnosticFailures,
            toolStatus: toolStatus,
            bundleResourceURL: Bundle.main.resourceURL,
            interruptedRemainingCount: interruptedSession?.remainingInputs.count ?? 0,
            interruptedCompletedCount: interruptedSession?.completedOutputs.count ?? 0,
            recoveryWarningCount: recoveryWarnings,
            logLineCount: live.logLines.count
        )
    }

    private func fullDiagnosticReport() -> String {
        let processInfo = ProcessInfo.processInfo
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        let optionsText: String
        if let data = try? JSONEncoder.pretty.encode(options), let text = String(data: data, encoding: .utf8) {
            optionsText = text
        } else {
            optionsText = "无法序列化设置"
        }
        let files = selectedFiles.map { url -> String in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return "- \(url.path)（\(values?.fileSize ?? 0) bytes）"
        }.joined(separator: "\n")
        let outputs = completedOutputs.map { "- \($0.path)" }.joined(separator: "\n")
        let failures = failedItems.map { "- \($0.input.path)\n  \($0.message)" }.joined(separator: "\n")

        return """
        JiGuang Vision 完整诊断报告
        ========================================
        隐私级别：完整（用户已明确确认）
        隐私说明：包含文件名、绝对路径、工具命令与原始日志；仅与可信支持人员分享。
        生成时间：\(ISO8601DateFormatter().string(from: Date()))
        应用版本：\(version) (\(build))
        macOS：\(processInfo.operatingSystemVersionString)
        CPU 核心：\(processInfo.processorCount)
        内存：\(String(format: "%.1f GB", Double(processInfo.physicalMemory) / 1_000_000_000))

        当前任务：\(mode.title)
        是否处理中：\(isProcessing ? "是" : "否")
        是否扫描文件夹：\(isScanningFiles ? "是（\(fileScanDetail)）" : "否")
        当前阶段：\(live.stage)
        阶段详情：\(live.stageDetail)
        素材建议：\(modelRecommendation.map { "\($0.family.title) / \($0.recommendedModel.title) / \($0.confidenceTitle)" } ?? "未生成")
        待恢复任务：\(interruptedSession.map { "待处理 \($0.remainingInputs.count) 个 / 已完成 \($0.completedOutputs.count) 个" } ?? "无")
        恢复记录警告：\(recoveryWarning ?? "无")

        处理设置
        ----------------------------------------
        \(optionsText)

        工具链
        ----------------------------------------
        FFmpeg：\(toolStatus.ffmpeg?.path ?? "缺少")
        FFprobe：\(toolStatus.ffprobe?.path ?? "缺少")
        Core ML 超分（神经引擎）：\(toolStatus.coreMLUpscaleReady ? "已就绪" : "未启用或缺少模型")
        Real-ESRGAN（自定义模型）：\(toolStatus.realESRGAN?.path ?? "缺少")
        Real-ESRGAN 回退模型：\(toolStatus.realESRGANModels?.path ?? "未安装（可选）")
        RIFE：\(toolStatus.rife?.path ?? "缺少")
        RIFE 模型：\(toolStatus.rifeModel?.path ?? "缺少")
        VOSR Core ML：\(toolStatus.generativeModels?.path ?? "缺少（可选模型包）")

        输入文件
        ----------------------------------------
        \(files.isEmpty ? "无" : files)

        成功输出
        ----------------------------------------
        \(outputs.isEmpty ? "无" : outputs)

        批量失败项
        ----------------------------------------
        \(failures.isEmpty ? "无" : failures)

        处理日志
        ----------------------------------------
        \(live.logLines.isEmpty ? "无" : live.logLines.joined(separator: "\n"))
        """
    }

    private static func fileTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}
