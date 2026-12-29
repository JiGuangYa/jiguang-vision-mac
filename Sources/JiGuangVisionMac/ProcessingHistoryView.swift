import AppKit
import JiGuangVisionCore
import SwiftUI

extension AppModel {
    func reuseHistory(_ item: ProcessingHistoryEntry) {
        guard allowTaskConfigurationEditing(), !isScanningFiles, !isGeneratingPreview else { return }
        let inputs = item.mode.expectsImages == mode.expectsImages ? selectedFiles : parkedQueues.files
        let restored = item.reusing(on: options, inputs: inputs)
        if let issue = restored.validationIssue(for: item.mode, inputs: inputs) {
            alertMessage = "无法复用参数，\(issue)"
            return
        }
        closePreview()
        if mode != item.mode { mode = item.mode }
        options = restored
        selectMatchingPreset()
        showsProcessingHistory = false
    }
}

struct ProcessingHistoryView: View {
    @ObservedObject var model: AppModel
    @State private var records: [ProcessingHistoryEntry] = []
    @State private var issue: String?
    @State private var confirmsClear = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("历史记录").font(.title2.bold()).accessibilityHeading(.h1)
                Spacer()
                Button("清空记录…") { confirmsClear = true }
                    .disabled(model.isProcessing || (records.isEmpty && issue == nil))
                    .accessibilityIdentifier("history.clear")
                Button("完成") { model.showsProcessingHistory = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("history.close")
            }
            Text("仅在本机保留最近 \(ProcessingHistoryStore.limit) 个成品。复用参数会保留当前输出目录和队列中已锁定的预设。")
                .font(.callout).foregroundStyle(.secondary)
            if let issue { Text(issue).foregroundStyle(.orange).textSelection(.enabled) }
            List(records) { item in
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.output.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            .help(item.output.path)
                        Text("\(item.input.lastPathComponent) · \(item.inputSize?.description ?? "未知尺寸") → \(item.outputSize?.description ?? "未知尺寸")")
                            .lineLimit(1).truncationMode(.middle).help(item.input.path)
                        Text(summary(item)).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button("在访达中显示") {
                        if FileManager.default.fileExists(atPath: item.output.path) {
                            NSWorkspace.shared.activateFileViewerSelecting([item.output])
                        } else {
                            issue = "成品已移动或删除，仍可复用处理参数。"
                        }
                    }
                    .accessibilityLabel("在访达显示 \(item.output.lastPathComponent)")
                    .accessibilityIdentifier("history.reveal")
                    Button("复用参数") { model.reuseHistory(item) }
                        .disabled(model.isProcessing || model.isTaskConfigurationFrozen || model.isScanningFiles || model.isGeneratingPreview)
                        .accessibilityLabel("复用 \(item.output.lastPathComponent) 的参数")
                        .accessibilityIdentifier("history.reuse")
                }
                .buttonStyle(.bordered)
                .padding(.vertical, 5)
                .accessibilityElement(children: .contain)
            }
            .overlay {
                if records.isEmpty && issue == nil {
                    Text("暂无已完成任务").foregroundStyle(.secondary)
                }
            }
            .accessibilityLabel("最近完成的任务")
            .accessibilityIdentifier("history.list")
        }
        .padding(20)
        .frame(width: 690, height: 450)
        .task(id: model.isProcessing) {
            do { records = try await model.historyStore.load() }
            catch { issue = "无法读取历史记录，原文件已保留。" }
        }
        .confirmationDialog("清空本机历史记录？", isPresented: $confirmsClear) {
            Button("清空记录", role: .destructive) {
                Task {
                    do {
                        try await model.historyStore.clear()
                        records = []
                        issue = nil
                    } catch { issue = "无法清空历史记录，请检查文件权限。" }
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作不会删除素材或成品。")
        }
    }

    private func summary(_ item: ProcessingHistoryEntry) -> String {
        let date = item.completedAt.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
        let duration = String(format: "%.2f", item.elapsedSeconds)
        let time = item.grouped ? "同组开始至提交 \(duration) 秒" : "耗时 \(duration) 秒"
        let recipe = item.presetName ?? item.mode.title
        return "\(date) · \(recipe) · \(time)"
    }
}
