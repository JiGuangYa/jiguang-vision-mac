import JiGuangVisionCore
import SwiftUI

struct InspectorPanel: View, Equatable {
    let model: AppModel
    let displayCatalog: DisplayCatalog
    let openImageProtectionEditor: () -> Void

    // The callback uses ContentView's @State storage, so older copies behave identically.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.displayCatalog === rhs.displayCatalog
    }

    var body: some View {
        InspectorForm(model: model, displayCatalog: displayCatalog,
                      openImageProtectionEditor: openImageProtectionEditor)
    }
}

private struct InspectorForm: View {
    @ObservedObject var model: AppModel
    @ObservedObject var displayCatalog: DisplayCatalog
    let openImageProtectionEditor: () -> Void
    @State private var targetPixelsDraft = ""
    @State private var targetPixelsError: String?
    @State private var detectedContainer = VideoInputConversionView.DetectedContainer.analyzing
    /// The animations among the queued pictures.
    @State private var animations: [URL: AnimatedImage] = [:]

    /// Native grouped form, so the inspector follows the system's settings
    /// layout and materials on every supported macOS version.
    var body: some View {
        Form {
            settingsSections
            Section {
                environmentRows
            } header: {
                Text("本机环境")
            } footer: {
                attribution.frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .task(id: model.selectedFiles) { await findAnimations(in: model.selectedFiles) }
        .accessibilityIdentifier("workspace.inspector")
    }

    /// Processing settings as native grouped-form sections. The whole group,
    /// including Restore Defaults in the header, is disabled while a run, a
    /// model install, a paused task or a protection edit owns the recipe.
    @ViewBuilder
    var settingsSections: some View {
        Group {
            Section {
            } header: {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        sectionTitle("处理设置", systemImage: "slider.horizontal.3")
                        Spacer()
                        settingsHeaderActions
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        sectionTitle("处理设置", systemImage: "slider.horizontal.3")
                        settingsHeaderActions
                    }
                }
            }
            if model.showsModelRecommendation {
                Section("当前素材建议") { modelRecommendationPanel }
            }
            modelSection
            if model.mode.performsUpscale { qualitySection }
            if model.mode.expectsImages { imageOutputSection }
            if model.mode.performsInterpolation {
                Section("帧率") {
                    Picker("补帧引擎", selection: $model.options.interpolationSettings.engine) {
                        ForEach(InterpolationEngine.allCases) { engine in
                            Text(engine.title).tag(engine)
                                .disabled(engine == .system && !SystemInterpolationEngineAvailability.isSupported)
                        }
                    }
                    .accessibilityIdentifier("settings.interpolationEngine")
                    if model.options.interpolationSettings.engine == .system && !SystemInterpolationEngineAvailability.isSupported {
                        Text(SystemInterpolationEngineAvailability.unavailableReason)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Picker("目标帧率", selection: $model.options.interpolationSettings.target) {
                        Text("按倍率").tag(InterpolationTargetRate.factor)
                        Text("到 60 fps").tag(InterpolationTargetRate.fps60)
                        Text("到 120 fps").tag(InterpolationTargetRate.fps120)
                    }
                    .pickerStyle(.segmented)
                    .disabled(model.options.interpolationSettings.isSlowMotion)
                    .accessibilityIdentifier("settings.interpolationTarget")
                    if model.options.interpolationSettings.target == .factor, !model.options.interpolationSettings.isSlowMotion {
                        Picker("倍率", selection: $model.options.interpolationFactor) {
                            Text("2x").tag(2)
                            Text("4x").tag(4)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("settings.interpolationFactor")
                    }
                    Picker("慢动作", selection: $model.options.interpolationSettings.slowMotionFactor) {
                        Text("关闭").tag(1)
                        Text("2x").tag(2)
                        Text("4x").tag(4)
                        if model.options.interpolationSettings.engine == .system || model.options.interpolationSettings.slowMotionFactor == 8 {
                            Text("8x").tag(8)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.slowMotion")
                    if model.options.interpolationSettings.isSlowMotion {
                        Text("慢动作保持原片帧率，成品不含原声。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .onChange(of: model.options.interpolationSettings.engine) { engine in
                    guard engine == .rife else { return }
                    model.options.interpolationSettings.target = .factor
                    if model.options.interpolationSettings.slowMotionFactor == 8 {
                        model.options.interpolationSettings.slowMotionFactor = 4
                    }
                }
                .onChange(of: model.options.interpolationSettings.slowMotionFactor) { factor in
                    if factor > 1 { model.options.interpolationSettings.target = .factor }
                }
            }
            if !model.mode.expectsImages {
                VideoRangeSection(model: model)
                videoSection
            }
            outputSection
            advancedSection
        }
        .disabled(model.isProcessing || model.isInstallingGenerativeModels || model.isTaskConfigurationFrozen || model.isEditingImageProtection)
    }

    private var imageOutputSection: some View {
        Section("图片输出") {
            Picker("输出格式", selection: $model.options.imageOutputFormat) {
                ForEach(ImageOutputFormat.allCases) { format in
                    Text(format.title).tag(format)
                        .disabled([.avif, .jpegXL, .tiff].contains(format) && !format.isAvailable)
                }
            }
            .accessibilityIdentifier("settings.imageOutputFormat")
            if model.options.imageOutputFormat == .avif && !ImageOutputFormat.avif.isAvailable {
                Text("此 Mac 不支持 AVIF 编码，请改选 HEIC 或 PNG")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.options.imageOutputFormat == .jpegXL && !ImageOutputFormat.jpegXL.isAvailable {
                Text("JPEG XL 需要 macOS 14 或更新版本，请改选 HEIC 或 PNG")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if model.options.imageOutputFormat.isLossy {
                Picker("输出质量", selection: $model.options.imageOutputQuality) {
                    ForEach(ImageOutputQuality.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("settings.imageOutputQuality")
            }
            if model.options.imageOutputFormat == .jpeg {
                Text("含透明像素的图片会自动改存 PNG")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("色彩空间", selection: $model.options.imageColorSpace) {
                ForEach(ImageColorSpace.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("跟随原图会保留兼容的广色域 ICC；sRGB 适合旧软件")
            .accessibilityIdentifier("settings.imageColorSpace")
            Toggle(isOn: $model.options.preserveMetadata) {
                Text("保留拍摄信息")
                Text("包括拍摄时间、相机镜头、曝光、版权、关键词和评级。")
            }
            .accessibilityIdentifier("settings.preserveMetadata")
            Toggle(isOn: $model.options.preserveLocation) {
                Text("包含位置")
                Text("写入 GPS 以及城市、国家等位置字段。")
            }
            .disabled(!model.options.preserveMetadata)
            .accessibilityIdentifier("settings.preserveLocation")
            if !animations.isEmpty { animatedImageRows }
        }
    }

    @ViewBuilder
    private var animatedImageRows: some View {
        Picker(selection: $model.options.animatedImageFormat) {
            Text("与原图相同").tag(AnimatedImage.Format?.none)
            ForEach(AnimatedImage.Format.allCases) { Text($0.title).tag(Optional($0)) }
        } label: {
            Text("动图格式")
            Text("动图逐帧放大，帧延迟和循环次数不变")
        }
        .accessibilityLabel("动图格式")
        .accessibilityIdentifier("settings.animatedImageFormat")
        if model.options.animatedImageFormat == .gif, animations.values.contains(where: { $0.format != .gif }) {
            Text("GIF 每帧最多 256 色，半透明像素会变成全透明或不透明")
                .font(.caption).foregroundStyle(.secondary)
        }
        if let issue = animations.keys.lazy.compactMap({ model.options.animatedImageIssue(for: $0) }).first {
            Label(issue, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("settings.animatedImageIssue")
        }
    }

    private func findAnimations(in files: [URL]) async {
        // A folder arrives in many small steps; wait for the last one.
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        let search = Task.detached(priority: .utility) {
            var found: [URL: AnimatedImage] = [:]
            for file in files {
                if Task.isCancelled { break }
                // A damaged one is reported when it is processed.
                if let animation = (try? AnimatedImage.read(file)) ?? nil { found[file] = animation }
            }
            return found
        }
        let found = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
        if !Task.isCancelled { animations = found }
    }

    /// Native grouped forms show their few advanced options as a permanent
    /// section; a disclosure inside a form row loses its accessibility press.
    @ViewBuilder
    private var advancedSection: some View {
        let showsTTA = model.mode.performsUpscale && !model.usesGenerativeImageEngine
        let showsMetadata = !model.mode.expectsImages
        if showsTTA || showsMetadata {
            Section("高级") {
                if showsTTA {
                    Toggle(isOn: $model.options.useTTA) {
                        Text("TTA 自集成增强")
                        Text("多方向推理后融合，可能改善边缘和细节，但会显著增加处理时间。")
                    }
                    .accessibilityLabel("TTA 自集成增强")
                    .accessibilityHint("多方向推理后融合，可能改善边缘和细节，但会显著增加处理时间")
                    .accessibilityIdentifier("settings.useTTA")
                }
                if showsMetadata {
                    Toggle(isOn: $model.options.preserveMetadata) {
                        Text("保留媒体元数据与章节")
                        Text("输出会保留来源文件可兼容的标题、日期及章节，并保留全部音轨。")
                    }
                    .accessibilityLabel("保留媒体元数据与章节")
                    .accessibilityHint("输出会保留来源文件可兼容的标题、日期、章节和全部音轨")
                    .accessibilityIdentifier("settings.preserveMetadata")
                }
            }
        }
    }

    @ViewBuilder
    private var modelSection: some View {
        let showsEngine = model.mode == .imageUpscale
        let showsModel = model.mode.performsUpscale && !model.usesGenerativeImageEngine
        if showsEngine || showsModel {
            Section("模型") {
                if showsEngine {
                    Picker(selection: $model.options.imageEngine) {
                        ForEach(ImageProcessingEngine.allCases) { engine in
                            Text(engine.title).tag(engine)
                                .disabled(engine == .generative && model.options.imageOutputSizing != .scale)
                        }
                    } label: {
                        Text("处理方式")
                        Text(model.options.imageEngine.summary)
                    }
                    .pickerStyle(.menu)
                    .accessibilityLabel("处理方式")
                    .accessibilityIdentifier("settings.imageEngine")
                    if model.options.imageOutputSizing != .scale {
                        Text("适配显示器目前仅支持忠实超分").font(.caption).foregroundStyle(.secondary)
                    }
                    if model.usesGenerativeImageEngine {
                        GenerativeOutputNotice()
                            .accessibilityIdentifier("settings.generativeOutputNotice")
                    }
                }
                if showsModel {
                    Picker(selection: Binding(
                        get: { model.options.customModelName.map { "custom:\($0)" } ?? "builtin:\(model.options.model.rawValue)" },
                        set: { selection in
                            guard model.allowTaskConfigurationEditing() else { return }
                            if selection.hasPrefix("custom:") {
                                let name = String(selection.dropFirst("custom:".count))
                                model.options.customModelName = name
                                if let record = model.customModels.first(where: { $0.name == name }),
                                   record.nativeScale != 1, model.options.scale == 1 {
                                    model.options.scale = 2
                                }
                            } else if selection.hasPrefix("builtin:"),
                                      let builtin = UpscaleModel(rawValue: String(selection.dropFirst("builtin:".count))) {
                                model.options.model = builtin
                                model.options.customModelName = nil
                                if model.options.scale == 1 { model.options.scale = 2 }
                            }
                        }
                    )) {
                        ForEach(UpscaleModel.allCases) { builtin in
                            Text(builtin.title).tag("builtin:\(builtin.rawValue)")
                        }
                        Divider()
                        ForEach(model.customModels) { record in
                            Text(record.title).tag("custom:\(record.name)")
                        }
                        if let name = model.options.customModelName, !model.customModels.contains(where: { $0.name == name }) {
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
                        if !model.customModels.isEmpty {
                            Button("管理模型…") { model.isManagingCustomModels.toggle() }
                                .accessibilityIdentifier("settings.manageCustomModels")
                        }
                    }
                    if model.isManagingCustomModels {
                        customModelManagementList
                    }
                    if model.isImportingCustomModels {
                        ProgressView(value: model.customModelImportProgress)
                        HStack {
                            Text(model.customModelImportDetail).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("取消", action: model.cancelCustomModelImport)
                        }
                    }
                    if !model.mode.expectsImages { videoEstimateRows }
                }
                if showsEngine && !model.selectedFiles.isEmpty {
                    previewComparisonActions
                }
            }
        }
    }

    @ViewBuilder
    private var customModelManagementList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(model.customModels) { record in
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

    /// Expected AI upscaling time for the queued videos, with a one-click
    /// switch when the fast animation model would be much quicker.
    @ViewBuilder
    private var videoEstimateRows: some View {
        if let estimate = model.videoUpscaleEstimate {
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
        if model.isGeneratingPreview {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                PreviewStageText(live: model.live)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("取消", action: model.cancelPreview)
                    .disabled(model.isCancellingPreview)
                    .visionInlineActionStyle()
                    .foregroundStyle(.red)
                    .accessibilityLabel("取消局部对比")
                    .accessibilityIdentifier("preview.cancel")
            }
        } else {
            if model.mode.performsUpscale && !model.usesGenerativeImageEngine {
                Button(action: model.generatePreview) {
                    Label("比较忠实超分模型", systemImage: "square.split.2x1")
                }
                .visionInlineActionStyle()
                .foregroundStyle(VisionDesign.accent)
                .disabled(!model.canGeneratePreview)
                .help("自动寻找人脸或主体，只处理一个 320×320 局部来比较忠实模型")
                .accessibilityLabel("比较忠实超分模型")
                .accessibilityIdentifier("preview.compareModels")
            }
            Button(action: model.generateEnginePreview) {
                Label("忠实 / 生成式局部对比", systemImage: "square.split.2x1.fill")
            }
            .visionInlineActionStyle()
            .foregroundStyle(VisionDesign.accent)
            .disabled(!model.canGenerateEnginePreview)
            .help(model.toolStatus.generativeImageReady
                  ? "对同一个 128×128 主体局部同时执行两种 4x 引擎，直接判断哪个结果更合适"
                  : "请先安装 VOSR Core ML 模型包")
            .accessibilityLabel("忠实与生成式局部对比")
            .accessibilityIdentifier("preview.compareEngines")
        }
    }

    private var qualitySection: some View {
        let faithfulImage = model.mode == .imageUpscale && !model.usesGenerativeImageEngine
        return Section {
            if faithfulImage {
                photoFidelityRows.disabled(model.options.imageOutputSizing != .scale)
                if model.options.imageOutputSizing != .scale {
                    Text("适配显示器暂不能与低 AI 感预设或文字保护同时使用")
                        .font(.caption).foregroundStyle(.secondary)
                }
                displaySizingRows
            }
            if model.usesGenerativeImageEngine {
                LabeledContent("放大倍率") {
                    Label("4x · VOSR 固定", systemImage: "lock.fill")
                        .foregroundStyle(.secondary)
                }
                Stepper(value: $model.options.generativeSeed, in: 0...999_999) {
                    LabeledContent("随机种子") {
                        Text("\(model.options.generativeSeed)").monospacedDigit()
                    }
                }
                .help("相同输入、模型和种子会得到可复现结果；更换种子会生成另一组细节")
                .accessibilityLabel("生成式随机种子")
                .accessibilityIdentifier("settings.generativeSeed")
                Picker("生成后校色", selection: $model.options.generativeColorAlignment) {
                    ForEach(GenerativeColorAlignment.allCases) { alignment in
                        Text(alignment.title).tag(alignment)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.colorAlignment")
            } else {
                if !faithfulImage || model.options.imageOutputSizing == .scale {
                    Picker("放大倍率", selection: $model.options.scale) {
                        if model.options.currentModel.isCustom && model.options.currentModel.inferenceScale == 1 {
                            Text("1x").tag(1)
                        }
                        Text("2x").tag(2)
                        Text("3x").tag(3)
                        Text("4x").tag(4)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.upscaleFactor")
                }
                Picker("显存分块", selection: $model.options.tileSize) {
                    Text("自动").tag(0)
                    Text("128").tag(128)
                    Text("256").tag(256)
                    Text("512").tag(512)
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.tileSize")
            }
        } header: {
            Text("质量")
        } footer: {
            if faithfulImage {
                Text("局部模型对比显示原始模型结果，不含此处的融合和文字保护。")
            }
        }
    }

    private var selectedDisplayTarget: DisplayTarget {
        if case .display(let target, _) = model.options.imageOutputSizing { return target }
        return displayCatalog.targets.first ?? DisplayTarget.presets[0]
    }

    private var selectedDisplayFit: DisplayFit {
        if case .display(_, let fit) = model.options.imageOutputSizing { return fit }
        return .fill
    }

    @ViewBuilder
    private var displaySizingRows: some View {
        let hasFidelity = model.options.hasDisplaySizingConflict(for: model.selectedFiles)
        let kind = Binding<String>(
            get: {
                switch model.options.imageOutputSizing {
                case .scale: return "scale"
                case .display: return "display"
                case .longEdge: return "longEdge"
                case .shortEdge: return "shortEdge"
                case .width: return "width"
                case .height: return "height"
                }
            },
            set: { value in
                switch value {
                case "display": model.options.imageOutputSizing = .display(selectedDisplayTarget, selectedDisplayFit)
                case "longEdge": model.options.imageOutputSizing = .longEdge(model.options.imageOutputSizing.customPixels ?? 2048)
                case "shortEdge": model.options.imageOutputSizing = .shortEdge(model.options.imageOutputSizing.customPixels ?? 2048)
                case "width": model.options.imageOutputSizing = .width(model.options.imageOutputSizing.customPixels ?? 2048)
                case "height": model.options.imageOutputSizing = .height(model.options.imageOutputSizing.customPixels ?? 2048)
                default: model.options.imageOutputSizing = .scale
                }
            }
        )
        Picker("输出尺寸", selection: kind) {
            Text("按倍率").tag("scale")
            Text("适配显示器").tag("display").disabled(hasFidelity)
            Text("长边像素").tag("longEdge").disabled(hasFidelity)
            Text("短边像素").tag("shortEdge").disabled(hasFidelity)
            Text("宽度像素").tag("width").disabled(hasFidelity)
            Text("高度像素").tag("height").disabled(hasFidelity)
        }
        .accessibilityIdentifier("settings.imageOutputSizing")
        if hasFidelity {
            Text("当前低 AI 感或文字保护设置与指定尺寸冲突，请先切换到按倍率并调整。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if case .display(let target, _) = model.options.imageOutputSizing {
            Picker("目标", selection: Binding(
                get: { selectedDisplayTarget },
                set: { model.options.imageOutputSizing = .display($0, selectedDisplayFit) }
            )) {
                ForEach(displayCatalog.menuTargets(selected: target), id: \.self) { item in
                    let disconnected = item.displayUUID != nil && displayCatalog.screen(for: item) == nil
                    Text("\(item.name)\(disconnected ? "（未连接）" : "") · \(item.pixelSizeText)").tag(item)
                }
            }
            .accessibilityIdentifier("settings.displayTarget")
            Picker("适配方式", selection: Binding(
                get: { selectedDisplayFit },
                set: { model.options.imageOutputSizing = .display(selectedDisplayTarget, $0) }
            )) {
                Text("填满（居中裁切）").tag(DisplayFit.fill)
                Text("完整保留").tag(DisplayFit.fit)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.displayFit")
        }
        if let custom = model.options.imageOutputSizing.customPixels {
            LabeledContent("目标像素") {
                TextField("1–32768", text: $targetPixelsDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                    .onAppear { targetPixelsDraft = String(custom) }
                    .onChange(of: targetPixelsDraft) { _ in commitTargetPixels() }
                    .onChange(of: custom) { value in
                        if Int(targetPixelsDraft) != value { targetPixelsDraft = String(value) }
                    }
                    .accessibilityLabel("目标像素")
            }
            if let targetPixelsError {
                Text(targetPixelsError).font(.caption).foregroundStyle(.red)
            }
        }
        if model.workspacePreviewInput == model.browsingURL,
           let size = model.workspacePreviewPixelSize, size.width > 0, size.height > 0 {
            let plan = ImageTargetPlan.plan(sourceWidth: Int(size.width), sourceHeight: Int(size.height), sizing: model.options.imageOutputSizing, scale: model.options.scale)
            Text("当前素材结果：\(plan.pixelSizeText)").font(.caption).foregroundStyle(.secondary)
            if plan.requestedScale == nil, model.options.imageOutputSizing != .scale {
                Text("原图已覆盖目标尺寸，将直接缩放、不经过 AI").font(.caption).foregroundStyle(.secondary)
            }
            if plan.outputLimitExceeded {
                Text("目标尺寸超出限制（\(ImageTargetPlan.outputLimitText)），这张图片会处理失败。")
                    .font(.caption).foregroundStyle(.red)
            } else if plan.exceedsModel {
                Text("目标超过 4×，AI 放大 4× 后继续用 Lanczos 放大").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// Every valid number applies at once, so pressing Start with the cursor
    /// still in the field uses what it shows. Anything else keeps the last
    /// valid size and says so.
    private func commitTargetPixels() {
        guard let current = model.options.imageOutputSizing.customPixels else { return }
        guard let number = Int(targetPixelsDraft), (1...32768).contains(number) else {
            targetPixelsError = "请输入 1–32768 之间的整数，目前仍按 \(current) 像素处理"
            return
        }
        targetPixelsError = nil
        guard number != current else { return }
        switch model.options.imageOutputSizing {
        case .longEdge: model.options.imageOutputSizing = .longEdge(number)
        case .shortEdge: model.options.imageOutputSizing = .shortEdge(number)
        case .width: model.options.imageOutputSizing = .width(number)
        case .height: model.options.imageOutputSizing = .height(number)
        default: break
        }
    }

    @ViewBuilder
    private var photoFidelityRows: some View {
        Button(action: model.applyNaturalPhotoPreset) {
            Label("低 AI 感预设", systemImage: "leaf")
        }
        .disabled(!model.canEditPhotoFidelity)
        .help("自然照片模型 · AI 强度 25% · 自动保护文字；保留现有手动区域")
        .accessibilityIdentifier("settings.naturalPhotoPreset")
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                Text("\(Int((model.options.imageAIStrength * 100).rounded()))%")
                    .monospacedDigit()
            } label: {
                Text("AI 增强强度")
                Text("0% 仅原图插值；100% 保留 AI 细节。降低强度可减少塑料感，细节也会更柔和。")
            }
            Slider(value: $model.options.imageAIStrength, in: 0...1, step: 0.05)
                .accessibilityLabel("AI 增强强度")
                .accessibilityValue("\(Int((model.options.imageAIStrength * 100).rounded()))%")
                .accessibilityIdentifier("settings.imageAIStrength")
                .labelsHidden()
                .frame(maxWidth: .infinity)
        }
        Toggle(isOn: $model.options.protectImageText) {
            Text("自动保护文字")
            Text("保护区保留原本的字形和模糊程度，不补写猜测的文字；漏检时请手动框选。")
        }
        .help("检测文字位置并保留原图插值，不使用识别结果重画文字。模糊小字可能漏检。")
        .accessibilityLabel("自动保护文字")
        .accessibilityIdentifier("settings.protectImageText")
        HStack {
            Button("框选保护区域…", action: openImageProtectionEditor)
                .disabled(!model.canEditPhotoFidelity || model.browsingURL == nil)
                .accessibilityIdentifier("settings.editImageProtection")
            Spacer()
            if let input = model.browsingURL,
               let selection = model.options.imageProtectionSelections.first(where: { $0.input == input.standardizedFileURL }),
               !selection.rectangles.isEmpty {
                Text("\(selection.rectangles.count) 区").foregroundStyle(.secondary)
                Button("清除") { model.clearImageProtection(for: input) }
                    .accessibilityLabel("清除当前素材的手动保护区域")
            }
        }
    }

    private var videoSection: some View {
        Section("视频") {
            Picker("输出容器", selection: $model.options.videoContainerSettings.container) {
                ForEach(VideoOutputContainer.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityLabel("输出容器")
            .accessibilityIdentifier("settings.videoContainer")
            Toggle("保留字幕", isOn: $model.options.videoContainerSettings.preserveSubtitles)
                .accessibilityLabel("保留字幕")
                .accessibilityHint("保留字幕轨、语言、标题、默认和强制标记；需要时自动选择 MKV")
                .accessibilityIdentifier("settings.preserveSubtitles")
            if model.options.videoContainerSettings.container == .auto {
                Text("自动会根据字幕类型选择 MP4 或 MKV。MKV 不能在访达快速查看和 QuickTime 中直接播放。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("视频编码", selection: $model.options.videoCodec) {
                ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.videoCodec")
            if (model.options.videoCodec == .prores422 || model.options.videoCodec == .prores422HQ), model.options.videoContainerSettings.container == .auto {
                Text("ProRes 将自动使用 MOV 容器。需要 MKV 时可以手动选择 MKV。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("视频质量", selection: $model.options.videoQuality) {
                ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.options.videoCodec == .prores422 || model.options.videoCodec == .prores422HQ)
            .help(model.options.videoCodec == .prores422 || model.options.videoCodec == .prores422HQ ? "ProRes 使用固定的 Apple/标准码率档位，视频质量设置不起作用" : "视频质量同时影响视频硬件质量和不兼容音轨的 AAC 码率")
            .accessibilityIdentifier("settings.videoQuality")
            if model.options.videoCodec == .hevc10 {
                Text("AI 推理仍是 8 位画面，HEVC 10 位只减少压缩造成的渐变断层，不会增加原片没有的细节。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if model.options.videoCodec == .prores422 || model.options.videoCodec == .prores422HQ {
                Text("ProRes 以 10 位 4:2:2 输出，适合剪辑。AI 推理仍是 8 位画面，10 位编码不会增加原片没有的细节。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("隔行视频", selection: $model.options.videoInputHandling.deinterlace) {
                ForEach(VideoInputHandling.Deinterlace.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.deinterlace")
            Picker("HDR 视频", selection: $model.options.videoInputHandling.hdr) {
                ForEach(VideoInputHandling.HDR.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.hdrInput")
            if model.options.videoInputHandling.hdr == .keep {
                Text("HDR 和广色域视频用系统引擎补帧时保留原来的颜色，成品为 HEVC 10 位（自动）或 ProRes。普通视频不受影响。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("素材降噪", selection: $model.options.videoInputHandling.denoise) {
                ForEach(VideoDenoiseLevel.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityLabel("素材降噪")
            .accessibilityIdentifier("settings.videoDenoise")
            Toggle("去压缩方块", isOn: $model.options.videoInputHandling.deblock)
                .accessibilityLabel("去压缩方块")
                .accessibilityIdentifier("settings.videoDeblock")
            Toggle("去色带", isOn: $model.options.videoInputHandling.deband)
                .accessibilityLabel("去色带")
                .accessibilityIdentifier("settings.videoDeband")
            if model.mode.performsInterpolation {
                Toggle("动画先去掉重复画面", isOn: $model.options.interpolationSettings.deduplicateAnimationFrames)
                    .disabled(model.options.interpolationSettings.engine != .system)
                    .help("只对系统补帧引擎生效，先合并短重复画面再在关键画面之间补帧")
                    .accessibilityLabel("动画先去掉重复画面")
                    .accessibilityIdentifier("settings.videoDedupe")
                if model.options.interpolationSettings.engine != .system {
                    Text("当前不是系统补帧引擎，动画去重复帧设置会被忽略。命令行明确写入 --dedupe 并选择 RIFE 时会拒绝。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VideoInputConversionView(
                input: model.browsingURL,
                handling: model.options.videoInputHandling,
                containerSettings: model.options.videoContainerSettings,
                videoCodec: model.options.videoCodec,
                mode: model.mode,
                interpolationSettings: model.options.interpolationSettings,
                slowMotion: model.mode.performsInterpolation && model.options.interpolationSettings.isSlowMotion,
                cutsRange: model.browsingURL.map { model.options.videoRange(for: $0) != nil } ?? false,
                onContainer: { detectedContainer = $0 }
            )
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("每段临时空间上限") {
                    Text("\(Int(model.options.chunkStorageLimitGB)) GB").monospacedDigit()
                }
                Slider(value: $model.options.chunkStorageLimitGB, in: 2...16, step: 1)
                    .accessibilityLabel("每段临时空间上限")
                    .accessibilityValue("\(Int(model.options.chunkStorageLimitGB)) GB")
                    .accessibilityIdentifier("settings.chunkStorageLimit")
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var outputSection: some View {
        Section("输出") {
            LabeledContent {
                HStack(spacing: 4) {
                    if model.options.outputDirectory != nil {
                        Button(action: model.useDefaultOutputDirectory) {
                            Image(systemName: "arrow.uturn.backward.circle")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .visionIconButtonStyle()
                        .help("恢复为素材旁的默认输出目录")
                        .accessibilityLabel("恢复默认输出目录")
                        .accessibilityIdentifier("settings.useDefaultOutputDirectory")
                    }
                    Button("选择…", action: model.chooseOutputDirectory)
                        .accessibilityLabel("选择输出目录")
                        .accessibilityIdentifier("settings.chooseOutputDirectory")
                }
            } label: {
                Text("输出目录")
                Text(model.options.outputDirectory?.path ?? "素材旁的 JiGuang Vision Output")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Toggle("保留文件夹结构", isOn: $model.options.outputNaming.preserveFolderStructure)
                .disabled(model.options.outputDirectory == nil)
                .accessibilityIdentifier("settings.preserveFolderStructure")
            if model.options.outputDirectory == nil {
                Text("选择自定义输出目录后才能按原文件夹存放成品。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("保留原文件日期", isOn: $model.options.outputNaming.preserveFileDates)
                .accessibilityIdentifier("settings.preserveFileDates")
            TextField("命名模板（可选）", text: Binding(
                get: { model.options.outputNaming.nameTemplate ?? "" },
                set: { model.options.outputNaming.nameTemplate = $0.isEmpty ? nil : $0 }
            ))
            .accessibilityLabel("文件名模板")
            .accessibilityIdentifier("settings.nameTemplate")
            Text("支持 {name} {model} {scale} {width} {height} {date} {time} {mode} {fps}；日期和时间取处理开始时刻，留空使用默认命名。")
                .font(.caption).foregroundStyle(.secondary)
            if let input = model.browsingURL {
                if !model.mode.expectsImages, model.options.videoContainerSettings.container == .auto, detectedContainer == .analyzing {
                    Text("文件名预览：正在分析字幕轨道…")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("文件名预览：\(suggestedPreviewURL(for: input).lastPathComponent)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

    private func suggestedPreviewURL(for input: URL) -> URL {
        var width: Int?
        var height: Int?
        if model.mode.expectsImages,
           let size = model.workspacePreviewPixelSize, size.width > 0, size.height > 0 {
            let plan = ImageTargetPlan.plan(sourceWidth: Int(size.width), sourceHeight: Int(size.height), sizing: model.options.imageOutputSizing, scale: model.options.scale)
            width = plan.finalWidth
            height = plan.finalHeight
        }
        var options = model.options
        if options.videoContainerSettings.container == .auto, case .found(let container) = detectedContainer {
            options.videoContainerSettings.container = container
        }
        let suggested = model.processor.suggestedOutputURL(for: input, mode: model.mode, options: options, width: width, height: height, fps: nil)
        guard model.mode.expectsImages, let animation = animations[input] else { return suggested }
        return suggested.deletingPathExtension()
            .appendingPathExtension((options.animatedImageFormat ?? animation.format).fileExtension)
    }

    /// Native rows for the environment disclosure in the inspector form.
    @ViewBuilder
    var environmentRows: some View {
        environmentStatusRow("FFmpeg", identifier: "environment.ffmpeg", ready: model.toolStatus.ffmpeg != nil)
        environmentStatusRow(
            "Real-ESRGAN",
            identifier: "environment.realESRGAN",
            ready: model.toolStatus.realESRGAN != nil && model.toolStatus.realESRGANModels != nil
        )
        environmentStatusRow(
            "RIFE 4.6",
            identifier: "environment.rife",
            ready: model.toolStatus.rife != nil && model.toolStatus.rifeModel != nil
        )
        environmentStatusRow("VOSR Core ML", identifier: "environment.vosr", ready: model.toolStatus.generativeImageReady)
        Text(model.environmentSummary)
            .font(.caption)
            .foregroundStyle(model.environmentReady ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("本机环境状态")
            .accessibilityValue(model.environmentSummary)
            .accessibilityIdentifier("environment.summary")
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
                    Button(model.isCancellingGenerativeModelInstall ? "正在结束…" : "取消", action: model.cancelGenerativeModelInstall)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .disabled(model.isCancellingGenerativeModelInstall)
                        .accessibilityLabel("取消 VOSR 模型安装")
                        .accessibilityIdentifier("environment.cancelModelInstall")
                }
                ProgressView(value: model.modelInstallProgress).tint(VisionDesign.accent)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("VOSR 模型独立分发；同版本 Release 提供模型包，安装前后会完整校验。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Spacer()
                        generativeModelActionButtons
                    }
                    VStack(alignment: .trailing, spacing: 8) {
                        generativeModelActionButtons
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        HStack {
            Spacer()
            environmentHeaderActions
        }
    }

    func sectionTitle(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
            .accessibilityHeading(.h2)
    }

    private func environmentStatusRow(_ title: String, identifier: String, ready: Bool) -> some View {
        LabeledContent(title) {
            Label {
                Text(ready ? "就绪" : "缺失")
            } icon: {
                Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(ready ? Color.green : Color.orange)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ready ? "已就绪" : "缺失")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(identifier)
    }

    private var settingsHeaderActions: some View {
        HStack(spacing: 8) {
            PresetMenu(model: model)
            if model.presetIsModified {
                Text("已修改").font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("settings.presetModified")
            }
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
    }

    private var environmentHeaderActions: some View {
        HStack(spacing: 8) {
            Button("导出诊断", action: model.exportDiagnostics)
                .font(.caption)
                .accessibilityLabel("导出环境诊断")
                .accessibilityIdentifier("environment.exportDiagnostics")
            Button("重新检查", action: model.refreshTools)
                .font(.caption)
                .accessibilityLabel("重新检查本机环境")
                .accessibilityIdentifier("environment.refresh")
        }
    }

    @ViewBuilder
    private var generativeModelActionButtons: some View {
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
        .accessibilityIdentifier("environment.installVOSR")
    }

    /// Rows for the recommendation section of the inspector form: the advice
    /// with its confidence, then the available action and dismissal.
    @ViewBuilder
    var modelRecommendationPanel: some View {
        if model.isAnalyzingRecommendation || model.isLoadingWorkspacePreview {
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
        } else if let recommendation = model.modelRecommendation {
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
                if model.recommendationWasApplied {
                    Label("已采用 \(recommendation.recommendedModel.title)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer(minLength: 4)
                    Button("撤销", action: model.undoModelRecommendation)
                        .disabled(model.isProcessing)
                        .accessibilityLabel("撤销模型建议")
                        .accessibilityIdentifier("recommendation.undo")
                } else if recommendation.isCompatible(with: model.options.model) {
                    Label("当前模型类别合适", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Spacer(minLength: 4)
                } else {
                    Button("采用 \(recommendation.recommendedModel.title)", action: model.applyModelRecommendation)
                        .visionPrimaryButtonStyle()
                        .controlSize(.small)
                        .disabled(model.isProcessing)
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

    private var attribution: some View {
        VStack(spacing: 4) {
            Text("JiGuang 开发 · 为 Apple Silicon 打造的本地图片与视频增强工具")
            Text("技术组件：FFmpeg · Real-ESRGAN · RIFE / ncnn · VOSR · Core ML · Metal")
            Text(versionDescription)
                .accessibilityIdentifier("app.version")
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding(.top, 4)
    }

    private var versionDescription: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "未知"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知"
        return "版本 \(version)（构建 \(build)）"
    }

}

private struct PresetMenu: View {
    @ObservedObject var model: AppModel

    private var selectedIsCustom: Bool {
        guard let selected = model.selectedPreset else { return false }
        return !model.presetStore.isBuiltIn(selected)
    }

    var body: some View {
        Menu {
            presetChoices
            Divider()
            Button("保存当前设置为预设…", action: model.promptSaveCurrentPreset)
            if selectedIsCustom, let selected = model.selectedPreset {
                Button("更新当前预设") { _ = model.updateSelectedPreset() }
                Button("重命名当前预设…") { model.promptRenamePreset(selected) }
                Button("导出当前预设…") { model.exportPreset(selected) }
                Button("删除当前预设", role: .destructive) { model.deletePreset(selected) }
            }
            Button("导入预设…", action: model.importPreset)
            if model.presetUndoSnapshot != nil {
                Divider()
                Button("撤销套用", action: model.undoPresetApplication)
            }
        } label: {
            Label(model.selectedPreset?.name ?? "预设", systemImage: model.presetIsModified ? "pencil" : "slider.horizontal.3")
                .font(.caption.weight(.medium))
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("处理预设")
        .accessibilityValue(model.selectedPreset.map { $0.name + (model.presetIsModified ? "，已修改" : "") } ?? "自定义")
        .accessibilityIdentifier("settings.presets")
    }

    @ViewBuilder
    private var presetChoices: some View {
        ForEach(model.availablePresets) { preset in
            Button {
                model.applyPreset(preset)
            } label: {
                if preset.id == model.selectedPresetID && !model.presetIsModified {
                    Label(preset.name, systemImage: "checkmark")
                } else {
                    Text(preset.name)
                }
            }
            .help(preset.reason ?? "")
        }
    }
}
