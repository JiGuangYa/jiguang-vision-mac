import JiGuangVisionCore
import SwiftUI

struct InspectorModels: InspectorSection {
    let actions: InspectorActions
    let images: Bool
    let engine: ImageProcessingEngine
    let sizingByScale: Bool
    let selectedModel: UpscaleModel
    let customName: String?
    let customModels: [CustomModelRecord]
    let managing: Bool
    let importing: Bool
    let importProgress: Double
    let importDetail: String
    let videoEstimate: VideoUpscaleEstimateSummary?
    let imageEstimate: ImageUpscaleEstimateSummary?
    let hasInputs: Bool
    let videoInput: URL?
    let generatingPreview: Bool
    let cancellingPreview: Bool
    let canPreview: Bool
    let canCompareEngines: Bool
    let generativeReady: Bool

    var body: some View {
        Section("模型") {
            if images {
                Picker(selection: actions.options.imageEngine) {
                    ForEach(ImageProcessingEngine.allCases) { engine in
                        Text(engine.title).tag(engine)
                            .disabled(engine == .generative && !sizingByScale)
                    }
                } label: {
                    Text("处理方式")
                    Text(engine.summary)
                }
                .pickerStyle(.menu)
                .accessibilityLabel("处理方式")
                .accessibilityIdentifier("settings.imageEngine")
                if !sizingByScale {
                    Text("适配显示器目前仅支持忠实超分").font(.caption).foregroundStyle(.secondary)
                }
                if engine == .generative {
                    GenerativeOutputNotice()
                        .accessibilityIdentifier("settings.generativeOutputNotice")
                }
            }
            if !images || engine == .faithful {
                Picker(selection: Binding(
                    get: { model.options.customModelName.map { "custom:\($0)" } ?? "builtin:\(model.options.model.rawValue)" },
                    set: { selection in
                        guard model.allowTaskConfigurationEditing() else { return }
                        var options = model.options
                        if selection.hasPrefix("custom:") {
                            let name = String(selection.dropFirst("custom:".count))
                            options.customModelName = name
                            if let record = customModels.first(where: { $0.name == name }),
                               record.nativeScale != 1, options.scale == 1 {
                                options.scale = 2
                            }
                        } else if selection.hasPrefix("builtin:"),
                                  let builtin = UpscaleModel(rawValue: String(selection.dropFirst("builtin:".count))) {
                            options.model = builtin
                            options.customModelName = nil
                            if options.scale == 1 { options.scale = 2 }
                        }
                        if options != model.options { model.options = options }
                    }
                )) {
                    ForEach(UpscaleModel.allCases) { builtin in
                        Text(builtin.title).tag("builtin:\(builtin.rawValue)")
                    }
                    Divider()
                    ForEach(customModels) { record in
                        Text(record.title).tag("custom:\(record.name)")
                    }
                    if let name = customName, !customModels.contains(where: { $0.name == name }) {
                        Text("\(name)（找不到，请重新导入）").tag("custom:\(name)")
                    }
                } label: {
                    Text("超分模型")
                }
                .pickerStyle(.menu)
                .accessibilityLabel("超分模型")
                .accessibilityIdentifier("settings.upscaleModel")
                Text(model.options.currentModel.summary).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("导入模型…", action: model.chooseAndImportCustomModels)
                        .accessibilityIdentifier("settings.importCustomModel")
                    if !customModels.isEmpty {
                        Button("管理模型…") { model.isManagingCustomModels.toggle() }
                            .accessibilityIdentifier("settings.manageCustomModels")
                    }
                }
                if managing {
                    customModelManagementList
                }
                if importing {
                    ProgressView(value: importProgress)
                    HStack {
                        Text(importDetail).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("取消", action: model.cancelCustomModelImport)
                    }
                }
                if images { imageEstimateRows } else { videoEstimateRows }
            }
            if hasInputs {
                previewComparisonActions
            }
        }
    }

    @ViewBuilder
    private var customModelManagementList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(customModels) { record in
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent {
                        Text(ByteCountFormatter.string(fromByteCount: record.totalBytes, countStyle: .file))
                    } label: {
                        Text(record.title)
                        Text("导入于 \(record.importedAt.formatted(date: .abbreviated, time: .shortened))")
                    }
                    HStack {
                        Button("重命名") { model.renameCustomModel(record) }
                        Button("在访达中显示") { model.revealCustomModel(record) }
                        Button("删除", role: .destructive) { model.removeCustomModel(record) }
                    }
                }
                .padding(.vertical, 3)
                Divider()
            }
        }
        .accessibilityIdentifier("settings.customModelManagementList")
    }

    @ViewBuilder
    private var imageEstimateRows: some View {
        if let estimate = imageEstimate {
            let duration = ImageUpscaleEstimate.durationDescription(seconds: estimate.seconds)
            let pixels = String(format: "%.1f MP", estimate.inputMegapixels)
            let source = estimate.isMeasuredOnThisMac ? "按本机实测速度" : "按参考速度粗估"
            LabeledContent {
                Text(duration).monospacedDigit()
            } label: {
                Text("预计 AI 超分耗时")
                Text("\(estimate.imageCount) 张图片 · \(pixels) · \(source)")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("预计 AI 超分耗时")
            .accessibilityValue("\(duration)，\(estimate.imageCount) 张图片，\(pixels)，\(source)")
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("settings.imageUpscaleEstimate")
            if estimate.suggestsFastModel, let fast = estimate.fastModelSeconds,
               customName == nil, selectedModel != .photoFast {
                LabeledContent {
                    Button("改用", action: model.useFastImageModel)
                        .accessibilityLabel("改用照片快速（轻量）模型")
                        .accessibilityIdentifier("settings.useFastImageModel")
                } label: {
                    Text("照片快速（轻量）预计\(ImageUpscaleEstimate.durationDescription(seconds: fast))")
                    Text(estimate.usesOnlyDoubleScale
                         ? "使用原生 2× 轻量照片模型，适合快速放大和批量处理。"
                         : "轻量照片模型推理更快，细节可能略有减少。")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Expected AI upscaling time for the queued videos, with a one-click
    /// switch when the fast animation model would be much quicker.
    @ViewBuilder
    private var videoEstimateRows: some View {
        if let estimate = videoEstimate {
            LabeledContent {
                Text(VideoUpscaleEstimate.durationDescription(seconds: estimate.seconds))
            } label: {
                Text("预计 AI 超分耗时")
                Text("\(estimate.videoCount) 个视频 · \(estimate.frameCount) 帧 · "
                    + (estimate.isMeasuredOnThisMac ? "按本机实测速度" : "按参考速度粗估，处理后改用本机实测"))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("预计 AI 超分耗时")
            .accessibilityValue(
                "\(VideoUpscaleEstimate.durationDescription(seconds: estimate.seconds))，"
                    + "\(estimate.videoCount) 个视频，\(estimate.frameCount) 帧，"
                    + (estimate.isMeasuredOnThisMac ? "按本机实测速度" : "按参考速度粗估")
            )
            .accessibilityAddTraits(.isStaticText)
            .accessibilityIdentifier("settings.videoUpscaleEstimate")
            if model.suggestsFastVideoModel, let fast = estimate.fastModelSeconds {
                LabeledContent {
                    Button("改用", action: model.useFastVideoModel)
                        .accessibilityLabel("改用动漫视频（快速）模型")
                        .accessibilityIdentifier("settings.useFastVideoModel")
                } label: {
                    Text("改用“动漫视频（快速）”预计\(VideoUpscaleEstimate.durationDescription(seconds: fast))")
                    Text("适合动画素材和快速预览；照片模型细节更好，但逐帧处理视频非常耗时。")
                }
            }
        }
    }

    @ViewBuilder
    private var previewComparisonActions: some View {
        if generatingPreview {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                PreviewStageText(live: model.live)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("取消", action: model.cancelPreview)
                    .disabled(cancellingPreview)
                    .visionInlineActionStyle()
                    .foregroundStyle(.red)
                    .accessibilityLabel("取消局部对比")
                    .accessibilityIdentifier("preview.cancel")
            }
        } else if !images, let videoInput {
            ComparisonVideoControls(model: model, enabled: canPreview)
                .id(videoInput)
        } else if images {
            if engine == .faithful {
                Button(action: model.generatePreview) {
                    Label("比较忠实超分模型", systemImage: "square.split.2x1")
                }
                .visionInlineActionStyle()
                .foregroundStyle(VisionDesign.accent)
                .disabled(!canPreview)
                .help("自动寻找人脸或主体，只处理一个 320×320 局部来比较忠实模型")
                .accessibilityLabel("比较忠实超分模型")
                .accessibilityIdentifier("preview.compareModels")
            }
            Button(action: model.generateEnginePreview) {
                Label("忠实 / 生成式局部对比", systemImage: "square.split.2x1.fill")
            }
            .visionInlineActionStyle()
            .foregroundStyle(VisionDesign.accent)
            .disabled(!canCompareEngines)
            .help(generativeReady
                  ? "对同一个 128×128 主体局部同时执行两种 4x 引擎，直接判断哪个结果更合适"
                  : "请先安装 VOSR Core ML 模型包")
            .accessibilityLabel("忠实与生成式局部对比")
            .accessibilityIdentifier("preview.compareEngines")
        }
    }

}

struct InspectorRecommendation: InspectorSection {
    let actions: InspectorActions
    let analyzing: Bool
    let recommendation: ModelRecommendationDecision?
    let applied: Bool
    let selectedModel: UpscaleModel
    let processing: Bool

    var body: some View {
        Section("当前素材建议") { modelRecommendationPanel }
    }

    /// Rows for the recommendation section of the inspector form: the advice
    /// with its confidence, then the available action and dismissal.
    @ViewBuilder
    var modelRecommendationPanel: some View {
        if analyzing {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在判断素材类型…")
                    Text("使用 macOS 本地 Vision 抽样分析，不上传文件，也不会自动修改参数。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } else if let recommendation {
            LabeledContent {
                Text(recommendation.confidenceTitle)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(VisionDesign.accent.opacity(0.13), in: Capsule())
            } label: {
                Label {
                    Text("素材建议：\(recommendation.family.title)")
                } icon: {
                    Image(systemName: "sparkles").foregroundStyle(VisionDesign.accent)
                }
                Text(recommendation.reason)
            }
            HStack(spacing: 8) {
                if applied {
                    Label("已采用 \(recommendation.recommendedModel.title)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer(minLength: 4)
                    Button("撤销", action: model.undoModelRecommendation)
                        .disabled(processing)
                        .accessibilityLabel("撤销模型建议")
                        .accessibilityIdentifier("recommendation.undo")
                } else if recommendation.isCompatible(with: selectedModel) {
                    Label("当前模型类别合适", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer(minLength: 4)
                } else {
                    Button("采用 \(recommendation.recommendedModel.title)", action: model.applyModelRecommendation)
                        .visionPrimaryButtonStyle()
                        .controlSize(.small)
                        .disabled(processing)
                        .accessibilityIdentifier("recommendation.apply")
                    Spacer(minLength: 4)
                }
                Button(action: model.dismissModelRecommendation) {
                    Image(systemName: "xmark").foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .visionIconButtonStyle()
                .help("关闭本次建议")
                .accessibilityLabel("关闭素材建议")
                .accessibilityIdentifier("recommendation.dismiss")
            }
        }
    }
}
