import AppKit
import ImageIO
import JiGuangVisionCore
import SwiftUI

private enum PreviewSheetLayout {
    static let threeColumnBreakpoint: CGFloat = 600
    static let cardSpacing: CGFloat = 14
    static let cardRadius: CGFloat = 14
    static let imageRadius: CGFloat = 10
    // The app's mainWindow can be nil while inference finishes in the
    // background. Use the owning window, regardless of activation or focus.
    static func size(for windowSize: CGSize) -> CGSize {
        CGSize(width: min(1000, max(520, windowSize.width - 80)),
               height: min(680, max(460, windowSize.height - 100)))
    }
}

/// Keep dismissal and model decisions reachable even while inspecting long details.
private struct PreviewSheetFrame<Header: View, Content: View, Actions: View>: View {
    let windowSize: CGSize
    @ViewBuilder let header: () -> Header
    @ViewBuilder let content: (CGSize) -> Content
    @ViewBuilder let actions: () -> Actions
    @VisionAccessibility private var accessibility

    var body: some View {
        let size = PreviewSheetLayout.size(for: windowSize)
        // On Liquid Glass systems the sheet keeps its native material: no
        // opaque fill, bar background or hard separators of its own.
        let glass = accessibility.floatsControlsOnGlass
        VStack(spacing: 0) {
            header().padding(20)
            if !glass { Divider() }
            GeometryReader { geometry in
                ScrollView {
                    content(geometry.size)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            if !glass { Divider() }
            actions()
                .padding(.horizontal, 20).padding(.vertical, 14)
                .frame(maxWidth: .infinity)
                .background(glass ? AnyShapeStyle(.clear) : AnyShapeStyle(.bar))
        }
        .frame(width: size.width, height: size.height)
        .background(glass ? Color.clear : Color(nsColor: .windowBackgroundColor))
        // Results contain no unsaved edits. Allow standard Quit to reach the
        // app delegate so it can release this comparison's temporary files.
        .visionAllowsAppTermination()
    }
}

struct EnginePreviewComparisonSheet: View {
    let comparison: EnginePreviewComparison
    let parentWindowSize: CGSize
    let chooseEngine: (ImageProcessingEngine) -> Void
    let close: () -> Void
    @State private var showsIndividualPreviews = false

    var body: some View {
        PreviewSheetFrame(windowSize: parentWindowSize, header: { header }, content: { size in
                VStack(alignment: .leading, spacing: 16) {
                    InteractivePreviewComparison(
                        leftTitle: "忠实超分",
                        rightTitle: "生成式重绘",
                        leftURL: comparison.faithfulURL,
                        rightURL: comparison.generativeURL,
                        accessibilityIdentifier: "preview.engineSheet.comparison",
                        maximumImageHeight: max(140, min(340, size.height - 180))
                    )
                    DisclosureGroup("查看原图与独立预览", isExpanded: $showsIndividualPreviews) {
                        cards(useThreeColumns: size.width >= PreviewSheetLayout.threeColumnBreakpoint)
                            .padding(.top, 12)
                    }
                    .accessibilityIdentifier("preview.engineSheet.details")
                }
        }, actions: {
            VStack(spacing: 10) {
                GenerativeOutputNotice()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("preview.engineSheet.generativeOutputNotice")
                VisionGlassEffectGroup(spacing: 12) {
                    HStack(spacing: 12) {
                        engineAction(.faithful)
                        engineAction(.generative)
                    }
                }
            }
        })
    }

    private func engineAction(_ engine: ImageProcessingEngine) -> some View {
        Button { chooseEngine(engine) } label: {
            Text("使用\(engine.title)").frame(maxWidth: .infinity)
        }
        .visionSecondaryButtonStyle()
        .accessibilityIdentifier("preview.chooseEngine.\(engine.rawValue)")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("忠实 / 生成式局部对比")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("\(comparison.inputName) · \(comparison.cropKind) · 相同局部，均放大 4 倍")
                    .accessibilityIdentifier("preview.engineSheet.input")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .help(comparison.inputName)
            }
            Spacer(minLength: 0)
            Button("关闭", action: close)
                .visionSecondaryButtonStyle()
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭忠实与生成式局部对比")
                .accessibilityIdentifier("preview.engineSheet.close")
        }
    }

