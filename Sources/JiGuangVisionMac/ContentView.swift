import AppKit
import JiGuangVisionCore
import SwiftUI
import UniformTypeIdentifiers

private final class DropURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var indexedURLs: [(index: Int, url: URL)] = []

    func append(_ url: URL, at index: Int) {
        lock.lock()
        indexedURLs.append((index, url))
        lock.unlock()
    }

    func orderedURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return indexedURLs.sorted { $0.index < $1.index }.map(\.url)
    }
}

@MainActor
private enum BrandAssets {
    static let appIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "AppIcon", withExtension: "png") else {
            return nil
        }
        return NSImage(contentsOf: url)
    }()
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var isDropTarget = false
    @State private var showsLogs = false
    @State var showsAdvancedSettings = false
    @State private var showsCompletedOutputs = true
    @State private var showsFailures = true

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(nsColor: .windowBackgroundColor),
                    Color.indigo.opacity(0.055),
                    Color.cyan.opacity(0.025)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                Divider()
                ScrollView {
                    VStack(spacing: 18) {
                        modePicker
                        dropZone
                        if model.interruptedSession != nil { interruptedSessionPanel }
                        if !model.selectedFiles.isEmpty { fileQueue }
                        if model.showsModelRecommendation { modelRecommendationPanel }
                        settings
                        environment
                        if model.isProcessing
                            || model.progress > 0
                            || !model.completedOutputs.isEmpty
                            || !model.failedItems.isEmpty
                            || model.recoveryWarning != nil
                            || model.interruptedSession != nil
                            || (model.stage == "处理已暂停" && !model.logLines.isEmpty) {
                            progressPanel
                        }
                        attribution
                    }
                    .padding(24)
                    .frame(maxWidth: 1120)
                    .frame(maxWidth: .infinity)
                }
                Divider()
                actionBar
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 1120)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
        .alert("JiGuang Vision", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("好") { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
        .sheet(isPresented: Binding(
            get: { model.hasPreviewComparison },
            set: { if !$0 { model.closePreview() } }
        )) {
            if let comparison = model.previewComparison {
                PreviewComparisonSheet(
                    comparison: comparison,
                    chooseModel: model.choosePreviewModel,
                    close: model.closePreview
                )
            } else if let comparison = model.enginePreviewComparison {
                EnginePreviewComparisonSheet(
                    comparison: comparison,
                    chooseEngine: model.choosePreviewEngine,
                    close: model.closePreview
                )
            }
        }
        .onAppear { model.refreshTools() }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Group {
                if let appIcon = BrandAssets.appIcon {
                    Image(nsImage: appIcon)
                        .resizable()
                        .interpolation(.high)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [.indigo, .cyan],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(width: 66, height: 66)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text("JiGuang Vision")
                    .font(.system(size: 26, weight: .semibold))
                Text("本地 AI 影像增强工作室")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            Spacer()

            HStack(spacing: 8) {
                brandBadge("完全本地", systemImage: "lock.shield.fill")
                brandBadge("Apple Silicon", systemImage: "apple.logo")
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 12)
        .background {
            LinearGradient(
                colors: [Color.indigo.opacity(0.10), Color.cyan.opacity(0.035), .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private func brandBadge(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(.thinMaterial, in: Capsule())
    }

    private var modePicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("选择任务", systemImage: "square.grid.2x2")
            HStack(spacing: 10) {
                ForEach(TaskMode.allCases) { mode in
                    Button {
                        guard !model.isProcessing else { return }
                        withAnimation(.easeInOut(duration: 0.18)) { model.mode = mode }
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Image(systemName: icon(for: mode))
                                    .font(.title3)
                                Spacer()
                                if model.mode == mode {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.green)
                                }
                            }
                            Text(mode.title).font(.headline)
                            Text(mode.shortDescription)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .frame(maxWidth: .infinity, minHeight: 88, alignment: .leading)
                        .padding(14)
                        .background(
                            model.mode == mode ? Color.green.opacity(0.13) : Color(nsColor: .controlBackgroundColor).opacity(0.7),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(model.mode == mode ? Color.green.opacity(0.8) : Color.secondary.opacity(0.15), lineWidth: model.mode == mode ? 1.5 : 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                    .accessibilityLabel(mode.title)
                    .accessibilityValue(model.mode == mode ? "已选择" : "未选择")
                    .accessibilityHint(mode.shortDescription)
                    .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                    .accessibilityIdentifier("mode.\(mode.rawValue)")
                }
            }
        }
    }

    private var dropZone: some View {
        VStack(spacing: 12) {
            if model.isScanningFiles {
                ProgressView()
                    .controlSize(.large)
                Text("正在后台扫描素材")
                    .font(.headline)
                Text(model.fileScanDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Button("取消扫描", action: model.cancelFileScan)
                    .buttonStyle(.bordered)
                    .foregroundStyle(.red)
                    .accessibilityLabel("取消文件夹扫描")
                    .accessibilityIdentifier("input.cancelFolderScan")
            } else {
                Image(systemName: model.mode.expectsImages ? "photo.on.rectangle.angled" : "film.stack")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(isDropTarget ? .green : .secondary)
                    .accessibilityHidden(true)
                Text(model.mode.expectsImages ? "拖放图片到这里" : "拖放视频到这里")
                    .font(.headline)
                Text(model.fileScanDetail.isEmpty ? "支持多选，也可以扫描整个文件夹" : model.fileScanDetail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack {
                    Button("选择文件", action: model.chooseFiles)
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .accessibilityLabel(model.mode.expectsImages ? "选择图片" : "选择视频")
                        .accessibilityHint("打开文件选择窗口，可一次选择多个素材")
                        .accessibilityIdentifier("input.chooseFiles")
                        .disabled(model.isTaskConfigurationFrozen)
                    Button("选择文件夹", action: model.chooseFolder)
                        .buttonStyle(.bordered)
                        .accessibilityLabel("选择素材文件夹")
                        .accessibilityHint("递归扫描文件夹中的兼容素材")
                        .accessibilityIdentifier("input.chooseFolder")
                        .disabled(model.isTaskConfigurationFrozen)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 170)
        .background(
            isDropTarget ? Color.green.opacity(0.12) : Color(nsColor: .controlBackgroundColor).opacity(0.55),
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: isDropTarget ? 2 : 1, dash: [7, 6]))
                .foregroundStyle(isDropTarget ? Color.green : Color.secondary.opacity(0.35))
        }
        .onDrop(of: [UTType.fileURL.identifier], isTargeted: $isDropTarget) { providers in
            guard !model.isProcessing, !model.isScanningFiles, !model.isTaskConfigurationFrozen else { return false }
            return handleDrop(providers)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(model.mode.expectsImages ? "图片导入区" : "视频导入区")
        .accessibilityHint("可拖入多个文件，也可使用选择文件或选择文件夹按钮")
        .accessibilityIdentifier("input.dropZone")
    }

    private var fileQueue: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("任务列表", systemImage: "list.bullet.rectangle")
                Spacer()
                Text("\(model.selectedFiles.count) 个文件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("清空", action: model.clearFiles)
                    .font(.caption)
                    .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                    .accessibilityLabel("清空任务列表")
                    .accessibilityIdentifier("queue.clear")
            }
            Group {
                if model.selectedFiles.count > 8 {
                    ScrollView { fileQueueRows }
                        .frame(height: 330)
                } else {
                    fileQueueRows
                }
            }
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.62), in: RoundedRectangle(cornerRadius: 12))
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("queue.list")
    }

    private var fileQueueRows: some View {
        LazyVStack(spacing: 0) {
            ForEach(model.selectedFiles, id: \.self) { url in
                HStack(spacing: 10) {
                    Image(systemName: model.mode.expectsImages ? "photo" : "film")
                        .frame(width: 24)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.lastPathComponent).lineLimit(1)
                        Text(url.deletingLastPathComponent().path)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Button { model.remove(url) } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                    .accessibilityLabel("移除 \(url.lastPathComponent)")
                    .accessibilityHint("从任务列表中移除，不会删除原文件")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                if url != model.selectedFiles.last { Divider().padding(.leading, 46) }
            }
        }
    }

    private var interruptedSessionPanel: some View {
        Group {
            if let session = model.interruptedSession {
                HStack(alignment: .top, spacing: 13) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.title2)
                        .foregroundStyle(.orange)
                        .frame(width: 30)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.isTaskConfigurationLocked ? "任务已安全暂停" : "发现上次未正常结束的任务")
                            .font(.headline)
                        Text("剩余 \(session.remainingInputs.count) 个素材；已完成 \(session.completedOutputs.count) 个结果会保留，不会重复计算。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(session.startedAt, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    Button(model.isTaskConfigurationLocked ? "放弃剩余任务" : "忽略", action: model.requestDismissInterruptedSession)
                        .buttonStyle(.bordered)
                        .accessibilityLabel(model.isTaskConfigurationLocked ? "放弃剩余任务并保留已完成输出" : "忽略上次任务")
                        .accessibilityIdentifier("recovery.dismiss")
                    if !model.isTaskConfigurationLocked {
                        Button("恢复任务", action: model.restoreInterruptedSession)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .accessibilityLabel("恢复上次未完成任务")
                            .accessibilityIdentifier("recovery.restore")
                    }
                }
                .padding(15)
                .background(Color.orange.opacity(0.075), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(Color.orange.opacity(0.3), lineWidth: 1)
                }
            }
        }
    }

    private var modelRecommendationPanel: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: model.isAnalyzingRecommendation ? "viewfinder" : "sparkles")
                .font(.title3)
                .foregroundStyle(.green)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)

            if model.isAnalyzingRecommendation {
                VStack(alignment: .leading, spacing: 4) {
                    Text("正在判断素材类型…").font(.subheadline.weight(.semibold))
                    Text("使用 macOS 本地 Vision 抽样分析，不上传文件，也不会自动修改参数。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                ProgressView().controlSize(.small)
            } else if let recommendation = model.modelRecommendation {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Text("素材建议：\(recommendation.family.title)")
                            .font(.subheadline.weight(.semibold))
                        Text(recommendation.confidenceTitle)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.green.opacity(0.13), in: Capsule())
                    }
                    Text(recommendation.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)

                if model.recommendationWasApplied {
                    Label("已采用 \(recommendation.recommendedModel.title)", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                    Button("撤销", action: model.undoModelRecommendation)
                        .font(.caption)
                        .accessibilityLabel("撤销模型建议")
                        .accessibilityIdentifier("recommendation.undo")
                } else if recommendation.isCompatible(with: model.options.model) {
                    Label("当前模型类别合适", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.green)
                } else {
                    Button("采用 \(recommendation.recommendedModel.title)", action: model.applyModelRecommendation)
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.small)
                        .accessibilityIdentifier("recommendation.apply")
                }

                Button(action: model.dismissModelRecommendation) {
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("关闭本次建议")
                .accessibilityLabel("关闭素材建议")
                .accessibilityIdentifier("recommendation.dismiss")
            }
        }
        .padding(14)
        .background(Color.green.opacity(0.065), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.green.opacity(0.22), lineWidth: 1)
        }
    }

    private var progressPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.stage)
                        .font(.headline)
                        .accessibilityIdentifier("processing.stage")
                    Text(model.stageDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("processing.stageDetail")
                }
                Spacer()
                Text(model.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.title3.monospacedDigit().weight(.semibold))
            }
            ProgressView(value: model.progress)
                .tint(model.failedItems.isEmpty ? .green : .orange)
                .accessibilityLabel("任务进度")
                .accessibilityValue(Text(String(format: "%.0f%%", model.progress * 100)))
                .accessibilityIdentifier("processing.progress")

            if let recoveryWarning = model.recoveryWarning {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(.orange)
                    Text(recoveryWarning)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    if model.canRetryRecoveryCleanup {
                        Button("重试清理", action: model.retryRecoveryCleanup)
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .accessibilityLabel("重试清理暂存目录与恢复记录")
                            .accessibilityIdentifier("recovery.retryCleanup")
                    } else if model.canRetryContinuationSave {
                        Button("重试保存续跑点", action: model.retryContinuationSave)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .accessibilityLabel("重试保存安全续跑点")
                            .accessibilityIdentifier("recovery.retryContinuationSave")
                    }
                }
                .padding(10)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
            }

            if !model.completedOutputs.isEmpty || !model.failedItems.isEmpty {
                HStack {
                    if !model.completedOutputs.isEmpty {
                        Label("成功 \(model.completedOutputs.count) 个", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .accessibilityLabel("成功 \(model.completedOutputs.count) 个")
                            .accessibilityIdentifier("processing.successCount")
                    }
                    if !model.failedItems.isEmpty {
                        Label("失败 \(model.failedItems.count) 个", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityLabel("失败 \(model.failedItems.count) 个")
                            .accessibilityIdentifier("processing.failureCount")
                    }
                    Spacer()
                    if !model.failedItems.isEmpty && !model.isProcessing {
                        Button("仅重试失败项", action: model.retryFailed)
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .accessibilityLabel("仅重试失败项")
                            .accessibilityHint("修复源文件或参数后重新处理失败项，已经完成的输出不会重复计算")
                            .accessibilityIdentifier("processing.retryFailures")
                    }
                    if !model.completedOutputs.isEmpty {
                        Button("在 Finder 中显示全部", action: model.openOutputFolder)
                            .accessibilityLabel("在 Finder 中显示全部输出")
                            .accessibilityIdentifier("outputs.revealAll")
                    }
                }
                .font(.subheadline)
            }

            if !model.completedOutputs.isEmpty {
                DisclosureGroup("成功输出", isExpanded: $showsCompletedOutputs) {
                    VStack(spacing: 0) {
                        ForEach(model.completedOutputs, id: \.self) { output in
                            HStack(spacing: 9) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(output.lastPathComponent).lineLimit(1)
                                    Text(output.deletingLastPathComponent().path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Button("显示") { model.revealOutput(output) }
                                    .font(.caption)
                                    .accessibilityLabel("在 Finder 中显示 \(output.lastPathComponent)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            if output != model.completedOutputs.last { Divider().padding(.leading, 40) }
                        }
                    }
                    .background(Color.green.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                    .padding(.top, 6)
                }
                .font(.caption)
            }

            if !model.failedItems.isEmpty {
                DisclosureGroup("失败明细", isExpanded: $showsFailures) {
                    VStack(spacing: 0) {
                        ForEach(Array(model.failedItems.enumerated()), id: \.offset) { index, failure in
                            HStack(alignment: .top, spacing: 9) {
                                Image(systemName: "exclamationmark.octagon.fill")
                                    .foregroundStyle(.orange)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(failure.input.lastPathComponent)
                                        .font(.caption.weight(.semibold))
                                        .accessibilityIdentifier("processing.failure.\(index).filename")
                                    Text(DiagnosticPrivacy.safeFailureSummary(failure.message))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .accessibilityIdentifier("processing.failure.\(index).message")
                                    DisclosureGroup("完整技术详情（可能含路径）") {
                                        Text(failure.message)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .textSelection(.enabled)
                                            .accessibilityIdentifier("processing.failure.\(index).technicalDetails")
                                    }
                                    .font(.caption2)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            if failure.input != model.failedItems.last?.input { Divider().padding(.leading, 40) }
                        }
                    }
                    .background(Color.orange.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
                    .padding(.top, 6)
                }
                .font(.caption)
            }

            DisclosureGroup("处理日志", isExpanded: $showsLogs) {
                ScrollView {
                    Text(model.logLines.joined(separator: "\n"))
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 150)
                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white.opacity(0.88))
                HStack {
                    Spacer()
                    Button("导出诊断", action: model.exportDiagnostics)
                        .font(.caption)
                        .accessibilityLabel("导出处理诊断")
                        .accessibilityIdentifier("processing.exportDiagnostics")
                    Button("复制脱敏摘要", action: model.copyLog)
                        .font(.caption)
                        .accessibilityLabel("复制脱敏诊断摘要")
                        .accessibilityIdentifier("processing.copyLog")
                    Button("复制完整日志…", action: model.copyFullLog)
                        .font(.caption)
                        .accessibilityLabel("复制包含隐私信息的完整日志")
                        .accessibilityIdentifier("processing.copyFullLog")
                }
            }
            .font(.caption)
        }
        .padding(16)
        .background(Color.green.opacity(0.075), in: RoundedRectangle(cornerRadius: 16))
    }

    private var actionBar: some View {
        HStack {
            if model.isInstallingGenerativeModels {
                Label(model.modelInstallStage, systemImage: "externaldrive.badge.timemachine")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            } else if model.isScanningFiles {
                Label(model.fileScanDetail, systemImage: "folder.badge.gearshape")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            } else if !model.environmentReady {
                Label(
                    model.usesGenerativeImageEngine
                        ? "请从同版本 Release 获取并安装 VOSR Core ML 模型包"
                        : "应用组件不完整，请重新下载同版本完整应用",
                    systemImage: "exclamationmark.triangle.fill"
                )
                    .font(.subheadline)
                    .foregroundStyle(.orange)
                Button(model.usesGenerativeImageEngine ? "获取模型包" : "重新下载", action: model.openReleaseDownloads)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("environment.openRelease")
            } else if model.isGeneratingPreview {
                Label(model.previewStage, systemImage: "square.split.2x1")
                    .font(.subheadline)
                    .foregroundStyle(.green)
            } else {
                Text(actionBarStatusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if model.isProcessing {
                Button("取消任务", action: model.cancel)
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .accessibilityIdentifier("processing.cancel")
            } else {
                Button(action: model.start) {
                    Label(model.startActionTitle, systemImage: "play.fill")
                        .frame(minWidth: 150)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(.green)
                .disabled(!model.canStart)
                .accessibilityLabel(model.startActionTitle)
                .accessibilityHint(model.startActionHint)
                .accessibilityIdentifier("processing.start")
            }
        }
    }

    private var actionBarStatusText: String {
        if model.isTaskConfigurationLocked {
            return "续跑点已保存，只会处理剩余素材"
        }
        if !model.failedItems.isEmpty {
            return "已完成结果会保留，只重试失败项"
        }
        return model.selectedFiles.isEmpty ? "添加素材后即可开始" : "输出文件名将自动生成"
    }

    private var attribution: some View {
        VStack(spacing: 4) {
            Text("JiGuang 开发 · 为 Apple Silicon 打造的本地图片与视频增强工具")
            Text("技术组件：FFmpeg · Real-ESRGAN · RIFE / ncnn · VOSR · Core ML · Metal")
            Text(versionDescription)
                .accessibilityIdentifier("app.version")
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .multilineTextAlignment(.center)
        .padding(.top, 4)
    }

    private var versionDescription: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        return "版本 \(version)（构建 \(build)）"
    }

    private func icon(for mode: TaskMode) -> String {
        switch mode {
        case .imageUpscale: return "photo.badge.arrow.down"
        case .videoUpscale: return "4k.tv"
        case .videoInterpolate: return "figure.run.motion"
        case .videoEnhance: return "wand.and.stars"
        }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let candidates = providers.enumerated().filter {
            $0.element.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
        }
        guard !candidates.isEmpty else { return false }

        let group = DispatchGroup()
        let collector = DropURLCollector()
        for (index, provider) in candidates {
            group.enter()
            provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                defer { group.leave() }
                guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                collector.append(url, at: index)
            }
        }

        group.notify(queue: .main) {
            let urls = collector.orderedURLs()
            guard !urls.isEmpty else { return }
            Task { @MainActor in model.addURLs(urls) }
        }
        return true
    }
}
