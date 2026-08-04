import AppKit
import JiGuangVisionCore
import SwiftUI

struct EnginePreviewComparisonSheet: View {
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
struct PreviewComparisonSheet: View {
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
