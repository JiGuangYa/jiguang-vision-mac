import JiGuangVisionCore
import SwiftUI

extension ContentView {
    var settings: some View {
        VStack(alignment: .leading, spacing: 12) {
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
            VStack(alignment: .leading, spacing: 16) {
                if model.mode == .imageUpscale {
                    settingField("处理方式") {
                        VStack(alignment: .leading, spacing: 5) {
                            Picker("处理方式", selection: $model.options.imageEngine) {
                                ForEach(ImageProcessingEngine.allCases) { engine in
                                    Text(engine.title).tag(engine)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .accessibilityIdentifier("settings.imageEngine")
                            Text(model.options.imageEngine.summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if model.usesGenerativeImageEngine {
                                GenerativeOutputNotice()
                                    .padding(.vertical, 5)
                                    .accessibilityIdentifier("settings.generativeOutputNotice")
                            }
                            if !model.selectedFiles.isEmpty {
                                if model.isGeneratingPreview {
                                    HStack(spacing: 7) {
                                        ProgressView().controlSize(.mini)
                                        Text(model.previewStage)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Button("取消", action: model.cancelPreview)
                                            .disabled(model.isCancellingPreview)
                                            .font(.caption2)
                                            .visionInlineActionStyle()
                                            .foregroundStyle(.red)
                                            .accessibilityLabel("取消局部对比")
                                            .accessibilityIdentifier("preview.cancel")
                                    }
                                } else {
                                    Button(action: model.generateEnginePreview) {
                                        Label("忠实 / 生成式局部对比", systemImage: "square.split.2x1.fill")
                                    }
                                    .font(.caption2)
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
                                .visionInlineActionStyle()
                                .foregroundStyle(VisionDesign.accent)
                                .disabled(!model.canGeneratePreview)
                                .help("自动寻找人脸或主体，只处理一个 320×320 局部来比较忠实模型")
                                .accessibilityLabel("比较忠实超分模型")
                                .accessibilityIdentifier("preview.compareModels")
                            }
                        }
                    }
                }
                if model.mode.performsUpscale {
                    inspectorSection("质量")
                    if model.mode == .imageUpscale && !model.usesGenerativeImageEngine {
                        photoFidelitySettings
                    }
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
                    inspectorSection("帧率")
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
                inspectorSection("输出")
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
        .disabled(model.isProcessing || model.isInstallingGenerativeModels || model.isTaskConfigurationFrozen || model.isEditingImageProtection)
        .padding(16)
    }

    private var photoFidelitySettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: model.applyNaturalPhotoPreset) {
                Label("低 AI 感预设", systemImage: "leaf")
            }
            .disabled(!model.canEditPhotoFidelity)
            .help("自然照片模型 · AI 强度 25% · 自动保护文字；保留现有手动区域")
            .accessibilityIdentifier("settings.naturalPhotoPreset")
            settingField("AI 增强强度") {
                HStack {
                    Slider(value: $model.options.imageAIStrength, in: 0...1, step: 0.05)
                        .accessibilityLabel("AI 增强强度")
                        .accessibilityValue("\(Int((model.options.imageAIStrength * 100).rounded()))%")
                        .accessibilityIdentifier("settings.imageAIStrength")
                    Text("\(Int((model.options.imageAIStrength * 100).rounded()))%")
                        .monospacedDigit().frame(width: 42, alignment: .trailing)
                }
                Text("0% 仅原图插值；100% 保留 AI 细节。降低强度可减少塑料感，细节也会更柔和。")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Toggle("自动保护文字", isOn: $model.options.protectImageText)
                .accessibilityIdentifier("settings.protectImageText")
                .help("检测文字位置并保留原图插值，不使用识别结果重画文字。模糊小字可能漏检。")
            Text("保护区保留原本的字形和模糊程度，不补写猜测的文字；漏检时请手动框选。")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("框选保护区域…", action: openImageProtectionEditor)
                    .disabled(!model.canEditPhotoFidelity || model.browsingURL == nil)
                    .accessibilityIdentifier("settings.editImageProtection")
                if let input = model.browsingURL,
                   let selection = model.options.imageProtectionSelections.first(where: { $0.input == input.standardizedFileURL }),
                   !selection.rectangles.isEmpty {
                    Text("\(selection.rectangles.count) 区").font(.caption).foregroundStyle(.secondary)
                    Button("清除") { model.clearImageProtection(for: input) }
                        .accessibilityLabel("清除当前素材的手动保护区域")
                }
            }
            Text("局部模型对比显示原始模型结果，不含此处的融合和文字保护。")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    var environment: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    sectionTitle("本机环境", systemImage: "cpu")
                    Spacer()
                    environmentHeaderActions
                }
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle("本机环境", systemImage: "cpu")
                    environmentHeaderActions
                }
            }
            environmentStatusLayout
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
                        .font(.caption2)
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
        }
        .padding(16)
    }

    private func inspectorSection(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider().padding(.top, 4)
            Text(title).font(.headline).accessibilityHeading(.h2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    func settingField<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            content()
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        }
    }

    func sectionTitle(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.headline)
            .accessibilityHeading(.h2)
    }

    func statusPill(_ title: String, identifier: String, ready: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ready ? Color.green : Color.orange)
                .imageScale(.small)
            Text(title)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Text(ready ? "就绪" : "缺失")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ready ? Color.secondary : Color.primary)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .frame(
            minWidth: 0,
            maxWidth: .infinity,
            minHeight: dynamicTypeSize.isAccessibilitySize ? 44 : 30,
            alignment: .leading
        )
        .background((ready ? Color.green : Color.orange).opacity(0.065), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(ready ? "已就绪" : "缺失")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private var environmentStatusLayout: some View {
        VStack(spacing: 8) {
            environmentStatusFirstPair
            environmentStatusSecondPair
        }
    }

    private var environmentStatusGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow { environmentStatusFirstPair }
            GridRow { environmentStatusSecondPair }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var environmentStatusFirstPair: some View {
        statusPill("FFmpeg", identifier: "environment.ffmpeg", ready: model.toolStatus.ffmpeg != nil)
        statusPill(
            "Real-ESRGAN",
            identifier: "environment.realESRGAN",
            ready: model.toolStatus.realESRGAN != nil && model.toolStatus.realESRGANModels != nil
        )
    }

    @ViewBuilder
    private var environmentStatusSecondPair: some View {
        statusPill(
            "RIFE 4.6",
            identifier: "environment.rife",
            ready: model.toolStatus.rife != nil && model.toolStatus.rifeModel != nil
        )
        statusPill("VOSR Core ML", identifier: "environment.vosr", ready: model.toolStatus.generativeImageReady)
    }

    private var settingsHeaderActions: some View {
        HStack(spacing: 8) {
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

}
