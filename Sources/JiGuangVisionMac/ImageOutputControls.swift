import JiGuangVisionCore
import SwiftUI

/// Each edit reads the current recipe and publishes a single coherent update
/// (including when a preset or a format changes while the view is mounted).
@MainActor
struct ImageOutputBindings {
    let options: Binding<ProcessingOptions>

    var format: Binding<ImageOutputFormat> {
        Binding(get: { options.wrappedValue.imageOutputFormat }, set: { options.wrappedValue.selectImageOutputFormat($0) })
    }

    var quality: Binding<ImageOutputQuality?> {
        let format = options.wrappedValue.imageOutputFormat
        return Binding(get: {
            let current = options.wrappedValue
            return current.imageCompression.qualityPercent == nil ? current.imageOutputQuality : nil
        }, set: { selected in
            guard let selected else { return }
            var value = options.wrappedValue
            guard value.imageOutputFormat == format, format.isLossy, !value.imageCompression.lossless else { return }
            value.imageOutputQuality = selected
            value.imageCompression.qualityPercent = nil
            options.wrappedValue = value
        })
    }

    var percent: Binding<Double> {
        // A dragging slider can deliver one final edit after a different
        // format or preset has replaced the controls.
        let format = options.wrappedValue.imageOutputFormat
        return Binding(get: {
            let current = options.wrappedValue
            let percent = current.imageCompression.percent(current.imageOutputQuality)
            return Double(ImageCompression.qualityRange.contains(percent) ? percent : current.imageOutputQuality.percent)
        }, set: { newValue in
            var current = options.wrappedValue
            guard current.imageOutputFormat == format, format.isLossy, !current.imageCompression.lossless,
                  let value = Int(exactly: newValue.rounded()), ImageCompression.qualityRange.contains(value) else { return }
            current.imageCompression.qualityPercent = value
            options.wrappedValue = current
        })
    }

    var lossless: Binding<Bool> {
        let format = options.wrappedValue.imageOutputFormat
        return Binding(get: { options.wrappedValue.imageCompression.lossless }, set: { enabled in
            guard format.supportsLosslessOption, options.wrappedValue.imageOutputFormat == format else { return }
            options.wrappedValue.imageCompression.lossless = enabled
        })
    }

    var tiff: Binding<TIFFCompression> {
        Binding(get: { options.wrappedValue.imageCompression.tiff }, set: { compression in
            guard options.wrappedValue.imageOutputFormat == .tiff else { return }
            options.wrappedValue.imageCompression.tiff = compression
        })
    }
}

struct ImageQualityControls: View {
    let bindings: ImageOutputBindings
    let format: ImageOutputFormat
    let quality: ImageOutputQuality
    let compression: ImageCompression

