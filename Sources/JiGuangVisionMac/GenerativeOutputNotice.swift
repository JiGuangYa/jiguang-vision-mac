import SwiftUI

/// Describes the current engine's output, not an inferred property of the
/// selected file. RGBA alone does not mean that an image is transparent.
enum GenerativeOutputGuidance {
    static let title = "生成式输出不保留透明度"
    static let detail = "透明或半透明区域会变为不透明；需要透明背景时请选择忠实超分。"
    static let reconstruction = "生成细节是推断，可能改写人脸、文字和标志；请保留原图。"
    static let accessibilitySummary = "\(title)。\(detail)\(reconstruction)"
}

/// Semantic text carries the warning; the symbol is supplemental and the
/// notice needs no colored panel, glass layer or extra modal confirmation.
struct GenerativeOutputNotice: View {
    var expanded = true

    var body: some View {
        if expanded {
            notice.accessibilityLabel(GenerativeOutputGuidance.accessibilitySummary)
        } else {
            notice.accessibilityLabel(GenerativeOutputGuidance.title)
                .help(GenerativeOutputGuidance.accessibilitySummary)
        }
    }

    private var notice: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(GenerativeOutputGuidance.title)
                    .fontWeight(expanded ? .medium : .regular)
                if expanded {
                    Text(GenerativeOutputGuidance.detail)
                    Text(GenerativeOutputGuidance.reconstruction)
                        .foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        }
        .font(.caption)
        .foregroundStyle(.primary)
        .accessibilityElement(children: .ignore)
    }
}
