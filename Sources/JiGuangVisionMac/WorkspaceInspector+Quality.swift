import JiGuangVisionCore
import SwiftUI

struct InspectorQuality: InspectorSection {
    let actions: InspectorActions
    let faithfulImage: Bool
    let generative: Bool
    let sizing: ImageOutputSizing
    let scale: Int
    let tileSize: Int
    let usesCoreML: Bool
    let customName: String?
    let customModels: [CustomModelRecord]
    let seed: Int
    let alignment: GenerativeColorAlignment
    let strength: Double
    let photo: PhotoAdjustments
    let lockedPhoto: ProcessingOptions?
    let protectText: Bool
    let protectFaces: Bool
    let featherRadius: Int
    let selections: [ImageProtectionSelection]
    let canEdit: Bool
    let files: [URL]
    let input: URL?
    let pixelSize: CGSize?

    var body: some View {
        Section {
            if let lockedPhoto {
                Text("当前素材已锁定预设。下方设置用于未锁定素材，尺寸和文件名预览按当前素材的锁定参数显示。")
                    .font(.caption).foregroundStyle(.secondary)
                if lockedPhoto.photoAdjustments.isActive {
                    Text(lockedPhoto.photoAdjustments.summary).font(.caption)
                }
                if generative, let size = pixelSize, size.width > 0, size.height > 0 {
                    let plan = ImageTargetPlan.plan(sourceWidth: Int(size.width), sourceHeight: Int(size.height),
                        sizing: lockedPhoto.imageOutputSizing, scale: lockedPhoto.imageEngine == .generative ? 4 : lockedPhoto.scale,
                        crop: lockedPhoto.photoAdjustments.crop)
                    Text("当前素材结果：\(plan.pixelSizeText)").font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.photo.dimensions")
                }
            }
            if faithfulImage {
                photoFidelityRows.disabled(sizing != .scale)
                if sizing != .scale {
                    Text("按倍率输出时可使用低 AI 感预设和区域保护")
                        .font(.caption).foregroundStyle(.secondary)
                }
                PhotoAdjustmentRows(photo: actions.options.photoAdjustments, sizing: sizing, strength: strength)
                DisplaySizingRows(model: model, displayCatalog: actions.displayCatalog,
                                  sizing: sizing, scale: scale, pixelSize: pixelSize,
                                  crop: photo.crop, lockedPhoto: lockedPhoto,
                                  hasFidelity: model.options.hasDisplaySizingConflict(for: files))
            }
            if generative {
                if photo.isActive {
                    Button("关闭照片调整和裁切以使用生成式重绘") {
                        model.options.photoAdjustments = PhotoAdjustments()
                    }
                    .accessibilityIdentifier("settings.photo.disableForGenerative")
                }
                LabeledContent("放大倍率") {
                    Label("4x · VOSR 固定", systemImage: "lock.fill")
                        .foregroundStyle(.secondary)
                }
                Stepper(value: actions.options.generativeSeed, in: 0...999_999) {
                    LabeledContent("随机种子") {
                        Text("\(seed)").monospacedDigit()
                    }
                }
                .help("相同输入、模型和种子会得到可复现结果；更换种子会生成另一组细节")
                .accessibilityLabel("生成式随机种子")
                .accessibilityIdentifier("settings.generativeSeed")
                Picker("生成后校色", selection: actions.options.generativeColorAlignment) {
                    ForEach(GenerativeColorAlignment.allCases) { alignment in
                        Text(alignment.title).tag(alignment)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("settings.colorAlignment")
            } else {
                if !faithfulImage || sizing == .scale {
                    Picker("放大倍率", selection: actions.options.scale) {
                        if let customName, customModels.contains(where: { $0.name == customName && $0.nativeScale == 1 }) {
                            Text("1x").tag(1)
                        }
                        Text("2x").tag(2)
                        Text("3x").tag(3)
                        Text("4x").tag(4)
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("settings.upscaleFactor")
                }
                Picker("显存分块", selection: usesCoreML ? .constant(0) : actions.options.tileSize) {
                    Text(usesCoreML ? "由 Core ML 模型决定" : "自动").tag(0)
                    Text("128").tag(128)
                    Text("256").tag(256)
                    Text("512").tag(512)
                }
                .pickerStyle(.menu)
                .disabled(usesCoreML)
                .help(usesCoreML ? "分块尺寸由编译后的模型决定。此选项仅对 ncnn 模型生效。" : "选择 ncnn 推理分块尺寸")
                .accessibilityIdentifier("settings.tileSize")
            }
        } header: {
            Text("质量")
        } footer: {
            if faithfulImage {
                Text("局部模型对比在保留画面内取样，应用当前照片调整和区域保护。")
            }
        }
    }

    @ViewBuilder
    private var photoFidelityRows: some View {
        Button(action: model.applyNaturalPhotoPreset) {
            Label("低 AI 感预设", systemImage: "leaf")
        }
        .disabled(!canEdit)
        .help("自然照片模型 · AI 强度 25% · 自动保护文字；保留现有手动区域")
        .accessibilityIdentifier("settings.naturalPhotoPreset")
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                Text("\(Int((strength * 100).rounded()))%")
                    .monospacedDigit()
            } label: {
                Text("AI 增强强度")
                Text("0% 仅原图插值；100% 保留 AI 细节。降低强度可减少塑料感，细节也会更柔和。")
            }
            Slider(value: actions.options.imageAIStrength, in: 0...1, step: 0.05)
                .accessibilityLabel("AI 增强强度")
                .accessibilityValue("\(Int((strength * 100).rounded()))%")
                .accessibilityIdentifier("settings.imageAIStrength")
                .labelsHidden()
                .frame(maxWidth: .infinity)
        }
        Toggle(isOn: actions.options.protectImageText) {
            Text("自动保护文字")
            Text("保护区保留原本的字形和模糊程度，不补写猜测的文字；漏检时请手动框选。")
        }
        .help("检测文字位置并保留原图插值，不使用识别结果重画文字。模糊小字可能漏检。")
        .accessibilityLabel("自动保护文字")
        .accessibilityIdentifier("settings.protectImageText")
        Toggle(isOn: actions.options.protectImageFaces) {
            Text("自动保护人脸")
            Text("在本机查找人脸并保留原图插值。侧脸或遮挡处可手动补框。")
        }
        .accessibilityLabel("自动保护人脸")
        .accessibilityIdentifier("settings.protectImageFaces")
        Stepper("保护区羽化 \(featherRadius) 像素", value: actions.options.imageProtectionFeatherRadius,
                in: PhotoFidelityProcessor.featherRange)
            .help("在保护框外侧平滑过渡，按输出像素计算。0 表示硬边。")
            .accessibilityLabel("保护区外侧羽化半径")
            .accessibilityValue("\(featherRadius) 个输出像素")
            .accessibilityIdentifier("settings.protectionFeather")
        HStack {
            Button("框选保护区域…", action: actions.openImageProtectionEditor)
                .disabled(!canEdit || input == nil || lockedPhoto.map {
                    $0.imageOutputSizing != .scale || $0.imageEngine != .faithful
                } == true)
                .accessibilityIdentifier("settings.editImageProtection")
            Spacer()
            if let input,
               let selection = selections.first(where: { $0.input == input.standardizedFileURL }),
               !selection.rectangles.isEmpty {
                Text("\(selection.rectangles.count) 区").foregroundStyle(.secondary)
                Button("清除") { model.clearImageProtection(for: input) }
                    .accessibilityLabel("清除当前素材的手动保护区域")
            }
        }
    }
}

private struct DisplaySizingRows: View {
    let model: AppModel
    @ObservedObject var displayCatalog: DisplayCatalog
    let sizing: ImageOutputSizing
    let scale: Int
    let pixelSize: CGSize?
    let crop: PhotoCrop
    let lockedPhoto: ProcessingOptions?
    let hasFidelity: Bool
    @State private var targetPixelsDraft = ""
    @State private var targetPixelsError: String?