    var body: some View {
        if format == .tiff {
            Picker("TIFF 压缩", selection: bindings.tiff) {
                ForEach(TIFFCompression.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("TIFF 压缩方式")
            .accessibilityIdentifier("settings.tiffCompression")
            .help("三种方式均保留 16 位像素。无压缩文件通常更大。")
        } else if format.isLossy {
            if format.supportsLosslessOption {
                Toggle("无损编码", isOn: bindings.lossless)
                    .accessibilityLabel("静态图片无损编码")
                    .accessibilityIdentifier("settings.imageLossless")
                    .help("原样保存处理后的像素。关闭后恢复有损质量设置。")
            }
            if !compression.lossless {
                Picker("输出质量", selection: bindings.quality) {
                    ForEach(ImageOutputQuality.allCases) { Text("\($0.title) · \($0.percent)%").tag(Optional($0)) }
                    if let percent = compression.qualityPercent {
                        Text("自定 · \(percent)%").tag(ImageOutputQuality?.none)
                    }
                }
                .accessibilityIdentifier("settings.imageOutputQuality")
                HStack {
                    Slider(value: bindings.percent, in: 60...100, step: 1)
                        .accessibilityLabel("静态图片质量")
                        .accessibilityValue("\(compression.percent(quality))%")
                        .accessibilityIdentifier("settings.imageQualityPercent")
                        .help("用方向键逐级调整质量，范围为 60% 到 100%。100% 仍采用有损编码。")
                    Text("\(compression.percent(quality))%")
                        .monospacedDigit().accessibilityHidden(true)
                }
                if compression.percent(quality) == 100 {
                    Text("100% 仍采用有损编码。").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

@MainActor
enum ImageOutputPreview {
    static func options(for url: URL, model: AppModel) -> ProcessingOptions {
        model.queuePresetLocks.recipe(for: url, mode: model.mode, options: model.options).options
    }

    static func suggestedURL(for url: URL, model: AppModel, animation: WorkspaceImageMetadata.Animation?) -> URL {
        let options = options(for: url, model: model)
        let size = model.isLoadingWorkspacePreview ? nil : model.workspacePreviewPixelSize
        let estimate = size.flatMap { size -> ImageOutputSizeEstimate? in
            guard let width = Int(exactly: size.width), let height = Int(exactly: size.height) else { return nil }
            return ImageOutputSizeEstimate(sourceWidth: width, sourceHeight: height, options: options)
        }
        let suggested = model.processor.suggestedOutputURL(
            for: url, mode: model.mode, options: options, width: estimate?.width, height: estimate?.height, fps: nil
        )
        guard let animation else { return suggested }
        return suggested.deletingPathExtension()
            .appendingPathExtension((options.animatedImageFormat ?? animation.format).fileExtension)
    }
}

enum ImageSizePresentation: Equatable {
    case message(String)
    case estimate(ImageOutputSizeEstimate, locked: Bool)

    @MainActor
    init(model: AppModel, animations: [URL: WorkspaceImageMetadata.Animation]) {
        guard let url = model.browsingURL else {
            self = .message("选择图片后可估算单张成品体积。")
            return
        }
        guard animations[url] == nil else {
            self = .message("动图体积取决于帧数和画面变化，暂不估算。")
            return
        }
        guard !model.isLoadingWorkspacePreview, let size = model.workspacePreviewPixelSize, let width = Int(exactly: size.width),
              let height = Int(exactly: size.height) else {
            self = .message(model.unavailableWorkspacePreviewInput == url ? "无法读取图片尺寸，暂不估算。" : "正在读取图片尺寸…")
            return
        }
        let preset = model.queuePresetLocks[url]
        let options = ImageOutputPreview.options(for: url, model: model)
        guard let estimate = ImageOutputSizeEstimate(sourceWidth: width, sourceHeight: height, options: options) else {
            self = .message(options.imageOutputFormat == .webp
                ? "WebP 每边最多 16383 像素，请检查输出尺寸。" : "无法估算，请检查输出尺寸或压缩设置。")
            return
        }
        self = .estimate(estimate, locked: preset != nil)
    }

    @MainActor @ViewBuilder var row: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch self {
            case .message(let message):
                Text(message).font(.caption).foregroundStyle(.secondary)
            case .estimate(let estimate, let locked):
                Text("当前图片预计体积 \(estimate.rangeText)")
                    .font(.callout.weight(.medium)).monospacedDigit()
                Group {
                    Text("\(locked ? "锁定预设 · " : "")\(String(estimate.width))×\(String(estimate.height)) · \(estimate.basis)")
                    Text("按目标像素数和常见压缩率估算。纹理、透明度和拍摄信息会影响实际大小。")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("当前图片预估体积")
        .accessibilityValue(spokenEstimate)
        .accessibilityIdentifier("settings.imageOutputSizeEstimate")
    }

    private var spokenEstimate: String {
        switch self {
        case .message(let message): return message
        case .estimate(let estimate, let locked):
            let range = estimate.rangeText.replacingOccurrences(of: "–", with: " 到 ")
            return "\(range)，\(locked ? "锁定预设，" : "")\(estimate.width) 乘 \(estimate.height) 像素，\(estimate.basis)。纹理、透明度和拍摄信息会影响实际大小。"
        }
    }
}
