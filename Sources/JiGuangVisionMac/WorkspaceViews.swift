import AppKit
import JiGuangVisionCore
import SwiftUI

/// Inspector presentation changes the hosted content width. Breakpoints must
/// follow the complete window, not feed that changed content width back into
/// the decision to present the inspector.
struct WorkspaceWindowSizeReader: NSViewRepresentable {
    let onChange: (CGSize) -> Void

    func makeNSView(context: Context) -> SizeView { SizeView(onChange: onChange) }
    func updateNSView(_ view: SizeView, context: Context) { view.onChange = onChange }

    final class SizeView: NSView {
        var onChange: (CGSize) -> Void
        private var lastSize: CGSize?

        init(onChange: @escaping (CGSize) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { return nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            lastSize = nil
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(windowResized),
                                                       name: NSWindow.didResizeNotification, object: window)
            }
            windowResized()
        }

        @objc private func windowResized() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let size = self.window?.frame.size, size != self.lastSize else { return }
                self.lastSize = size
                self.onChange(size)
            }
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}

struct WorkspaceInspectorModifier<Panel: View>: ViewModifier {
    let wide: Bool
    @Binding var showsInspector: Bool
    @Binding var showsSheet: Bool
    var onSheetDismiss: () -> Void = {}
    @ViewBuilder let panel: () -> Panel
    @State private var nativeInspectorPresented = false

    @ViewBuilder
    func body(content: Content) -> some View {
        Group {
            if #available(macOS 14.0, *) {
                content.inspector(isPresented: $nativeInspectorPresented) {
                    panel().inspectorColumnWidth(min: 280, ideal: 320, max: 380)
                }
                .onAppear { nativeInspectorPresented = wide && showsInspector }
                .onChange(of: wide) { _, newValue in nativeInspectorPresented = newValue && showsInspector }
                .onChange(of: showsInspector) { _, newValue in nativeInspectorPresented = wide && newValue }
                .onChange(of: nativeInspectorPresented) { _, presented in
                    // Cocoa may report an automatic compact-layout dismissal
                    // after the window has already grown. Reconcile actual
                    // presentation without overwriting the user's preference.
                    let requested = wide && showsInspector
                    if presented != requested { nativeInspectorPresented = requested }
                }
            } else {
                HSplitView {
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if wide && showsInspector {
                        panel().frame(minWidth: 280, idealWidth: 320, maxWidth: 380)
                    }
                }
            }
        }
        .sheet(isPresented: $showsSheet, onDismiss: onSheetDismiss) {
            VStack(spacing: 0) {
                HStack {
                    Text("处理设置").font(.headline)
                    Spacer()
                    Button("完成") { showsSheet = false }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("workspace.inspector.close")
                }.padding(16)
                Divider()
                panel()
            }
            .frame(width: 380, height: 500)
            // Edits apply to the model immediately; it flushes pending saves on quit.
            .visionAllowsAppTermination()
        }
        .onChange(of: wide) { value in
            if value { showsSheet = false }
        }
    }
}

struct WorkspaceCanvas: View, Equatable {
    let url: URL
    var outputSizing: ImageOutputSizing = .scale
    var crop = PhotoCrop()
    var scale = 2
    var canPoint = false
    var onFocus: (CGPoint) -> Void = { _ in }
    var isProcessing: Bool = false
    let onLoadStarted: () -> Void
    /// The moment of a video that is shown, in seconds from its first picture.
    let onTimeChanged: (Double) -> Void
    let onLoadCompleted: (WorkspaceMedia?) -> Void
    @VisionAccessibility private var accessibility
    @State private var media: WorkspaceMedia?

    private var floatsHeader: Bool { accessibility.floatsControlsOnGlass }
    @State private var failure: String?
    @State private var frameCount: Int?
    @State private var revision = 0
    /// Where the timeline stands, and the picture there unless it is the first.
    @State private var time = 0.0
    @State private var still: WorkspaceMedia?