    @ViewBuilder
    private func cards(useThreeColumns: Bool) -> some View {
        if useThreeColumns {
            HStack(alignment: .top, spacing: PreviewSheetLayout.cardSpacing) {
                engineCards
            }
        } else {
            VStack(alignment: .leading, spacing: PreviewSheetLayout.cardSpacing) {
                engineCards
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var engineCards: some View {
        imageCard(
            title: "原始局部",
            subtitle: "仅供对照",
            url: comparison.originalURL,
            imageAccessibilityLabel: "原始局部预览图",
            imageAccessibilityValue: "\(comparison.inputName)，\(comparison.cropKind)，仅供对照"
        )
        imageCard(
            title: "忠实超分",
            subtitle: comparison.faithfulModelTitle,
            url: comparison.faithfulURL,
            imageAccessibilityLabel: "忠实超分预览图",
            imageAccessibilityValue: "\(comparison.faithfulModelTitle)，同一局部的 4 倍忠实超分结果"
        )
        imageCard(
            title: "生成式重绘",
            subtitle: "VOSR · 种子 \(comparison.seed) · \(comparison.colorAlignment.title)",
            url: comparison.generativeURL,
            imageAccessibilityLabel: "生成式重绘预览图",
            imageAccessibilityValue: "VOSR，同一局部的 4 倍生成式结果，种子 \(comparison.seed)，\(comparison.colorAlignment.title)"
        )
    }

    private func imageCard(
        title: String,
        subtitle: String,
        url: URL,
        imageAccessibilityLabel: String,
        imageAccessibilityValue: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 9) {
                Text(title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 60, alignment: .topLeading)

            previewImage(
                title: title,
                url: url,
                accessibilityLabel: imageAccessibilityLabel,
                accessibilityValue: imageAccessibilityValue
            )

        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .previewCardSurface()
    }

    @ViewBuilder
    private func previewImage(
        title: String,
        url: URL,
        accessibilityLabel: String,
        accessibilityValue: String
    ) -> some View {
        DecodedPreviewImages(urls: [url], placeholderHeight: 220) { images in
            if let image = images[0] {
                PreviewImageSurface(image: image)
                    .accessibilityLabel(Text(accessibilityLabel))
                    .accessibilityValue(Text(accessibilityValue))
            } else {
                Label("无法显示\(title)预览", systemImage: "photo.badge.exclamationmark")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(Text("\(accessibilityLabel)不可用"))
                    .accessibilityValue(Text("无法载入图像。\(accessibilityValue)"))
            }
        }
        .frame(height: 220)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor), in: RoundedRectangle(cornerRadius: PreviewSheetLayout.imageRadius))
        .clipped()
    }
}

struct PreviewComparisonSheet: View {
    let comparison: PreviewComparison
    let parentWindowSize: CGSize
    let chooseModel: (Bool) -> Void
    let close: () -> Void
    @State private var showsIndividualPreviews = false

    var body: some View {
        PreviewSheetFrame(windowSize: parentWindowSize, header: { header }, content: { size in
                VStack(alignment: .leading, spacing: 18) {
                    InteractivePreviewComparison(
                        leftTitle: comparison.leftTitle,
                        rightTitle: comparison.rightTitle,
                        leftURL: comparison.leftURL,
                        rightURL: comparison.rightURL,
                        accessibilityIdentifier: "preview.modelSheet.comparison",
                        maximumImageHeight: max(140, min(340, size.height - 180))
                    )
                    DisclosureGroup("查看原图与独立预览", isExpanded: $showsIndividualPreviews) {
                        cards(useThreeColumns: size.width >= PreviewSheetLayout.threeColumnBreakpoint)
                            .padding(.top, 12)
                    }
                    .accessibilityIdentifier("preview.modelSheet.details")
                }
        }, actions: {
            VStack(spacing: 10) {
                Text(comparison.video.map { "同一参考帧 · \($0.scale) 倍。采用一侧的模型与清理参数后，可继续调整再处理全片。" }
                     ?? "\(comparison.photoOutput)。选择模型只更新未锁定素材的设置。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                VisionGlassEffectGroup(spacing: 12) {
                    HStack(spacing: 12) {
                        modelAction(left: true)
                        modelAction(left: false)
                    }
                }
            }
        })
    }