    private var selectedDisplayTarget: DisplayTarget {
        if case .display(let target, _) = sizing { return target }
        return displayCatalog.targets.first ?? DisplayTarget.presets[0]
    }

    private var selectedDisplayFit: DisplayFit {
        if case .display(_, let fit) = sizing { return fit }
        return .fill
    }

    @ViewBuilder
    var body: some View {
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
            Text("适配显示器").tag("display").disabled(hasFidelity || crop.isActive)
            Text("长边像素").tag("longEdge").disabled(hasFidelity)
            Text("短边像素").tag("shortEdge").disabled(hasFidelity)
            Text("宽度像素").tag("width").disabled(hasFidelity)
            Text("高度像素").tag("height").disabled(hasFidelity)
        }
        .accessibilityIdentifier("settings.imageOutputSizing")
        if hasFidelity {
            Text("使用指定尺寸前，请恢复 100% AI 强度并关闭文字、人脸和手动区域保护。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if case .display(let target, _) = model.options.imageOutputSizing {
            Picker("目标", selection: Binding(
                get: { selectedDisplayTarget },
                set: { model.options.imageOutputSizing = .display($0, selectedDisplayFit) }
            )) {
                ForEach(displayCatalog.menuTargets(selected: target), id: \.self) { item in
                    let disconnected = item.displayUUID != nil && !displayCatalog.targets.contains(where: { $0.displayUUID == item.displayUUID })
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
        if let custom = sizing.customPixels {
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
        if let size = pixelSize, size.width > 0, size.height > 0 {
            let effective = lockedPhoto?.imageOutputSizing ?? sizing
            let plan = ImageTargetPlan.plan(sourceWidth: Int(size.width), sourceHeight: Int(size.height),
                                            sizing: effective, scale: lockedPhoto?.imageEngine == .generative ? 4 : lockedPhoto?.scale ?? scale,
                                            crop: lockedPhoto?.photoAdjustments.crop ?? crop)
            if let region = plan.sourceCrop {
                Text("保留范围从左上 \(region.x), \(region.y) 开始，宽 \(region.width) 高 \(region.height) 像素。")
                    .font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.photo.retained")
            }
            if plan.finalWidth > 0 {
                Text("当前素材结果：\(plan.pixelSizeText)").font(.caption).foregroundStyle(.secondary)
                    .accessibilityIdentifier("settings.photo.dimensions")
            }
            if plan.requestedScale == nil, effective != .scale, !plan.outputLimitExceeded {
                Text("原图已覆盖目标尺寸，将直接缩放、不经过 AI").font(.caption).foregroundStyle(.secondary)
            }
            if plan.finalWidth == 0 {
                Text("原图太小，无法保留所选画幅，请改用自由裁切。").font(.caption).foregroundStyle(.red)
            } else if plan.outputLimitExceeded {
                Text("目标尺寸超出限制（\(ImageTargetPlan.outputLimitText)），这张图片会处理失败。")
                    .font(.caption).foregroundStyle(.red)
            } else if let issue = (lockedPhoto ?? model.options).photoAdjustments.sizeIssue(
                width: Int(size.width), height: Int(size.height), plan: plan
            ) {
                Text(issue).font(.caption).foregroundStyle(.red)
                    .accessibilityIdentifier("settings.photo.sizeIssue")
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
}

struct InspectorImageOutput: InspectorSection {
    let actions: InspectorActions
    let format: ImageOutputFormat
    let quality: ImageOutputQuality
    let compression: ImageCompression
    let sizePresentation: ImageSizePresentation
    let colorSpace: ImageColorSpace
    let preserveMetadata: Bool
    let preserveLocation: Bool
    let animationFormat: AnimatedImage.Format?
    let animations: [URL: WorkspaceImageMetadata.Animation]
    let engine: ImageProcessingEngine
    let sizing: ImageOutputSizing
    let protectText: Bool
    let selections: [ImageProtectionSelection]

    var body: some View {
        let bindings = ImageOutputBindings(options: actions.options)
        Section("图片输出") {
            Picker("输出格式", selection: bindings.format) {
                ForEach(ImageOutputFormat.allCases) { format in
                    Text(format.title).tag(format)
                        .disabled(!format.isAvailable)
                }
            }
            .accessibilityIdentifier("settings.imageOutputFormat")
            if format == .avif && !ImageOutputFormat.avif.isAvailable {
                Text("此 Mac 不支持 AVIF 编码，请改选 HEIC 或 PNG")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if format == .jpegXL && !ImageOutputFormat.jpegXL.isAvailable {
                Text("JPEG XL 需要 macOS 14 或更新版本，请改选 HEIC 或 PNG")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ImageQualityControls(bindings: bindings, format: format, quality: quality, compression: compression)
            sizePresentation.row
            if format == .jpegXL && preserveMetadata {
                Text("JPEG XL 暂不写入拍摄信息，需要保留时请改选其他格式。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if format == .jpeg {
                Text("含透明像素的图片会自动改存 PNG")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("色彩空间", selection: actions.options.imageColorSpace) {
                ForEach(ImageColorSpace.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .help("跟随原图会保留兼容的广色域 ICC；sRGB 适合旧软件")
            .accessibilityIdentifier("settings.imageColorSpace")
            Toggle(isOn: actions.options.preserveMetadata) {
                Text("保留拍摄信息")
                Text("包括拍摄时间、相机镜头、曝光、版权、关键词和评级。")
            }
            .accessibilityIdentifier("settings.preserveMetadata")
            Toggle(isOn: actions.options.preserveLocation) {
                Text("包含位置")
                Text("写入 GPS 以及城市、国家等位置字段。")
            }
            .disabled(!preserveMetadata)
            .accessibilityIdentifier("settings.preserveLocation")
            if !animations.isEmpty { animatedImageRows }
        }
    }

    @ViewBuilder
    private var animatedImageRows: some View {
        Picker(selection: actions.options.animatedImageFormat) {
            Text("与原图相同").tag(AnimatedImage.Format?.none)
            ForEach(AnimatedImage.Format.allCases) { Text($0.title).tag(Optional($0)) }
        } label: {
            Text("动图格式")
            Text("动图逐帧放大，帧延迟和循环次数不变")
        }
        .accessibilityLabel("动图格式")
        .accessibilityIdentifier("settings.animatedImageFormat")
        if animationFormat == .webp || (animationFormat == nil && animations.values.contains { $0.format == .webp }) {
            Picker("WebP 动图质量", selection: actions.options.imageOutputQuality) {
                ForEach(ImageOutputQuality.allCases) { quality in
                    Text(quality == .maximum ? "最高（无损）" : quality.title).tag(quality)
                }
            }
            .accessibilityIdentifier("settings.animatedWebPQuality")
        }
        Text("质量滑块、无损开关和 TIFF 压缩只用于静态图片。")
            .font(.caption).foregroundStyle(.secondary)
        if animationFormat == .gif, animations.values.contains(where: { $0.format != .gif }) {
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
}