    // Callbacks capture only model, url and ContentView's @State storage, so equal inputs preserve their behavior.
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.outputSizing == rhs.outputSizing && lhs.isProcessing == rhs.isProcessing
            && lhs.crop == rhs.crop && lhs.scale == rhs.scale && lhs.canPoint == rhs.canPoint
    }

    private func showsPlannedCrop(for media: WorkspaceMedia) -> Bool {
        guard !media.isVideo, !isProcessing,
              media.pixelWidth > 0, media.pixelHeight > 0,
              media.image.width > 0, media.image.height > 0 else { return false }
        if case .display(_, .fill) = outputSizing { return true }
        return crop.isActive
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: media?.isVideo == true ? "film" : "photo")
                    .foregroundStyle(.secondary)
                Text(url.lastPathComponent)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1).truncationMode(.middle)
                    .help(url.path)
                    .accessibilityIdentifier("workspace.preview.filename")
                Spacer(minLength: 8)
                if let media {
                    Text(media.dimensions)
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .accessibilityIdentifier("workspace.preview.dimensions")
                    Text(media.isVideo ? "视频静帧" : frameCount.map { "动图 · \($0) 帧" } ?? "适应窗口")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button { revision += 1 } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                    .visionIconButtonStyle()
                    .disabled(media == nil && failure == nil)
                    .accessibilityLabel("重新加载当前素材预览")
                    .accessibilityHint("源文件在其他应用中修改后，读取最新预览；不会改变队列或处理设置。")
                    .help("重新加载当前素材预览")
                    .accessibilityIdentifier("workspace.preview.reload")
            }
            .padding(.horizontal, floatsHeader ? 14 : 20)
            .padding(.vertical, floatsHeader ? 6 : 12)
            .anchorPreference(key: PreviewHeaderBoundsKey.self, value: .bounds) { floatsHeader ? $0 : nil }
            .padding([.horizontal, .top], floatsHeader ? 12 : 0)
            GeometryReader { geometry in
                ZStack {
                    Color(nsColor: .underPageBackgroundColor)
                    if let media {
                        let availableWidth = max(1, geometry.size.width - 40)
                        let availableHeight = max(1, geometry.size.height - 32)
                        let factor = min(availableWidth / CGFloat(media.image.width), availableHeight / CGFloat(media.image.height))
                        let showsCrop = showsPlannedCrop(for: media)
                        PreviewImageSurface(image: still?.image ?? media.image)
                            .frame(width: showsCrop ? CGFloat(media.image.width) * factor : availableWidth,
                                   height: showsCrop ? CGFloat(media.image.height) * factor : availableHeight)
                            .overlay {
                                if showsCrop {
                                    let plan = ImageTargetPlan.plan(sourceWidth: media.pixelWidth, sourceHeight: media.pixelHeight,
                                        sizing: outputSizing, scale: scale, crop: crop)
                                    if !plan.outputLimitExceeded {
                                        PlannedCropOverlay(plan: plan)
                                        if crop.isActive && crop.position == .focus {
                                            PhotoFocusOverlay(crop: crop, canPoint: canPoint, onFocus: onFocus)
                                        }
                                    }
                                }
                            }
                            .accessibilityLabel("\(url.lastPathComponent)，\(media.dimensions)")
                    } else if let failure {
                        ViewThatFits(in: .vertical) {
                            VStack(spacing: 12) {
                                Image(systemName: "photo.badge.exclamationmark").font(.largeTitle)
                                Text("无法预览此素材").font(.headline)
                                Text(failure).font(.caption).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center).lineLimit(3)
                                retryButton(failure: failure)
                            }.padding(24)
                            VStack(spacing: 8) {
                                Label("无法预览此素材", systemImage: "photo.badge.exclamationmark")
                                    .font(.subheadline)
                                Text(failure).font(.caption).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center).lineLimit(2)
                                retryButton(failure: failure)
                            }.padding(12)
                            VStack(spacing: 8) {
                                Label("无法预览此素材", systemImage: "photo.badge.exclamationmark")
                                    .font(.subheadline)
                                retryButton(failure: failure)
                            }.padding(12).help(failure)
                        }
                    } else {
                        ProgressView("正在加载预览…")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            if let duration = media?.duration, duration > 0 { timeline(duration: duration) }
        }
        // The floating glass header sits over the canvas colour rather than
        // on a separate opaque row. A view background stays within the
        // canvas; the ShapeStyle overload would extend into the safe area and
        // widen the preview's frame past compact windows.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.preview")
        // The glass header and the canvas colour behind it are drawn outside
        // the preview's accessibility group: a glass layer inside the group
        // widened its reported frame past the window after a resize.
        .backgroundPreferenceValue(PreviewHeaderBoundsKey.self) { anchor in
            if floatsHeader {
                GeometryReader { proxy in
                    Color(nsColor: .underPageBackgroundColor)
                    if let anchor {
                        let bounds = proxy[anchor]
                        Color.clear
                            .visionFloatingGlass(.capsule, padded: false) { $0 }
                            .frame(width: bounds.width, height: bounds.height)
                            .offset(x: bounds.minX, y: bounds.minY)
                    }
                }
                .accessibilityHidden(true)
            }
        }
        .task(id: revision) {
            failure = nil
            frameCount = nil
            still = nil; time = 0; onTimeChanged(0)
            do {
                let loader = WorkspaceMediaLoader.shared
                let result: WorkspaceMedia
                if revision == 0, let cached = loader.cachedMedia(for: url) {
                    result = cached
                } else {
                    onLoadStarted()
                    media = nil
                    result = try await loader.load(url, retry: revision > 0)
                }
                try Task.checkCancellation()
                media = result
                onLoadCompleted(result)
                if !result.isVideo, AnimatedImage.fileExtensions.contains(url.pathExtension.lowercased()) {
                    let animation = await WorkspaceImageMetadata.shared.animation(for: url, revision: result.sourceRevision)
                    try Task.checkCancellation()
                    frameCount = animation?.frameCount
                }
            } catch is CancellationError { }
            catch {
                if !Task.isCancelled { failure = error.localizedDescription; onLoadCompleted(nil) }
            }
        }
        .task(id: time) { await showPicture(at: time) }
        .onDisappear { media = nil; still = nil }
    }

    private func timeline(duration: Double) -> some View {
        HStack(spacing: 10) {
            Text(VideoRange.display(time))
            Slider(value: $time, in: 0...duration)
                .accessibilityLabel("视频时间轴")
                .accessibilityValue("\(VideoRange.display(time))，全长 \(VideoRange.display(duration))")
                .accessibilityIdentifier("workspace.preview.timeline")
            Text(VideoRange.display(duration)).foregroundStyle(.secondary)
        }
        .font(.caption.monospacedDigit())
        .help("拖动查看视频的其他画面，用来确定处理范围和试做的位置")
        .padding(.horizontal, 20).padding(.vertical, 8)
    }

    private func showPicture(at time: Double) async {
        guard let media, let duration = media.duration else { return }
        onTimeChanged(time)
        guard time > 0 else { still = nil; return }
        // Dragging passes many moments; load only where it rests.
        try? await Task.sleep(for: .milliseconds(60))
        guard !Task.isCancelled,
              let picture = try? await WorkspaceMediaLoader.shared.still(url, of: media, at: min(time, duration - 0.05)),
              !Task.isCancelled else { return }
        still = picture
        onTimeChanged(picture.time)
    }

    private func retryButton(failure: String) -> some View {
        Button("重新加载") { revision += 1 }
            .accessibilityHint("\(failure) 修复或重新连接源文件后，可以再次加载；素材仍在队列中。")
            .accessibilityIdentifier("workspace.preview.retry")
    }
}

