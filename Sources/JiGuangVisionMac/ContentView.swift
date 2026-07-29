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

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var isDropTarget = false
    @State private var showsLogs = false
    @State private var showsAdvancedSettings = false
    @State private var showsCompletedOutputs = true
    @State private var showsFailures = true

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(nsColor: .windowBackgroundColor), Color.green.opacity(0.055)],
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
        .alert("JiGuang Vision Mac", isPresented: Binding(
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
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(LinearGradient(colors: [.green.opacity(0.85), .teal], startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "sparkles.rectangle.stack.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 2) {
                Text("JiGuang Vision Mac")
                    .font(.title2.weight(.semibold))
                Text("JiGuang 制作 · 本地 AI 图片与视频增强")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Label("Apple Silicon", systemImage: "apple.logo")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(.thinMaterial, in: Capsule())
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 14)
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

    private var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionTitle("处理设置", systemImage: "slider.horizontal.3")
                Spacer()
                Label("自动保存", systemImage: "checkmark.icloud")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.isTaskConfigurationFrozen {
                    Label("续跑配置已锁定", systemImage: "lock.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("settings.lockedState")
                }
                Button("恢复默认", action: model.restoreDefaultSettings)
                    .font(.caption)
                    .accessibilityLabel("恢复默认处理设置")
                    .accessibilityIdentifier("settings.restoreDefaults")
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 14) {
                if model.mode == .imageUpscale {
                    settingField("处理方式") {
                        VStack(alignment: .leading, spacing: 5) {
                            Picker("处理方式", selection: $model.options.imageEngine) {
                                ForEach(ImageProcessingEngine.allCases) { engine in
                                    Text(engine.title).tag(engine)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("settings.imageEngine")
                            Text(model.options.imageEngine.summary)
                                .font(.caption2)
                                .foregroundStyle(model.usesGenerativeImageEngine ? Color.orange : Color.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if !model.selectedFiles.isEmpty {
                                if model.isGeneratingPreview {
                                    HStack(spacing: 7) {
                                        ProgressView().controlSize(.mini)
                                        Text(model.previewStage)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Button("取消", action: model.cancelPreview)
                                            .font(.caption2)
                                            .buttonStyle(.plain)
                                            .foregroundStyle(.red)
                                            .accessibilityLabel("取消局部对比")
                                            .accessibilityIdentifier("preview.cancel")
                                    }
                                } else {
                                    Button(action: model.generateEnginePreview) {
                                        Label("忠实 / 生成式局部对比", systemImage: "square.split.2x1.fill")
                                    }
                                    .font(.caption2)
                                    .buttonStyle(.plain)
                                    .foregroundStyle(.green)
                                    .disabled(!model.canGenerateEnginePreview)
                                    .help(model.toolStatus.generativeImageReady
                                          ? "对同一个 128×128 主体局部同时执行两种 4x 引擎，直接判断哪个结果更合适"
                                          : "请先安装 VOSR Core ML 模型包")
                                    .accessibilityLabel("忠实与生成式局部对比")
                                    .accessibilityIdentifier("preview.compareEngines")
                                }
                            }
                        }
                    }
                }
                if model.mode.performsUpscale && !model.usesGenerativeImageEngine {
                    settingField("超分模型") {
                        VStack(alignment: .leading, spacing: 3) {
                            Picker("超分模型", selection: $model.options.model) {
                                ForEach(UpscaleModel.allCases) { Text($0.title).tag($0) }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .help("真实照片选照片模型；漫画、AI 插画选“动漫插画（细节）”；动画视频选“动漫视频（快速）”")
                            .accessibilityIdentifier("settings.upscaleModel")
                            Text(model.options.model.summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            if model.mode == .imageUpscale && !model.selectedFiles.isEmpty && !model.isGeneratingPreview {
                                Button(action: model.generatePreview) {
                                    Label("比较忠实超分模型", systemImage: "square.split.2x1")
                                }
                                .font(.caption2)
                                .buttonStyle(.plain)
                                .foregroundStyle(.green)
                                .disabled(!model.canGeneratePreview)
                                .help("自动寻找人脸或主体，只处理一个 320×320 局部来比较忠实模型")
                                .accessibilityLabel("比较忠实超分模型")
                                .accessibilityIdentifier("preview.compareModels")
                            }
                        }
                    }
                }
                if model.mode.performsUpscale {
                    settingField("放大倍率") {
                        if model.usesGenerativeImageEngine {
                            HStack {
                                Text("4x（固定）").fontWeight(.medium)
                                Spacer()
                                Label("VOSR 原生倍率", systemImage: "lock.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Picker("放大倍率", selection: $model.options.scale) {
                                Text("2x").tag(2)
                                Text("3x").tag(3)
                                Text("4x").tag(4)
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .accessibilityIdentifier("settings.upscaleFactor")
                        }
                    }
                }
                if model.mode.performsUpscale && !model.usesGenerativeImageEngine {
                    settingField("显存分块") {
                        Picker("显存分块", selection: $model.options.tileSize) {
                            Text("自动").tag(0)
                            Text("128").tag(128)
                            Text("256").tag(256)
                            Text("512").tag(512)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("settings.tileSize")
                    }
                }
                if model.usesGenerativeImageEngine {
                    settingField("随机种子") {
                        Stepper(value: $model.options.generativeSeed, in: 0...999_999) {
                            Text("\(model.options.generativeSeed)").monospacedDigit()
                        }
                        .help("相同输入、模型和种子会得到可复现结果；更换种子会生成另一组细节")
                        .accessibilityLabel("生成式随机种子")
                        .accessibilityIdentifier("settings.generativeSeed")
                    }
                    settingField("生成后校色") {
                        Picker("生成后校色", selection: $model.options.generativeColorAlignment) {
                            ForEach(GenerativeColorAlignment.allCases) { alignment in
                                Text(alignment.title).tag(alignment)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("settings.colorAlignment")
                    }
                }
                if model.mode.performsInterpolation {
                    settingField("目标帧率") {
                        Picker("目标帧率", selection: $model.options.interpolationFactor) {
                            Text("2x").tag(2)
                            Text("4x").tag(4)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("settings.interpolationFactor")
                    }
                }
                if !model.mode.expectsImages {
                    settingField("视频编码") {
                        Picker("视频编码", selection: $model.options.videoCodec) {
                            ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("settings.videoCodec")
                    }
                    settingField("视频质量") {
                        Picker("视频质量", selection: $model.options.videoQuality) {
                            ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("settings.videoQuality")
                    }
                    settingField("每段临时空间上限") {
                        HStack {
                            Slider(value: $model.options.chunkStorageLimitGB, in: 2...16, step: 1)
                                .accessibilityLabel("每段临时空间上限")
                                .accessibilityValue("\(Int(model.options.chunkStorageLimitGB)) GB")
                                .accessibilityIdentifier("settings.chunkStorageLimit")
                            Text("\(Int(model.options.chunkStorageLimitGB)) GB")
                                .monospacedDigit()
                                .frame(width: 42, alignment: .trailing)
                        }
                    }
                }
                settingField("输出目录") {
                    HStack {
                        Text(model.options.outputDirectory?.path ?? "素材旁的 JiGuang Vision Output")
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if model.options.outputDirectory != nil {
                            Button(action: model.useDefaultOutputDirectory) {
                                Image(systemName: "arrow.uturn.backward.circle")
                            }
                            .buttonStyle(.plain)
                            .help("恢复为素材旁的默认输出目录")
                            .accessibilityLabel("恢复默认输出目录")
                            .accessibilityIdentifier("settings.useDefaultOutputDirectory")
                        }
                        Button("选择…", action: model.chooseOutputDirectory)
                            .accessibilityLabel("选择输出目录")
                            .accessibilityIdentifier("settings.chooseOutputDirectory")
                    }
                }
            }
            if model.usesGenerativeImageEngine {
                Label {
                    Text("这是创意重建，不是真实细节恢复。人脸、文字、标志和证件可能被改写；重要素材请保留原图，并与“忠实超分”结果对照。")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "wand.and.stars.inverse")
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.orange.opacity(0.22), lineWidth: 1)
                }
            }
            DisclosureGroup("高级质量与保真设置", isExpanded: $showsAdvancedSettings) {
                VStack(alignment: .leading, spacing: 12) {
                    if model.mode.performsUpscale && !model.usesGenerativeImageEngine {
                        Toggle(isOn: $model.options.useTTA) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("TTA 自集成增强")
                                Text("多方向推理后融合，可能改善边缘和细节，但会显著增加处理时间。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("TTA 自集成增强")
                        .accessibilityHint("多方向推理后融合，可能改善边缘和细节，但会显著增加处理时间")
                        .accessibilityIdentifier("settings.useTTA")
                    }
                    if !model.mode.expectsImages {
                        Toggle(isOn: $model.options.preserveMetadata) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("保留媒体元数据与章节")
                                Text("输出会保留来源文件可兼容的标题、日期及章节，并保留全部音轨。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityLabel("保留媒体元数据与章节")
                        .accessibilityHint("输出会保留来源文件可兼容的标题、日期、章节和全部音轨")
                        .accessibilityIdentifier("settings.preserveMetadata")
                    }
                }
                .padding(.top, 10)
            }
            .font(.subheadline)
        }
        .disabled(model.isProcessing || model.isInstallingGenerativeModels || model.isTaskConfigurationFrozen)
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var environment: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                sectionTitle("本机环境", systemImage: "cpu")
                Spacer()
                Button("导出诊断", action: model.exportDiagnostics)
                    .font(.caption)
                    .accessibilityLabel("导出环境诊断")
                    .accessibilityIdentifier("environment.exportDiagnostics")
                Button("重新检查", action: model.refreshTools)
                    .font(.caption)
                    .accessibilityLabel("重新检查本机环境")
                    .accessibilityIdentifier("environment.refresh")
            }
            HStack(spacing: 16) {
                statusPill("FFmpeg", identifier: "environment.ffmpeg", ready: model.toolStatus.ffmpeg != nil)
                statusPill(
                    "Real-ESRGAN",
                    identifier: "environment.realESRGAN",
                    ready: model.toolStatus.realESRGAN != nil && model.toolStatus.realESRGANModels != nil
                )
                statusPill(
                    "RIFE 4.6",
                    identifier: "environment.rife",
                    ready: model.toolStatus.rife != nil && model.toolStatus.rifeModel != nil
                )
                statusPill("VOSR Core ML", identifier: "environment.vosr", ready: model.toolStatus.generativeImageReady)
                Spacer()
                Text(model.environmentSummary)
                    .font(.caption)
                    .foregroundStyle(model.environmentReady ? Color.secondary : Color.orange)
                    .accessibilityLabel("本机环境状态")
                    .accessibilityValue(model.environmentSummary)
                    .accessibilityIdentifier("environment.summary")
            }
            if model.isInstallingGenerativeModels {
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.modelInstallStage).font(.caption.weight(.semibold))
                            Text(model.modelInstallDetail)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer()
                        Text(model.modelInstallProgress, format: .percent.precision(.fractionLength(0)))
                            .font(.caption.monospacedDigit())
                        Button("取消", action: model.cancelGenerativeModelInstall)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityLabel("取消 VOSR 模型安装")
                            .accessibilityIdentifier("environment.cancelModelInstall")
                    }
                    ProgressView(value: model.modelInstallProgress).tint(.green)
                }
            } else {
                HStack {
                    Text("VOSR 模型独立分发；同版本 Release 提供模型包，安装前后会完整校验。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("从 Release 获取模型包…", action: model.openReleaseDownloads)
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .accessibilityLabel("从 GitHub Release 获取 VOSR 模型包")
                        .accessibilityIdentifier("environment.downloadVOSR")
                    Button(model.toolStatus.generativeImageReady ? "重新校验或安装 VOSR…" : "安装 VOSR 模型包…") {
                        model.chooseAndInstallGenerativeModels()
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .tint(.green)
                    .accessibilityIdentifier("environment.installVOSR")
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.48), in: RoundedRectangle(cornerRadius: 14))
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

    private func settingField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            content()
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        }
    }

    private func sectionTitle(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage).font(.headline)
    }

    private func statusPill(_ title: String, identifier: String, ready: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(ready ? Color.green : Color.orange).frame(width: 7, height: 7)
            Text(title)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background((ready ? Color.green : Color.orange).opacity(0.1), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ready ? "已就绪" : "缺失")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(identifier)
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

private struct EnginePreviewComparisonSheet: View {
    let comparison: EnginePreviewComparison
    let chooseEngine: (ImageProcessingEngine) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("忠实 / 生成式局部对比").font(.title2.weight(.semibold))
                    Text("\(comparison.inputName) · \(comparison.cropKind) · 同一 128×128 局部、同为 4x")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭", action: close)
                    .accessibilityLabel("关闭忠实与生成式局部对比")
                    .accessibilityIdentifier("preview.engineSheet.close")
            }

            HStack(alignment: .top, spacing: 14) {
                imageCard(
                    title: "原始局部",
                    subtitle: "仅供对照",
                    url: comparison.originalURL,
                    engine: nil
                )
                imageCard(
                    title: "忠实超分",
                    subtitle: comparison.faithfulModel.title,
                    url: comparison.faithfulURL,
                    engine: .faithful
                )
                imageCard(
                    title: "生成式重绘",
                    subtitle: "VOSR · 种子 \(comparison.seed) · \(comparison.colorAlignment.title)",
                    url: comparison.generativeURL,
                    engine: .generative
                )
            }

            Label("生成式结果可能更锐利，但细节是模型推断而非事实恢复。文字、标志、证件与重要人脸优先选择忠实超分。", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
        .padding(22)
        .frame(minWidth: 1050, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func imageCard(
        title: String,
        subtitle: String,
        url: URL,
        engine: ImageProcessingEngine?
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(height: 32, alignment: .topLeading)
            Group {
                if let image = NSImage(contentsOf: url) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    Label("无法显示预览", systemImage: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 360, maxHeight: 420)
            .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))

            if let engine {
                Button("使用此处理方式") { chooseEngine(engine) }
                    .buttonStyle(.borderedProminent)
                    .tint(engine == .faithful ? .green : .orange)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("使用\(engine.title)")
                    .accessibilityIdentifier("preview.chooseEngine.\(engine.rawValue)")
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct PreviewComparisonSheet: View {
    let comparison: PreviewComparison
    let chooseModel: (UpscaleModel) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("智能局部对比").font(.title2.weight(.semibold))
                    Text("\(comparison.inputName) · \(comparison.cropKind)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("关闭", action: close)
                    .accessibilityLabel("关闭智能局部对比")
                    .accessibilityIdentifier("preview.modelSheet.close")
            }

            HStack(alignment: .top, spacing: 14) {
                imageCard(
                    title: "原始局部",
                    subtitle: "320×320 裁切",
                    url: comparison.originalURL,
                    model: nil
                )
                imageCard(
                    title: comparison.leftModel.title,
                    subtitle: comparison.leftModel.summary,
                    url: comparison.leftURL,
                    model: comparison.leftModel
                )
                imageCard(
                    title: comparison.rightModel.title,
                    subtitle: comparison.rightModel.summary,
                    url: comparison.rightURL,
                    model: comparison.rightModel
                )
            }

            Label("预览使用同一局部进行原生 4x 推理；选择只会更新模型设置，不会开始整图处理。", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(minWidth: 1050, minHeight: 620)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func imageCard(
        title: String,
        subtitle: String,
        url: URL,
        model: UpscaleModel?
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.headline)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(height: 32, alignment: .topLeading)
            Group {
                if let image = NSImage(contentsOf: url) {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.badge.exclamationmark").font(.largeTitle)
                        Text("无法显示预览").font(.caption)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 360, maxHeight: 420)
            .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))

            if let model {
                Button("使用此模型") { chooseModel(model) }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("使用\(model.title)")
                    .accessibilityIdentifier("preview.chooseModel.\(model.rawValue)")
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
    }
}
