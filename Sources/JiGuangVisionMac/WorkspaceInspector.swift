import JiGuangVisionCore
import SwiftUI

struct InspectorPanel: View, Equatable {
    let model: AppModel
    let displayCatalog: DisplayCatalog
    let openImageProtectionEditor: @MainActor @Sendable () -> Void

    // The callback uses ContentView's @State storage, so older copies behave identically.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.displayCatalog === rhs.displayCatalog
    }

    var body: some View {
        InspectorContent(model: model, displayCatalog: displayCatalog,
                         openImageProtectionEditor: openImageProtectionEditor)
    }
}

/// Bindings read the latest recipe when writing a single field. An unchanged
/// section can therefore stay mounted while another section edits the recipe.
struct InspectorActions: Equatable, Sendable {
    let model: AppModel
    let displayCatalog: DisplayCatalog
    let openImageProtectionEditor: @MainActor @Sendable () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.displayCatalog === rhs.displayCatalog
    }

    @MainActor var options: Binding<ProcessingOptions> {
        Binding(get: { model.options }, set: { if model.options != $0 { model.options = $0 } })
    }
}

protocol InspectorSection: View, Equatable {
    var actions: InspectorActions { get }
}

extension InspectorSection {
    var model: AppModel { actions.model }
}

/// Only this adapter observes the whole model. The form and its sections
/// compare the values they display, independently of queue progress and logs.
private struct InspectorContent: View {
    @ObservedObject var model: AppModel
    let displayCatalog: DisplayCatalog
    let openImageProtectionEditor: @MainActor @Sendable () -> Void
    @State private var inspectedVideo: VideoInputConversionView.Request?
    @State private var inspection = VideoInputConversionView.Inspection(container: .analyzing, finding: nil)
    @State private var animations: [URL: WorkspaceImageMetadata.Animation] = [:]

    private var videoRequest: VideoInputConversionView.Request? {
        guard !model.mode.expectsImages, let input = model.browsingURL else { return nil }
        let options = model.options
        return VideoInputConversionView.Request(
            input: input, revision: model.workspacePreviewSourceRevision,
            ffprobe: model.toolStatus.ffprobe, ffmpeg: model.toolStatus.ffmpeg,
            handling: options.videoInputHandling, containerSettings: options.videoContainerSettings,
            videoCodec: options.videoCodec, mode: model.mode, interpolationSettings: options.interpolationSettings,
            cutsRange: options.videoRange(for: input) != nil
        )
    }

    var body: some View {
        let actions = InspectorActions(model: model, displayCatalog: displayCatalog,
                                       openImageProtectionEditor: openImageProtectionEditor)
        let images = model.mode.expectsImages ? model.selectedFiles : []
        let request = videoRequest
        let current = request == inspectedVideo ? inspection : .init(container: .analyzing, finding: nil)
        InspectorForm(actions: actions, animations: animations, inspection: current)
            .equatable()
            .task(id: request) {
                guard let request else {
                    inspectedVideo = nil
                    inspection = .init(container: .analyzing, finding: nil)
                    return
                }
                let result = await request.inspect()
                guard !Task.isCancelled else { return }
                if inspectedVideo != request { inspectedVideo = request }
                if inspection != result { inspection = result }
            }
            .task(id: images) {
                guard !images.isEmpty else {
                    if !animations.isEmpty { animations = [:] }
                    return
                }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                let found = await WorkspaceImageMetadata.shared.findAnimations(in: images)
                if !Task.isCancelled, animations != found { animations = found }
            }
            .task(id: model.workspacePreviewSourceRevision) {
                // An explicit reload only needs to revisit the current file.
                guard model.mode.expectsImages, let input = model.browsingURL,
                      let revision = model.workspacePreviewSourceRevision,
                      AnimatedImage.fileExtensions.contains(input.pathExtension.lowercased()) else { return }
                let updated = await WorkspaceImageMetadata.shared.animation(for: input, revision: revision)
                if !Task.isCancelled, animations[input] != updated { animations[input] = updated }
            }
    }
}

private struct InspectorForm: View, Equatable {
    let disabled: Bool
    let presets: InspectorPresets
    let recommendation: InspectorRecommendation?
    let models: InspectorModels?
    let quality: InspectorQuality?
    let imageOutput: InspectorImageOutput?
    let interpolation: InspectorInterpolation?
    let range: VideoRangeSection?
    let video: InspectorVideo?
    let output: InspectorOutput
    let advanced: InspectorAdvanced
    let environment: InspectorEnvironment