struct WorkspaceThumbnail: View, Equatable {
    let url: URL
    let revision: UInt64
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.revision == rhs.revision
    }
    private struct Request: Hashable { let url: URL; let revision: UInt64 }
    @State private var media: WorkspaceMedia?
    var body: some View {
        Group {
            if let media {
                PreviewImageSurface(image: media.image)
            } else {
                Image(systemName: "doc.richtext").foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 36)
        .background(Color(nsColor: .underPageBackgroundColor), in: RoundedRectangle(cornerRadius: 4))
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
        .task(id: Request(url: url, revision: revision)) {
            let loader = WorkspaceMediaLoader.shared
            if let cached = loader.cachedMedia(for: url, maximumPixel: 256) {
                media = cached
            } else {
                media = nil
                if let result = try? await loader.load(url, maximumPixel: 256), !Task.isCancelled { media = result }
            }
        }
        .onDisappear { media = nil }
    }
}

struct WorkspaceQueue: View {
    @ObservedObject var model: AppModel
    let fullscreen: ComparisonFullscreenController
    let previewRevision: UInt64
    var maximumHeight: CGFloat = 300
    @VisionAccessibility private var accessibility
    @State private var expanded = true
    @State private var preferredHeight: CGFloat = 180
    @State private var dragOrigin: CGFloat?

