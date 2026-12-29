import JiGuangVisionCore
import SwiftUI

struct BatchReviewSummaryView: View {
    @ObservedObject var model: AppModel
    let report: BatchReviewReport
    let parentSize: CGSize
    @State private var reviewing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("批次质检与导出…") {
                    model.cancelCompletionAction()
                    reviewing = true
                }
                .accessibilityIdentifier("review.open")
                Text("\(report.outcome.rawValue) · \(report.rows.count) 项 · \(report.elapsedText)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if !model.reviewSelection.isEmpty {
                    Button("按当前设置重跑选中 \(model.reviewSelection.count) 项") {
                        model.startReviewSelection(report)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canPrepareReview(report) || model.preparingReviewRerun)
                    .accessibilityIdentifier("review.startSelected")
                    Button("取消选择") { model.reviewSelection.removeAll() }
                        .accessibilityLabel("取消待重跑的选择")
                }
            }
            if !model.reviewSelection.isEmpty {
                Text(model.mode == report.mode
                     ? "重跑将使用当前设置并解除选中项的预设锁。其他排队素材保持不变。"
                     : "切回“\(report.mode.title)”后可按当前设置重跑。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $reviewing) {
            BatchReviewSheet(model: model, report: report, parentSize: parentSize, close: { reviewing = false })
        }
    }
}

private extension BatchReviewReport {
    var elapsedText: String {
        if elapsedSeconds < 60 { return String(format: "%.2f 秒", elapsedSeconds) }
        return VideoRange.display(elapsedSeconds)
    }

    func size(_ bytes: Int64, unknown: Int) -> String {
        let text = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        return unknown == 0 ? text : "\(text)（另有 \(unknown) 项未知）"
    }
}

@MainActor
private struct BatchReviewSheet: View {
    @ObservedObject var model: AppModel
    let report: BatchReviewReport
    let parentSize: CGSize
    let close: () -> Void
    @State private var filter: BatchReviewReport.Status?
    @State private var selected: Set<Int> = []
    @State private var showingReasons = true
    @State private var exportTask: Task<Void, Never>?
    @State private var exportMessage: String?

    private var visible: [BatchReviewReport.Row] { report.filtered(filter) }
    private var allowed: Bool { model.canPrepareReview(report) && !model.preparingReviewRerun }
    private var canStage: Bool {
        allowed && !selected.isEmpty && report.inputs(selected: selected, mode: model.mode).count == selected.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !report.groups.isEmpty {
                DisclosureGroup("失败原因（\(report.groups.count) 类）", isExpanded: $showingReasons) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(report.groups) { group in
                                Text("\(group.count) 项 · \(group.reason)")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .frame(maxHeight: 68).font(.caption)
                }
                .accessibilityIdentifier("review.failures")
            }
            filters
            if visible.isEmpty {
                Text(report.rows.isEmpty ? "本批次没有处理记录" : "此筛选下没有记录")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(visible, selection: $selected) { row in
                    BatchReviewRow(row: row).tag(row.id)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .accessibilityLabel("处理清单")
                .accessibilityHint("按住命令键可多选，切换筛选会清除当前选择")
                .accessibilityIdentifier("review.rows")
            }
            footer
        }
        .padding(18)
        .frame(width: min(920, max(590, parentSize.width - 72)), height: min(700, max(480, parentSize.height - 90)))
        .onAppear { selected = model.reviewSelection }
        .onChange(of: filter) { _ in selected.removeAll() }
        .onDisappear { exportTask?.cancel() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("review.sheet")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("批次质检").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("\(report.mode.title) · \(report.outcome.rawValue)")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("关闭", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭批次质检")
            }
            Text("本次耗时 \(report.elapsedText)   输入 \(report.size(report.inputBytes, unknown: report.unknownInputSizes))   输出 \(report.size(report.outputBytes, unknown: report.unknownOutputSizes))")
                .font(.callout.monospacedDigit()).textSelection(.enabled)
                .accessibilityIdentifier("review.totals")
        }
    }

    private var filters: some View {
        HStack {
            Picker("状态", selection: $filter) {
                Text("全部 \(report.rows.count)").tag(BatchReviewReport.Status?.none)
                Text("成功 \(report.succeeded)").tag(BatchReviewReport.Status?.some(.success))
                Text("失败 \(report.failed)").tag(BatchReviewReport.Status?.some(.failure))
                if report.unfinished > 0 {
                    Text("未完成 \(report.unfinished)").tag(BatchReviewReport.Status?.some(.unfinished))
                }
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 400)
            .accessibilityLabel("按处理状态筛选").accessibilityIdentifier("review.filter")
            Spacer()
            Button("全选当前") { selected = Set(visible.map(\.id)) }
                .disabled(visible.isEmpty)
                .accessibilityLabel("全选当前筛选下的记录")
            Button("清空选择") { selected.removeAll() }.disabled(selected.isEmpty)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !allowed {
                Text("请先完成恢复任务并切回本批次模式。未完成项请从恢复卡片继续。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("已选 \(selected.count) 项").font(.callout.monospacedDigit())
                Button("换参数重跑选中项…") {
                    if model.stageReviewSelection(selected, report: report) { close() }
                }
                .disabled(!canStage)
                .help("返回工作区修改设置，点击“按当前设置重跑选中项”才会开始")
                .accessibilityIdentifier("review.prepareSelected")
                if report.failed > 0 {
                    Button("仅重试失败项") { close(); model.retryReviewFailures(report) }
                        .keyboardShortcut("r", modifiers: [.command, .shift])
                        .disabled(model.reviewFailurePlan(report) == nil)
                        .accessibilityIdentifier("review.retryFailed")
                }
                Spacer()
                Menu("导出清单") {
                    Button("导出 CSV…") { export(.csv) }
                    Button("导出 JSON…") { export(.json) }
                }
                .fixedSize().disabled(exportTask != nil)
                .accessibilityLabel("导出本次完整处理清单")
                .accessibilityIdentifier("review.export")
            }
            Text(exportMessage ?? "导出包含本次全部记录、完整本机路径和失败详情。分享前请检查隐私信息。")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
    }

    private func export(_ format: BatchReviewReport.Format) {
        guard exportTask == nil, let url = model.reviewDestination(format) else { return }
        exportMessage = "正在导出…"
        let report = report
        let worker = Task.detached(priority: .utility) { try report.export(format, to: url) }
        exportTask = Task {
            defer { exportTask = nil }
            do {
                try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { exportMessage = "已导出至 \(url.path)" }
            } catch {
                if !Task.isCancelled { exportMessage = "导出失败，请检查保存位置和权限。\(error.localizedDescription)" }
            }
        }
    }
}

private struct BatchReviewRow: View {
    let row: BatchReviewReport.Row
    private var label: String {
        switch row.status {
        case .success: "checkmark.circle"
        case .failure: "exclamationmark.triangle"
        case .unfinished: "pause.circle"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Label(row.status.rawValue, systemImage: label).frame(minWidth: 64, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.input).lineLimit(1).truncationMode(.middle).help(row.input)
                if let clip = row.videoRange {
                    Text("\(clip.title) · \(clip.range.displayString())").font(.caption.monospacedDigit())
                }
                if let output = row.output {
                    Text(output).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(output)
                } else if let reason = row.reason {
                    Text(reason).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(row.inputBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知")
                if row.output != nil {
                    Text(row.outputBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "未知")
                }
            }.font(.caption.monospacedDigit())
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
    }
}