    init(actions: InspectorActions, animations: [URL: WorkspaceImageMetadata.Animation],
         inspection: VideoInputConversionView.Inspection) {
        let model = actions.model
        let mode = model.mode
        let options = model.options
        let input = model.browsingURL
        let images = mode.expectsImages
        let lockedPhoto = images ? input.flatMap { model.queuePresetLocks[$0]?.applying(to: options) } : nil
        let outputOptions = lockedPhoto ?? options
        let generative = model.usesGenerativeImageEngine
        disabled = model.isProcessing || model.isInstallingGenerativeModels || model.isTaskConfigurationFrozen || model.isEditingImageProtection
        presets = InspectorPresets(actions: actions, presets: model.availablePresets, selectedID: model.selectedPresetID,
                                   modified: model.presetIsModified, locked: model.isTaskConfigurationFrozen,
                                   canUndo: model.presetUndoSnapshot != nil)
        recommendation = model.showsModelRecommendation ? InspectorRecommendation(
            actions: actions, analyzing: model.isAnalyzingRecommendation || model.isLoadingWorkspacePreview,
            recommendation: model.modelRecommendation, applied: model.recommendationWasApplied,
            selectedModel: options.model, processing: model.isProcessing
        ) : nil
        models = mode.performsUpscale ? InspectorModels(
            actions: actions, images: images, engine: options.imageEngine, sizingByScale: options.imageOutputSizing == .scale,
            selectedModel: options.model, customName: options.customModelName, customModels: model.customModels,
            managing: model.isManagingCustomModels, importing: model.isImportingCustomModels,
            importProgress: model.customModelImportProgress, importDetail: model.customModelImportDetail,
            videoEstimate: model.videoUpscaleEstimate, imageEstimate: model.imageUpscaleEstimate,
            hasInputs: !model.selectedFiles.isEmpty, videoInput: images ? nil : model.browsingURL,
            generatingPreview: model.isGeneratingPreview,
            cancellingPreview: model.isCancellingPreview, canPreview: model.canGeneratePreview,
            canCompareEngines: model.canGenerateEnginePreview, generativeReady: model.toolStatus.generativeImageReady
        ) : nil
        quality = mode.performsUpscale ? InspectorQuality(
            actions: actions, faithfulImage: images && !generative, generative: generative,
            sizing: options.imageOutputSizing, scale: options.scale, tileSize: options.tileSize,
            usesCoreML: model.toolStatus.coreMLModelURL(
                for: options, inferenceScale: options.model.inferenceScale(for: options.scale)) != nil,
            customName: options.customModelName, customModels: model.customModels,
            seed: options.generativeSeed, alignment: options.generativeColorAlignment,
            strength: options.imageAIStrength, photo: options.photoAdjustments, lockedPhoto: lockedPhoto,
            protectText: options.protectImageText,
            protectFaces: options.protectImageFaces, featherRadius: options.imageProtectionFeatherRadius,
            selections: options.imageProtectionSelections, canEdit: model.canEditPhotoFidelity,
            files: images ? model.selectedFiles : [], input: images ? input : nil, pixelSize: images ? model.workspacePreviewPixelSize : nil
        ) : nil
        imageOutput = images ? InspectorImageOutput(
            actions: actions, format: options.imageOutputFormat, quality: options.imageOutputQuality,
            compression: options.imageCompression, sizePresentation: ImageSizePresentation(model: model, animations: animations),
            colorSpace: options.imageColorSpace, preserveMetadata: options.preserveMetadata,
            preserveLocation: options.preserveLocation, animationFormat: options.animatedImageFormat, animations: animations,
            engine: options.imageEngine, sizing: options.imageOutputSizing, protectText: options.protectImageText,
            selections: options.imageProtectionSelections
        ) : nil
        interpolation = mode.performsInterpolation ? InspectorInterpolation(
            actions: actions, settings: options.interpolationSettings, factor: options.interpolationFactor
        ) : nil
        let ranges = input.map(options.videoRanges(for:)) ?? []
        range = images ? nil : VideoRangeSection(model: model, input: input, ranges: ranges, duration: model.browsingVideoDuration)
        video = images ? nil : InspectorVideo(
            actions: actions, mode: mode, finding: inspection.finding,
            container: options.videoContainerSettings, codec: options.videoCodec, quality: options.videoQuality,
            handling: options.videoInputHandling, interpolation: options.interpolationSettings,
            chunkLimit: options.chunkStorageLimitGB, input: input, revision: model.workspacePreviewSourceRevision,
            geometry: inspection.geometry, scale: mode.performsUpscale ? options.scale : 1
        )
        output = InspectorOutput(actions: actions, mode: mode, input: input, directory: options.outputDirectory,
                                 naming: options.outputNaming, modelName: outputOptions.model, customName: outputOptions.customModelName,
                                 scale: outputOptions.usesGenerativeImageEngine(for: mode) ? 4 : outputOptions.scale,
                                 sizing: outputOptions.imageOutputSizing,
                                 crop: outputOptions.photoAdjustments.crop, lockedPhoto: lockedPhoto,
                                 imageFormat: outputOptions.imageOutputFormat,
                                 animationFormat: outputOptions.animatedImageFormat, animation: input.flatMap { animations[$0] },
                                 engine: outputOptions.imageEngine,
                                 natural: images && (input.map(outputOptions.requiresPhotoFidelityProcessing) ?? false),
                                 pixelSize: images ? model.workspacePreviewPixelSize : inspection.geometry.map {
                                     CGSize(width: $0.width, height: $0.height)
                                 }, codec: options.videoCodec,
                                 container: options.videoContainerSettings.container, detectedContainer: images ? .unknown : inspection.container,
                                 interpolationSuffix: options.interpolationOutputSuffix)
        advanced = InspectorAdvanced(actions: actions, showsTTA: mode.performsUpscale && !generative, showsMetadata: !images,
                                     useTTA: options.useTTA, preserveMetadata: options.preserveMetadata)
        environment = InspectorEnvironment(
            actions: actions, tools: model.toolStatus, mode: mode, generative: generative, customName: options.customModelName,
            interpolationEngine: options.interpolationSettings.engine, installing: model.isInstallingGenerativeModels,
            cancelling: model.isCancellingGenerativeModelInstall, stage: model.modelInstallStage, detail: model.modelInstallDetail,
            progress: model.modelInstallProgress
        )
    }