    private var upperBound: CGFloat { max(100, min(300, maximumHeight.rounded(.down))) }
    private var height: CGFloat { min(preferredHeight, upperBound) }

    private func resize(to proposedHeight: CGFloat) {
        preferredHeight = min(upperBound, max(100, proposedHeight))
    }

    var body: some View {
        VStack(spacing: 0) {
            if expanded {
                // On glass systems the canvas colour already marks the edge;
                // only the grabber remains, as with native split views.
                Rectangle().fill(accessibility.floatsControlsOnGlass
                        ? Color.clear
                        : Color(nsColor: .separatorColor).opacity(accessibility.emphasizesBoundaries ? 1 : 0.5))
                    .frame(height: 8)
                    .overlay {
                        Capsule().fill(accessibility.emphasizesBoundaries ? Color.primary : Color.secondary)
                            .frame(width: 28, height: accessibility.emphasizesBoundaries ? 3 : 2)
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 3)
                        .onChanged { value in
                            if dragOrigin == nil { dragOrigin = height }
                            resize(to: (dragOrigin ?? height) - value.translation.height)
                        }
                        .onEnded { _ in dragOrigin = nil })
                    .focusable()
                    .onMoveCommand { direction in
                        if direction == .up { resize(to: height + 20) }
                        if direction == .down { resize(to: height - 20) }
                    }
                    .help("拖动调整高度，或聚焦后使用上下方向键")
                    .accessibilityLabel("队列高度")
                    .accessibilityValue("\(Int(height))")
                    .accessibilityHint("上下方向键每次调整 20 点；当前可用范围 100 到 \(Int(upperBound)) 点。收起处理详情可获得更多空间。")
                    .accessibilityIdentifier("workspace.queue.resize")
                    .accessibilityAdjustableAction { direction in
                        resize(to: height + (direction == .increment ? 20 : -20))
                    }
            } else { Divider() }
            if model.mode.expectsImages {
                Picker("浏览内容", selection: $model.showsImageResults) {
                    Text("队列").tag(false)
                    Text("结果（\(model.imageResults.count)）").tag(true)
                }.pickerStyle(.segmented).padding(.horizontal, 16).padding(.top, 6)
                    .accessibilityIdentifier("workspace.queueResultsToggle")
            }
            if model.mode.expectsImages && model.showsImageResults {
                HStack {
                    Text("结果（\(model.imageResults.count)）")
                        .accessibilityIdentifier("result.count")
                    Spacer()
                    Button("清除结果列表", action: model.clearImageResults)
                        .accessibilityIdentifier("result.clear")
                }.font(.caption).padding(.horizontal, 16).padding(.vertical, 8)
                List(selection: Binding<UUID?>(get: { model.selectedImageResultID }, set: model.selectImageResult)) {
                    ForEach(model.imageResults) { result in
                        WorkspaceResultRow(result: result, model: model, fullscreen: fullscreen)
                            .equatable()
                            .tag(result.id)
                    }
                }.listStyle(.inset).frame(height: max(60, height - 72))
                    .accessibilityIdentifier("result.list")
            } else {
                HStack(spacing: 8) {
                    Button { expanded.toggle() } label: {
                        Label("素材队列", systemImage: expanded ? "chevron.down" : "chevron.right")
                    }
                    .visionIconButtonStyle()
                    .accessibilityValue(expanded ? "已展开" : "已折叠")
                    .help(expanded ? "折叠素材队列，扩大预览空间" : "展开素材队列")
                    .accessibilityIdentifier("workspace.queue.toggle")
                    Text("\(model.selectedFiles.count) 个文件").foregroundStyle(.secondary)
                        .accessibilityIdentifier("workspace.queue.count")
                    Spacer()
                    QueueSelectionMenu(model: model)
                    Button("清空", action: model.clearFiles)
                        .visionIconButtonStyle()
                        .disabled(model.isProcessing || model.isScanningFiles || model.isTaskConfigurationFrozen)
                        .accessibilityLabel("清空任务列表")
                        .accessibilityIdentifier("queue.clear")
                }.font(.caption.weight(.medium)).padding(.horizontal, 16).padding(.vertical, 10)
                if expanded && !model.selectedFiles.isEmpty {
                    let failed = Set(model.failedItems.map(\.input))
                    List(selection: Binding(get: { model.queueSelection }, set: model.selectQueueItems)) {
                        ForEach(model.selectedFiles, id: \.self) { url in
                            let canEdit = model.canEditQueueItem(url)
                            WorkspaceQueueRow(
                                url: url,
                                previewRevision: url == model.browsingURL ? previewRevision : 0,
                                canEdit: canEdit,
                                isStarted: model.startedInputs.contains(url.standardizedFileURL),
                                isFailed: failed.contains(url),
                                presetName: model.queuePresetLocks[url]?.name,
                                range: model.options.videoRange(for: url),
                                owner: model
                            )
                            .equatable()
                            .tag(url)
                            .moveDisabled(!canEdit)
                        }
                        .onMove(perform: model.moveQueueItems)
                    }
                    .listStyle(.inset)
                    // One content background under the floating glass controls.
                    .scrollContentBackground(accessibility.floatsControlsOnGlass ? .hidden : .automatic)
                    .frame(height: max(60, height - 42))
                    .onDeleteCommand {
                        if model.canEditQueueSelection { model.removeQueueItems(model.selectedQueueItems) }
                    }
                    .accessibilityHint("按住 ⌘ 或 ⇧ 多选，用批量操作菜单锁定预设、重置或移除")
                    .accessibilityIdentifier("queue.list")
                }
            }
        }
    }
}