    private func modelAction(left: Bool) -> some View {
        let model = left ? comparison.leftModel : comparison.rightModel
        let side = left ? "左侧" : "右侧"
        let video = comparison.video != nil
        return Button { chooseModel(left) } label: {
            Text(video ? "使用\(side)设置" : "使用\(model.title)").frame(maxWidth: .infinity)
        }
        .visionSecondaryButtonStyle()
        .accessibilityLabel(video ? "使用\(side)设置，\(left ? comparison.leftTitle : comparison.rightTitle)" : "使用\(model.title)")
        .accessibilityIdentifier(video ? (left ? "preview.chooseLeft" : "preview.chooseRight") : "preview.chooseModel.\(model.rawValue)")
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(comparison.video == nil ? "智能局部对比" : "视频参考帧局部对比")
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text("\(comparison.inputName) · \(comparison.cropKind)")
                    .accessibilityIdentifier("preview.modelSheet.input")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle)
                    .help(comparison.inputName)
            }
            Spacer(minLength: 0)
            Button("关闭", action: close)
                .visionSecondaryButtonStyle()
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭智能局部对比")
                .accessibilityIdentifier("preview.modelSheet.close")
        }
    }

    @ViewBuilder
    private func cards(useThreeColumns: Bool) -> some View {
        if useThreeColumns {
            HStack(alignment: .top, spacing: PreviewSheetLayout.cardSpacing) {
                modelCards
            }
        } else {
            VStack(alignment: .leading, spacing: PreviewSheetLayout.cardSpacing) {
                modelCards
            }
            .frame(maxWidth: 680)
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var modelCards: some View {
        imageCard(
            title: "原始局部",
            subtitle: comparison.video == nil ? "调整前的局部" : "清理前的参考帧",
            url: comparison.originalURL,
            imageAccessibilityLabel: "原始局部预览图",
            imageAccessibilityValue: "\(comparison.inputName)，\(comparison.cropKind)"
        )
        imageCard(
            title: comparison.leftTitle,
            subtitle: comparison.leftModel.summary,
            url: comparison.leftURL,
            imageAccessibilityLabel: "\(comparison.leftTitle)预览图",
            imageAccessibilityValue: "\(comparison.leftModel.summary)，\(outputDescription)"
        )
        imageCard(
            title: comparison.rightTitle,
            subtitle: comparison.rightModel.summary,
            url: comparison.rightURL,
            imageAccessibilityLabel: "\(comparison.rightTitle)预览图",
            imageAccessibilityValue: "\(comparison.rightModel.summary)，\(outputDescription)"
        )
    }

    private var outputDescription: String {
        comparison.video.map { "同一局部的 \($0.scale) 倍推理结果" } ?? comparison.photoOutput
    }

    private func imageCard(
        title: String,
        subtitle: String,
        url: URL,
        imageAccessibilityLabel: String,
        imageAccessibilityValue: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 9) {
                Text(title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 60, alignment: .topLeading)

            previewImage(
                title: title,
                url: url,
                accessibilityLabel: imageAccessibilityLabel,
                accessibilityValue: imageAccessibilityValue
            )

        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .previewCardSurface()
    }

    @ViewBuilder
    private func previewImage(
        title: String,
        url: URL,
        accessibilityLabel: String,
        accessibilityValue: String
    ) -> some View {
        DecodedPreviewImages(urls: [url], placeholderHeight: 220) { images in
            if let image = images[0] {
                PreviewImageSurface(image: image)
                    .accessibilityLabel(Text(accessibilityLabel))
                    .accessibilityValue(Text(accessibilityValue))
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.largeTitle)
                    Text("无法显示\(title)预览")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("\(accessibilityLabel)不可用"))
                .accessibilityValue(Text("无法载入图像。\(accessibilityValue)"))
            }
        }
        .frame(height: 220)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .underPageBackgroundColor), in: RoundedRectangle(cornerRadius: PreviewSheetLayout.imageRadius))
        .clipped()
    }
}