    var body: some View {
        // Keep Section visible to the native grouped Form. Wrapping each in
        // EquatableView flattens the whole inspector into a single form row.
        Form {
            Group {
                presets
                if let recommendation { recommendation }
                if let models { models }
                if let quality { quality }
                if let imageOutput { imageOutput }
                if let interpolation { interpolation }
                if let range { range }
                if let video { video }
                output
                advanced
            }
            .disabled(disabled)
            environment
        }
        .formStyle(.grouped)
        .accessibilityIdentifier("workspace.inspector")
    }
}

private struct InspectorPresets: InspectorSection {
    let actions: InspectorActions
    let presets: [ProcessingPreset]
    let selectedID: UUID?
    let modified: Bool
    let locked: Bool
    let canUndo: Bool

    var body: some View {
        Section {
        } header: {
            InspectorButtonRow(alignTrailing: false) {
                Label("处理设置", systemImage: "slider.horizontal.3")
                    .font(.headline)
                    .accessibilityHeading(.h2)
                settingsHeaderActions
            }
        }
    }

    private var settingsHeaderActions: some View {
        HStack(spacing: 8) {
            presetMenu
                .lineLimit(1)
                .layoutPriority(-1)
            if modified {
                Text("已修改").font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("settings.presetModified")
            }
            if locked {
                Label("续跑配置已锁定", systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("settings.lockedState")
            }
            Button("恢复默认", action: model.restoreDefaultSettings)
                .fixedSize()
                .font(.caption)
                .accessibilityLabel("恢复默认处理设置")
                .accessibilityIdentifier("settings.restoreDefaults")
        }
    }

    private var selectedPreset: ProcessingPreset? { presets.first { $0.id == selectedID } }

    private var selectedIsCustom: Bool {
        guard let selected = selectedPreset else { return false }
        return !model.presetStore.isBuiltIn(selected)
    }

    private var presetMenu: some View {
        Menu {
            presetChoices
            Divider()
            Button("保存当前设置为预设…", action: model.promptSaveCurrentPreset)
            if selectedIsCustom, let selected = selectedPreset {
                Button("更新当前预设") { _ = model.updateSelectedPreset() }
                Button("重命名当前预设…") { model.promptRenamePreset(selected) }
                Button("导出当前预设…") { model.exportPreset(selected) }
                    .accessibilityIdentifier("settings.presetExport")
                Button("删除当前预设", role: .destructive) { model.deletePreset(selected) }
            }
            Button("导入预设…", action: model.importPreset)
                .accessibilityIdentifier("settings.presetImport")
            if canUndo {
                Divider()
                Button("撤销套用", action: model.undoPresetApplication)
            }
        } label: {
            Label(selectedPreset?.name ?? "预设", systemImage: modified ? "pencil" : "slider.horizontal.3")
                .font(.caption.weight(.medium))
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("处理预设")
        .accessibilityValue(selectedPreset.map { $0.name + (modified ? "，已修改" : "") } ?? "自定义")
        .accessibilityIdentifier("settings.presets")
    }

    @ViewBuilder
    private var presetChoices: some View {
        ForEach(presets) { preset in
            Button {
                model.applyPreset(preset)
            } label: {
                if preset.id == selectedID && !modified {
                    Label(preset.name, systemImage: "checkmark")
                } else {
                    Text(preset.name)
                }
            }
            .help(preset.reason ?? "")
        }
    }
}

private struct InspectorOutput: InspectorSection {
    let actions: InspectorActions
    let mode: TaskMode
    let input: URL?
    let directory: URL?
    let naming: OutputNaming
    let modelName: UpscaleModel
    let customName: String?
    let scale: Int
    let sizing: ImageOutputSizing
    let crop: PhotoCrop
    let lockedPhoto: ProcessingOptions?
    let imageFormat: ImageOutputFormat
    let animationFormat: AnimatedImage.Format?
    let animation: WorkspaceImageMetadata.Animation?
    let engine: ImageProcessingEngine
    let natural: Bool
    let pixelSize: CGSize?
    let codec: VideoCodec
    let container: VideoOutputContainer
    let detectedContainer: VideoInputConversionView.DetectedContainer
    let interpolationSuffix: String

    var body: some View {
        Section("输出") {
            LabeledContent {
                HStack(spacing: 4) {
                    if directory != nil {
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
                Text(directory?.path ?? "素材旁的 JiGuang Vision Output")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Toggle("保留文件夹结构", isOn: actions.options.outputNaming.preserveFolderStructure)
                .disabled(directory == nil)
                .accessibilityIdentifier("settings.preserveFolderStructure")
            if directory == nil {
                Text("选择自定义输出目录后才能按原文件夹存放成品。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle("保留原文件日期", isOn: actions.options.outputNaming.preserveFileDates)
                .accessibilityIdentifier("settings.preserveFileDates")
            TextField("命名模板（可选）", text: Binding(
                get: { model.options.outputNaming.nameTemplate ?? "" },
                set: { model.options.outputNaming.nameTemplate = $0.isEmpty ? nil : $0 }
            ))
            .accessibilityLabel("文件名模板")
            .accessibilityIdentifier("settings.nameTemplate")
            Text("支持 {name} {model} {scale} {width} {height} {date} {time} {mode} {fps}；日期和时间取处理开始时刻，留空使用默认命名。")
                .font(.caption).foregroundStyle(.secondary)
            if let input {
                if !mode.expectsImages, container == .auto, detectedContainer == .analyzing {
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
        if mode.expectsImages {
            return ImageOutputPreview.suggestedURL(for: input, model: model, animation: animation)
        }
        let multiplier = mode.performsUpscale ? scale : 1
        let width = pixelSize.map { Int($0.width) * multiplier }
        let height = pixelSize.map { Int($0.height) * multiplier }
        var options = lockedPhoto ?? model.options
        if options.videoContainerSettings.container == .auto, case .found(let container) = detectedContainer {
            options.videoContainerSettings.container = container
        }
        return model.processor.suggestedOutputURL(for: input, mode: mode, options: options, width: width, height: height, fps: nil)
    }
}

private struct InspectorAdvanced: InspectorSection {
    let actions: InspectorActions
    let showsTTA: Bool
    let showsMetadata: Bool
    let useTTA: Bool
    let preserveMetadata: Bool

    var body: some View {
        if showsTTA || showsMetadata {
            Section("高级") {
                if showsTTA {
                    Toggle(isOn: actions.options.useTTA) {
                        Text("TTA 自集成增强")
                        Text("多方向推理后融合，可能改善边缘和细节，但会显著增加处理时间。")
                    }
                    .accessibilityLabel("TTA 自集成增强")
                    .accessibilityHint("多方向推理后融合，可能改善边缘和细节，但会显著增加处理时间")
                    .accessibilityIdentifier("settings.useTTA")
                }
                if showsMetadata {
                    Toggle(isOn: actions.options.preserveMetadata) {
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
}

private struct InspectorEnvironment: InspectorSection {
    let actions: InspectorActions
    let tools: ToolchainStatus
    let mode: TaskMode
    let generative: Bool
    let customName: String?
    let interpolationEngine: InterpolationEngine
    let installing: Bool
    let cancelling: Bool
    let stage: String
    let detail: String
    let progress: Double

    var body: some View {
        Section {
            environmentRows
        } header: {
            Text("本机环境")
        } footer: {
            attribution.frame(maxWidth: .infinity)
        }
    }

    /// Native rows for the environment disclosure in the inspector form.
    @ViewBuilder
    var environmentRows: some View {
        LocalPerformanceRow(model: model)
        environmentStatusRow("FFmpeg", identifier: "environment.ffmpeg", ready: tools.ffmpeg != nil)
        environmentStatusRow(
            "Core ML 超分（神经引擎）",
            identifier: "environment.coreMLUpscale",
            ready: tools.coreMLUpscaleReady
        )
        environmentStatusRow(
            "Real-ESRGAN（自定义模型）",
            identifier: "environment.realESRGAN",
            ready: tools.realESRGAN != nil
        )
        environmentStatusRow(
            "RIFE 4.6",
            identifier: "environment.rife",
            ready: tools.rife != nil && tools.rifeModel != nil
        )
        environmentStatusRow("VOSR Core ML", identifier: "environment.vosr", ready: tools.generativeImageReady)
        let summary = model.environmentSummary
        Text(summary)
            .font(.caption)
            .foregroundStyle(model.environmentReady ? Color.secondary : Color.orange)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("本机环境状态")
            .accessibilityValue(summary)
            .accessibilityIdentifier("environment.summary")
        if installing {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(stage).font(.caption.weight(.semibold))
                        Text(detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                    Button(cancelling ? "正在结束…" : "取消", action: model.cancelGenerativeModelInstall)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .disabled(cancelling)
                        .accessibilityLabel("取消 VOSR 模型安装")
                        .accessibilityIdentifier("environment.cancelModelInstall")
                }
                ProgressView(value: progress).tint(VisionDesign.accent)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("VOSR 模型独立分发；同版本 Release 提供模型包，安装前后会完整校验。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                InspectorButtonRow(alignTrailing: true) {
                    generativeModelActionButtons
                }
            }
        }
        HStack {
            Spacer()
            environmentHeaderActions
        }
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
        Button(tools.generativeImageReady ? "重新校验或安装 VOSR…" : "安装 VOSR 模型包…") {
            model.chooseAndInstallGenerativeModels()
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .accessibilityIdentifier("environment.installVOSR")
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

/// Lay out the same two controls horizontally or stacked. In particular the
/// preset menu is created once, even in a narrow inspector.
private struct InspectorButtonRow: Layout {
    let alignTrailing: Bool
    private let gap: CGFloat = 8

    private func idealWidth(_ subviews: Subviews) -> CGFloat {
        subviews.reduce(gap) { $0 + $1.sizeThatFits(.unspecified).width }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = idealWidth(subviews)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        let inline = width >= ideal
        let itemProposal = inline ? ProposedViewSize.unspecified : ProposedViewSize(width: width, height: nil)
        let heights = subviews.map { $0.sizeThatFits(itemProposal).height }
        return CGSize(width: width, height: inline ? heights.max() ?? 0 : heights.reduce(gap, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let ideal = idealWidth(subviews)
        let inline = bounds.width >= ideal
        let itemProposal = inline ? ProposedViewSize.unspecified : ProposedViewSize(width: bounds.width, height: nil)
        var y = bounds.minY
        for (index, item) in subviews.enumerated() {
            let size = item.sizeThatFits(itemProposal)
            let x: CGFloat
            if inline && index == 0 {
                x = alignTrailing ? bounds.maxX - ideal : bounds.minX
            } else {
                x = alignTrailing || inline ? bounds.maxX - size.width : bounds.minX
            }
            item.place(at: CGPoint(x: x, y: inline ? bounds.midY - size.height / 2 : y), proposal: itemProposal)
            y += size.height + gap
        }
    }
}