/// A result is immutable for the lifetime of its identifier.
private struct WorkspaceResultRow: View, Equatable {
    let result: ImageResult
    let model: AppModel
    let fullscreen: ComparisonFullscreenController

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.result.id == rhs.result.id && lhs.model === rhs.model && lhs.fullscreen === rhs.fullscreen
    }

    var body: some View {
        HStack {
            Text(result.input.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Spacer()
            Text("\(result.dimensions) · \(result.output.pathExtension.uppercased())")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("result.item.\(result.input.lastPathComponent)")
        .contextMenu {
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([result.output]) }
            Button("拷贝") { model.copyFiles([result.output]) }
            ResultWallpaperMenu(result: result, model: model, fullscreen: fullscreen)
            Button("从列表移除") { model.removeImageResult(result.id) }
        }
        .onDrag { model.itemProvider(for: result.output) }
    }
}

/// The queue observes the coordinator, but a row only depends on these inputs.
/// Advice, progress, and canvas loading updates must not rebuild every filename,
/// path, thumbnail and accessibility subtree in a long native List.
private struct WorkspaceQueueRow: View, Equatable {
    let url: URL
    let previewRevision: UInt64
    let canEdit: Bool
    let isStarted: Bool
    let isFailed: Bool
    let presetName: String?
    let range: VideoRange?
    let owner: AppModel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.url == rhs.url && lhs.previewRevision == rhs.previewRevision &&
            lhs.canEdit == rhs.canEdit && lhs.isStarted == rhs.isStarted && lhs.isFailed == rhs.isFailed &&
            lhs.presetName == rhs.presetName && lhs.range == rhs.range && lhs.owner === rhs.owner
    }

    var body: some View {
        HStack(spacing: 10) {
            WorkspaceThumbnail(url: url, revision: previewRevision).equatable()
            VStack(alignment: .leading, spacing: 3) {
                Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Text(url.deletingLastPathComponent().path)
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                if let range {
                    Text("只处理 \(range.displayString())")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .help(url.path)
            Spacer(minLength: 4)
            if let presetName {
                Label(presetName, systemImage: "lock.fill")
                    .font(.caption).lineLimit(1).frame(maxWidth: 150, alignment: .trailing)
                    .help("已锁定预设“\(presetName)”")
                    .accessibilityLabel("已锁定预设，\(presetName)")
                    .accessibilityIdentifier("queue.lockedPreset")
            }
            if isStarted { Text("处理中").font(.caption2).foregroundStyle(.secondary) }
            if isFailed { Label("失败", systemImage: "exclamationmark.circle").font(.caption2).foregroundStyle(.orange) }
            Button { owner.remove(url) } label: { Image(systemName: "xmark") }
                .visionIconButtonStyle()
                .help("从队列移除")
                .disabled(!canEdit)
                .accessibilityLabel("移除 \(url.lastPathComponent)")
        }
        .contextMenu {
            // Evaluated when the menu opens, so the position is current.
            Button("移到最前") { owner.moveQueueItem(url, .first) }.disabled(!owner.canMoveQueueItem(url, .first))
            Button("上移") { owner.moveQueueItem(url, .up) }.disabled(!owner.canMoveQueueItem(url, .up))
            Button("下移") { owner.moveQueueItem(url, .down) }.disabled(!owner.canMoveQueueItem(url, .down))
            Button("移到最后") { owner.moveQueueItem(url, .last) }.disabled(!owner.canMoveQueueItem(url, .last))
            Divider()
            Button("从队列移除") { owner.remove(url) }.disabled(!canEdit)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.queue.item.\(url.lastPathComponent)")
    }
}

private struct PreviewHeaderBoundsKey: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private struct PlannedCropOverlay: View {
    let plan: ImageTargetPlan

    var body: some View {
        GeometryReader { proxy in
            let region = plan.normalizedSourceRegion
            let rect = CGRect(x: region.minX * proxy.size.width, y: region.minY * proxy.size.height,
                              width: region.width * proxy.size.width, height: region.height * proxy.size.height)
            Path { path in
                path.addRect(CGRect(origin: .zero, size: proxy.size))
                path.addRect(rect)
            }
            .fill(.black.opacity(0.45), style: FillStyle(eoFill: true))
            Path { $0.addRect(rect) }.stroke(.white, style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
            Text("保留区域 · 输出 \(plan.pixelSizeText)")
                .font(.caption).foregroundStyle(.white)
                .padding(6).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                .frame(maxWidth: max(1, rect.width - 12), alignment: .leading)
                .offset(x: rect.minX + 6, y: rect.minY + 6)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("保留区域，输出 \(plan.pixelSizeText)")
        .accessibilityIdentifier("workspace.preview.plannedCrop")
    }
}