private struct InteractivePreviewComparison: View {
    @VisionAccessibility private var accessibility

    let leftTitle: String
    let rightTitle: String
    let accessibilityIdentifier: String
    let maximumImageHeight: CGFloat

    @State private var splitPosition = 0.5

    private let leftURL: URL
    private let rightURL: URL

    init(
        leftTitle: String,
        rightTitle: String,
        leftURL: URL,
        rightURL: URL,
        accessibilityIdentifier: String,
        maximumImageHeight: CGFloat
    ) {
        self.leftTitle = leftTitle
        self.rightTitle = rightTitle
        self.accessibilityIdentifier = accessibilityIdentifier
        self.maximumImageHeight = maximumImageHeight
        self.leftURL = leftURL
        self.rightURL = rightURL
    }

    private func aspectRatio(of image: NSImage) -> CGFloat {
        let size = image.size
        guard size.height > 0 else { return 1 }
        return max(0.5, min(2, size.width / size.height))
    }

    private var splitPercentage: Int {
        Int((splitPosition * 100).rounded())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Label("拖动查看细节差异", systemImage: "rectangle.split.2x1")
                    .font(.headline)
                Spacer(minLength: 0)
                Text("左侧 \(splitPercentage)%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }

            DecodedPreviewImages(urls: [leftURL, rightURL], placeholderHeight: 180) { images in
                if let leftImage = images[0], let rightImage = images[1] {
                    VStack(alignment: .leading, spacing: 12) {
                        comparisonCanvas(leftImage: leftImage, rightImage: rightImage)
                            .frame(maxWidth: maximumImageHeight * aspectRatio(of: leftImage))
                            .frame(maxWidth: .infinity)

                        VStack(spacing: 6) {
                            Slider(value: $splitPosition, in: 0 ... 1)
                                .focusable()
                                .onMoveCommand { direction in
                                    if direction == .left { splitPosition = max(0, splitPosition - 0.01) }
                                    if direction == .right { splitPosition = min(1, splitPosition + 0.01) }
                                }
                                .accessibilityLabel("对比分隔位置")
                                .accessibilityValue("左侧\(leftTitle)\(splitPercentage)%，右侧\(rightTitle)\(100 - splitPercentage)%")
                                .accessibilityHint("聚焦后，使用左右方向键每次调整百分之一。")
                                .accessibilityIdentifier("\(accessibilityIdentifier).slider")

                            HStack(alignment: .top, spacing: 12) {
                                Text(leftTitle)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 16)
                                Text(rightTitle)
                                    .multilineTextAlignment(.trailing)
                            }
                            .lineLimit(2)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Label("无法载入交互对比预览", systemImage: "photo.badge.exclamationmark")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 180)
                        .accessibilityValue("请改用下方的独立预览图进行对比。")
                }
            }
        }
        .padding(13)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity)
        .previewCardSurface()
    }

    private func comparisonCanvas(leftImage: NSImage, rightImage: NSImage) -> some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let splitWidth = width * splitPosition

            ZStack(alignment: .leading) {
                PreviewComparisonImageLayers(leftImage: leftImage, rightImage: rightImage,
                                             size: geometry.size, splitPosition: splitPosition)

                // An opaque black-and-white edge remains visible over either
                // bright or dark image details, without depending on a shadow.
                Rectangle()
                    .fill(.black)
                    .frame(width: 4)
                    .overlay { Rectangle().fill(.white).frame(width: 2) }
                    .offset(x: splitWidth - 2)
                    .accessibilityHidden(true)

                comparisonHandle
                    .shadow(color: .black.opacity(accessibility.increasedContrast ? 0 : 0.28), radius: 4, y: 1)
                    .offset(x: min(max(0, splitWidth - 15), max(0, width - 30)))
                    .accessibilityHidden(true)

                comparisonLabel(width < 300 ? "左" : leftTitle, alignment: .topLeading)
                comparisonLabel(width < 300 ? "右" : rightTitle, alignment: .topTrailing)
            }
            .contentShape(Rectangle())
            .simultaneousGesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        guard abs(value.translation.width) >= abs(value.translation.height) else { return }
                        splitPosition = min(1, max(0, value.location.x / width))
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel("交互式图像对比")
            .accessibilityValue("左侧\(leftTitle)\(splitPercentage)%，右侧\(rightTitle)\(100 - splitPercentage)%")
            .accessibilityHint("可在图像上拖动，也可使用下方的滑块精确调整。")
            .accessibilityIdentifier(accessibilityIdentifier)
        }
        .aspectRatio(aspectRatio(of: leftImage), contentMode: .fit)
        .background(Color(nsColor: .underPageBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: PreviewSheetLayout.imageRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: PreviewSheetLayout.imageRadius, style: .continuous)
                .stroke(accessibility.emphasizesBoundaries ? Color.primary : Color.white.opacity(0.14),
                        lineWidth: accessibility.emphasizesBoundaries ? 2 : 1)
        }
    }

    private var handleSymbol: some View {
        Image(systemName: "arrow.left.and.right")
            .font(.caption.weight(.bold))
            .foregroundStyle(.primary)
            .padding(7)
    }

    @ViewBuilder
    private var comparisonHandle: some View {
#if compiler(>=6.2)
        if #available(macOS 26.0, *), !accessibility.reduceTransparency, !accessibility.increasedContrast {
            handleSymbol
                .glassEffect(.clear.interactive(!accessibility.reduceMotion), in: Circle())
                .overlay { handleBorder }
        } else {
            fallbackHandle
        }
#else
        fallbackHandle
#endif
    }

    private var fallbackHandle: some View {
        handleSymbol
            .background {
                if accessibility.reduceTransparency || accessibility.increasedContrast {
                    Circle().fill(Color(nsColor: .controlBackgroundColor))
                } else {
                    Circle().fill(.regularMaterial)
                }
            }
            .overlay { handleBorder }
    }

    private var handleBorder: some View {
        Circle().stroke(
            accessibility.emphasizesBoundaries ? Color.primary : Color.white.opacity(0.7),
            lineWidth: accessibility.emphasizesBoundaries ? 2 : 1
        )
    }

    private func comparisonLabel(_ title: String, alignment: Alignment) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .visionFloatingGlass(.capsule) { label in
                label
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.black.opacity(accessibility.reduceTransparency || accessibility.increasedContrast ? 1 : 0.64), in: Capsule())
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Decodes comparison images on a background thread, so opening or
/// redrawing a sheet never reads image files on the main thread.
@MainActor
private enum PreviewImageDecoder {
    private struct Decoded: @unchecked Sendable { let image: CGImage? }

    static func image(at url: URL) async -> NSImage? {
        let decoded = await Task.detached(priority: .userInitiated) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return Decoded(image: nil)
            }
            return Decoded(image: CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            ))
        }.value
        guard let image = decoded.image else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// Shows `content` with the images at `urls` (nil for one that cannot be
/// decoded) once they are loaded, and a spinner until then.
private struct DecodedPreviewImages<Content: View>: View {
    let urls: [URL]
    let placeholderHeight: CGFloat
    @ViewBuilder let content: ([NSImage?]) -> Content
    @State private var loaded: (urls: [URL], images: [NSImage?])?

    var body: some View {
        if let loaded, loaded.urls == urls {
            content(loaded.images)
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: placeholderHeight)
                .accessibilityLabel("正在载入预览图像")
                .task(id: urls) {
                    var images: [NSImage?] = []
                    for url in urls { images.append(await PreviewImageDecoder.image(at: url)) }
                    guard !Task.isCancelled else { return }
                    loaded = (urls, images)
                }
        }
    }
}

private struct PreviewCardSurface: ViewModifier {
    @VisionAccessibility private var accessibility

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: PreviewSheetLayout.cardRadius, style: .continuous)
        if accessibility.floatsControlsOnGlass, #available(macOS 14.0, *) {
            // Content groups on a glass sheet use the flat grouped fill.
            content.background(Color(nsColor: .quaternarySystemFill), in: shape)
        } else {
            content.background(Color(nsColor: .controlBackgroundColor), in: shape)
                .overlay {
                    shape.stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                }
        }
    }
}

private extension View {
    func previewCardSurface() -> some View {
        modifier(PreviewCardSurface())
    }
}
