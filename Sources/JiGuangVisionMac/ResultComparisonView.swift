import AppKit
import JiGuangVisionCore
import SwiftUI

struct ResultComparisonView: View {
    let result: ImageResult
    let model: AppModel
    @ObservedObject var fullscreen: ComparisonFullscreenController
    @ObservedObject private var session: ComparisonReviewSession
    @VisionAccessibility private var accessibility
    @Environment(\.displayScale) private var backingScale
    @State private var dragOrigin: CGSize?
    @State private var movesDivider = false
    @State private var pinchScale: CGFloat = 1
    @State private var canvasHasFocus = false
    @State private var outputExists = true

    init(result: ImageResult, model: AppModel, fullscreen: ComparisonFullscreenController) {
        self.result = result
        self.model = model
        self.fullscreen = fullscreen
        _session = ObservedObject(wrappedValue: fullscreen.review)
    }

    private var state: ComparisonReviewState { session.state }
    private var mode: ComparisonReviewState.Mode { state.mode }
    private var candidates: [ImageResult] {
        guard mode == .grid && state.sameInputOnly else { return model.imageResults }
        return model.imageResults.filter { $0.input.standardizedFileURL == result.input.standardizedFileURL }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(result.title).font(.caption.monospacedDigit()).lineLimit(1)
                Spacer()
                ResultWallpaperMenu(result: result, model: model, fullscreen: fullscreen)
                Button(fullscreen.isComparingFullscreen ? "退出全屏对比" : "全屏", action: fullscreen.toggle)
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                    .disabled(fullscreen.isTransitioning)
                    .accessibilityIdentifier("result.compare.fullscreen")
            }.padding(10)
            HStack {
                Picker("对比模式", selection: $session.state.mode) {
                    ForEach(ComparisonReviewState.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 310)
                    .accessibilityLabel("对比模式")
                    .accessibilityIdentifier("result.compare.mode")
                if mode == .grid {
                    Toggle("同图多模型", isOn: $session.state.sameInputOnly)
                        .toggleStyle(.checkbox).fixedSize()
                        .help("只显示同一原图在本次打开应用后生成的结果")
                        .accessibilityIdentifier("result.compare.sameInput")
                }
                Spacer(minLength: 2)
            }.padding(.horizontal, 10)
            GeometryReader { proxy in
                let size = CGSize(width: max(1, proxy.size.width), height: max(1, proxy.size.height - 34))
                VStack(spacing: 6) {
                    zoomControls(size)
                    comparison(size: size)
                        .background(keyboard(size))
                        .overlay {
                            if canvasHasFocus && accessibility.emphasizesBoundaries {
                                Rectangle().strokeBorder(Color.primary, lineWidth: 2)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { if mode == .toggle { session.state.showsOriginal.toggle() } }
                        .gesture(drag(canvas: size))
                        .simultaneousGesture(MagnificationGesture().onChanged { value in
                            magnify(value / pinchScale, canvas: size)
                            pinchScale = value
                        }.onEnded { _ in pinchScale = 1 })
                        .accessibilityZoomAction { action in
                            switch action.direction {
                            case .zoomIn: magnify(1.5, canvas: size)
                            case .zoomOut: magnify(1 / 1.5, canvas: size)
                            @unknown default: break
                            }
                        }
                        .accessibilityHint("按住空格查看原图，方向键切换结果，按住换挡键加方向键平移")
                        .onChange(of: size) { move(to: state.pan, canvas: $0) }
                        .onChange(of: backingScale) { _ in move(to: state.pan, canvas: size) }
                        .onChange(of: state.sameInputOnly) { _ in move(to: state.pan, canvas: size) }
                        .onAppear { move(to: state.pan, canvas: size) }
                }
            }
        }
        .background(Color(nsColor: .underPageBackgroundColor))
        .transaction { if accessibility.reduceMotion { $0.animation = nil } }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("result.compare")
        .task(id: result.id) { refreshOutputExists() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshOutputExists()
        }
    }

    private func refreshOutputExists() {
        outputExists = FileManager.default.fileExists(atPath: result.output.path)
    }

    private func zoomControls(_ size: CGSize) -> some View {
        HStack(spacing: 9) {
            Button { magnify(1 / 1.5, canvas: size) } label: { Image(systemName: "minus.magnifyingglass") }
                .accessibilityLabel("缩小")
            Button { magnify(1.5, canvas: size) } label: { Image(systemName: "plus.magnifyingglass") }
                .accessibilityLabel("放大")
            Button("适应窗口") { session.state.fit() }
                .accessibilityIdentifier("result.compare.fit")
            ForEach([1, 2, 4], id: \.self) { factor in
                Button("\(factor * 100)%") {
                    session.state.actualPixels(factor)
                    move(to: state.pan, canvas: size)
                }
                .fontWeight(state.pixelMultiplier == CGFloat(factor) ? .bold : .regular)
                .accessibilityLabel(factor == 1 ? "实际像素（1:1）" : "像素放大 \(factor) 倍")
                .accessibilityIdentifier(factor == 1 ? "result.compare.actualPixels" : "result.compare.zoom\(factor)")
            }
            Spacer(minLength: 0)
            if fullscreen.isComparingFullscreen {
                Text("按住空格看原图 · 方向键切换 · ⇧ 方向键平移")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Button { navigate(next: false, viaKeyboard: false) } label: { Image(systemName: "chevron.left") }
                .accessibilityLabel("上一张结果")
                .disabled(candidates.count < 2)
            Button { navigate(next: true, viaKeyboard: false) } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel("下一张结果")
                .disabled(candidates.count < 2)
        }
        .buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 28)
        .help("点击画布后按住空格看原图，用方向键切换结果，按住 ⇧ 和方向键平移")
    }

    @ViewBuilder private func comparison(size: CGSize) -> some View {
        if mode == .grid {
            grid(size)
        } else if !outputExists {
            VStack(spacing: 12) {
                Text("结果文件已不存在")
                Button("从列表移除") { model.removeImageResult(result.id) }
            }.frame(width: size.width, height: size.height)
        } else {
            ZStack(alignment: .topLeading) {
                if mode == .sideBySide {
                    HStack(spacing: 1) {
                        pane(result, original: true, size: state.paneSize(in: size))
                        pane(result, original: false, size: state.paneSize(in: size))
                    }
                } else if mode == .toggle {
                    pane(result, original: state.showsOriginal, size: size)
                        .accessibilityAction(named: Text(state.showsOriginal ? "显示结果" : "显示原图")) {
                            session.state.showsOriginal.toggle()
                        }
                } else {
                    slider(size)
                }
            }.frame(width: size.width, height: size.height).clipped()
        }
    }

    private func slider(_ size: CGSize) -> some View {
        let split = state.holdingOriginal ? 1 : state.split
        return ZStack(alignment: .topLeading) {
            // Disjoint clips keep transparent results independent of the source.
            HStack(spacing: 0) {
                image(result, original: true, size: size)
                    .frame(width: size.width * split, alignment: .leading).clipped()
                image(result, original: false, size: size)
                    .frame(width: size.width * (1 - split), alignment: .trailing).clipped()
            }
            HStack {
                comparisonLabel(original: true)
                Spacer()
                if !state.holdingOriginal { comparisonLabel(original: false) }
            }.frame(width: size.width)
            if !state.holdingOriginal {
                Rectangle().fill(accessibility.emphasizesBoundaries ? Color.primary : Color.accentColor)
                    .frame(width: accessibility.emphasizesBoundaries ? 3 : 2, height: size.height)
                    .overlay {
                        Image(systemName: "arrow.left.and.right")
                            .padding(8).background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                    }
                    .position(x: size.width * split, y: size.height / 2)
                    .accessibilityRepresentation {
                        Slider(value: $session.state.split, in: 0...1, step: 0.01) { Text("原图与结果分隔线") }
                    }
            }
        }
    }

    private func gridCells(_ items: [ImageResult]) -> [ComparisonReviewState.Cell] {
        let index = items.firstIndex { $0.id == result.id } ?? 0
        return ComparisonReviewState.cells(count: items.count, selected: index) { a, b in
            items[a].input.standardizedFileURL == items[b].input.standardizedFileURL &&
                items[a].sourceRegion == items[b].sourceRegion
        }
    }

    private func grid(_ size: CGSize) -> some View {
        let items = candidates
        let cells = gridCells(items)
        let paneSize = state.paneSize(in: size)
        return VStack(spacing: 1) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 1) {
                    ForEach(0..<2, id: \.self) { column in
                        let index = row * 2 + column
                        if cells.indices.contains(index) {
                            let cell = cells[index]
                            pane(items[cell.index], original: cell.original, size: paneSize)
                                .accessibilityIdentifier("result.compare.grid.\(index)")
                        } else {
                            Text(state.sameInputOnly ? "用其他模型重跑同一原图" : "处理更多图片后在此对比")
                                .font(.caption).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(width: paneSize.width, height: paneSize.height)
                                .background(Color(nsColor: .underPageBackgroundColor))
                        }
                    }
                }
            }
        }
        .frame(width: size.width, height: size.height).clipped()
        .background(Color(nsColor: .separatorColor))
    }

    private func pane(_ item: ImageResult, original: Bool, size: CGSize) -> some View {
        let showingSource = original || state.holdingOriginal
        let name = showingSource ? item.input.lastPathComponent : item.reviewLabel
        let label = (showingSource ? "原图" : "结果") + (mode == .grid ? " · \(name)" : "")
        return ZStack(alignment: .topLeading) {
            if !original {
                image(item, original: false, size: size, overviewOnly: showingSource)
                    .opacity(showingSource ? 0 : 1)
            }
            // Keep a bounded source overview for instant press-and-hold. The
            // full image is requested only while the original is visible.
            image(item, original: true, size: size, overviewOnly: !showingSource)
                .opacity(showingSource ? 1 : 0)
            comparisonLabel(original: showingSource, title: label)
        }
        .frame(width: size.width, height: size.height).clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .help(showingSource ? item.input.path : item.output.path)
    }

    private func image(_ item: ImageResult, original: Bool, size: CGSize, overviewOnly: Bool = false) -> some View {
        let reference = item.outputSize ?? item.sourceSize ?? ComparisonPixelSize(width: 1, height: 1)
        let viewport = state.viewport(for: reference, pane: size, backing: backingScale)
        let region = original ? item.sourceRegion : CGRect(x: 0, y: 0, width: 1, height: 1)
        let dimension = ComparisonResolution.targetPixelDimension(
            viewSize: CGSize(width: max(1, size.width - 2 * state.padding), height: max(1, size.height - 2 * state.padding)),
            backingScale: backingScale, zoom: viewport.zoom, imageSize: reference)
        let sourceDimension = original ? min(32768, Int(ceil(Double(dimension) / max(0.0001, min(region.width, region.height))))) : dimension
        let url = original ? item.input : item.output
        return ComparisonImagePane(url: url, region: region, dimension: overviewOnly ? min(1024, sourceDimension) : sourceDimension,
                                   viewport: viewport, reference: reference, backingScale: backingScale)
            .frame(width: size.width, height: size.height)
            .id(url)
    }

    private func comparisonLabel(original: Bool, title: String? = nil) -> some View {
        Text(title ?? (original ? "原图" : "结果")).font(.caption).lineLimit(1).truncationMode(.middle).padding(5)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 5)).padding(5)
            .allowsHitTesting(false)
            .accessibilityLabel(title ?? (original ? "原图" : "结果"))
            .accessibilityIdentifier(original ? "result.compare.originalLabel" : "result.compare.resultLabel")
    }

    private func magnify(_ value: CGFloat, canvas: CGSize) {
        session.state.magnify(by: value)
        move(to: state.pan, canvas: canvas)
    }

    private func move(to offset: CGSize, canvas: CGSize) {
        let sizes: [ComparisonPixelSize]
        if mode == .grid {
            let items = candidates
            sizes = gridCells(items).compactMap { items[$0.index].outputSize ?? items[$0.index].sourceSize }
        } else {
            sizes = [result.outputSize ?? result.sourceSize].compactMap { $0 }
        }
        let pane = state.paneSize(in: canvas)
        session.state.move(to: offset, images: sizes, pane: pane, backing: backingScale)
    }

    private func drag(canvas: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2).onChanged { value in
            if dragOrigin == nil {
                dragOrigin = state.pan
                movesDivider = mode == .slider && !state.holdingOriginal &&
                    (state.pixelMultiplier == nil && state.relativeZoom <= 1 || abs(value.startLocation.x - canvas.width * state.split) <= 22)
            }
            if movesDivider { session.state.split = min(1, max(0, value.location.x / canvas.width)) }
            else {
                move(to: CGSize(width: (dragOrigin?.width ?? 0) + value.translation.width,
                                height: (dragOrigin?.height ?? 0) + value.translation.height), canvas: canvas)
            }
        }.onEnded { _ in dragOrigin = nil }
    }

    private func navigate(next: Bool, viaKeyboard: Bool) {
        let items = candidates
        guard let index = items.firstIndex(where: { $0.id == result.id }),
              let target = ComparisonReviewState.neighbor(index, count: items.count, next: next) else { return }
        session.refocus = viaKeyboard
        model.selectImageResult(items[target].id)
    }

    private func keyboard(_ canvas: CGSize) -> some View {
        ComparisonKeyboardSurface(fullscreen: fullscreen.isComparingFullscreen, session: session, onFocusChange: {
            canvasHasFocus = $0
            if !$0 && !session.refocus && state.holdingOriginal { session.state.releaseKeys() }
        }) { event in
            let modifiers = event.modifierFlags
            var updated = state
            let action = updated.key(code: event.keyCode, down: event.type == .keyDown,
                shift: modifiers.contains(.shift), modified: !modifiers.intersection([.command, .control, .option]).isEmpty,
                repeated: event.type == .keyDown && event.isARepeat, canNavigate: candidates.count > 1)
            if updated != state { session.state = updated }
            switch action {
            case .pass: return false
            case .consume: break
            case .previous: navigate(next: false, viaKeyboard: true)
            case .next: navigate(next: true, viaKeyboard: true)
            case .pan(let delta):
                move(to: CGSize(width: state.pan.width + delta.width, height: state.pan.height + delta.height), canvas: canvas)
            }
            return true
        }
    }
}

private struct ComparisonImagePane: View {
    let url: URL
    let region: CGRect
    let dimension: Int
    let viewport: ComparisonViewport
    let reference: ComparisonPixelSize
    let backingScale: CGFloat
    @State private var raster: ComparisonRaster?
    @State private var overview: ComparisonRaster?
    @State private var failed = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(nsColor: .underPageBackgroundColor)
            if let raster = (dimension <= 4096 ? overview ?? raster : raster)?.cropped(to: region),
               let crop = viewport.crop(imageSize: reference,
                   rasterSize: ComparisonPixelSize(width: raster.image.width, height: raster.image.height)),
               let image = raster.image.cropping(to: crop.pixels) {
                let sharp = crop.frame.width * backingScale >= CGFloat(image.width) - 0.001
                Image(decorative: image, scale: 1)
                    .interpolation(sharp ? .none : .high).resizable()
                    .frame(width: crop.frame.width, height: crop.frame.height)
                    .background {
                        if PreviewImageSurface.hasAlpha(image) { PreviewTransparencyGrid().clipped() }
                    }
                    .position(x: (crop.frame.minX * backingScale).rounded() / backingScale + crop.frame.width / 2,
                              y: (crop.frame.minY * backingScale).rounded() / backingScale + crop.frame.height / 2)
                    .transaction { $0.animation = nil }
            } else if failed {
                Text("图片不可访问，请检查文件位置或访问权限").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.clipped()
        .task(id: dimension) {
            if dimension <= 4096 { raster = overview }
            if overview == nil {
                let loaded = await ComparisonImagePipeline.shared.raster(at: url, maximumPixelDimension: min(dimension, 4096))
                guard !Task.isCancelled else { return }
                overview = loaded; raster = loaded; failed = loaded == nil
            }
            if dimension > (raster.map { max($0.image.width, $0.image.height) } ?? 0) {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            let loaded = await ComparisonImagePipeline.shared.raster(at: url, maximumPixelDimension: dimension)
            guard !Task.isCancelled else { return }
            raster = loaded; failed = loaded == nil
            if dimension <= 4096 { overview = loaded }
        }
        .onDisappear { raster = nil; overview = nil }
    }
}

/// Only the focused canvas or its fullscreen presentation consumes review
/// keys. Never intercept typing in a field editor or an attached sheet.
private struct ComparisonKeyboardSurface: NSViewRepresentable {
    let fullscreen: Bool
    let session: ComparisonReviewSession
    let onFocusChange: (Bool) -> Void
    let onKey: (NSEvent) -> Bool
    func makeNSView(context: Context) -> KeyView { KeyView(surface: self) }
    func updateNSView(_ view: KeyView, context: Context) {
        view.fullscreen = fullscreen
        view.onFocusChange = onFocusChange
        view.onKey = onKey
    }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.removeMonitor() }

    final class KeyView: NSView {
        var onFocusChange: (Bool) -> Void
        var onKey: (NSEvent) -> Bool
        var monitor: Any?
        var fullscreen: Bool
        let session: ComparisonReviewSession
        init(surface: ComparisonKeyboardSurface) {
            fullscreen = surface.fullscreen
            session = surface.session
            onFocusChange = surface.onFocusChange
            onKey = surface.onKey
            super.init(frame: .zero)
            focusRingType = .exterior
        }
        required init?(coder: NSCoder) { nil }
        override var acceptsFirstResponder: Bool { true }
        override var canBecomeKeyView: Bool { true }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() { NSBezierPath(rect: bounds).fill() }

        override func becomeFirstResponder() -> Bool {
            guard super.becomeFirstResponder() else { return false }
            noteFocusRingMaskChanged()
            onFocusChange(true)
            return true
        }

        override func resignFirstResponder() -> Bool {
            guard super.resignFirstResponder() else { return false }
            noteFocusRingMaskChanged()
            onFocusChange(false)
            return true
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            if session.refocus {
                DispatchQueue.main.async { [weak self] in
                    guard let self, let window = self.window, window.isKeyWindow, window.attachedSheet == nil,
                          self.session.refocus else { return }
                    self.session.refocus = false
                    window.makeFirstResponder(self)
                }
            }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown, .keyUp]) { [weak self] event in
                guard let self, let window = self.window, window.isKeyWindow, window.attachedSheet == nil,
                      event.window === window else { return event }
                if event.type == .leftMouseDown {
                    let point = self.convert(event.locationInWindow, from: nil)
                    if self.bounds.contains(point) { window.makeFirstResponder(self) }
                    else if window.firstResponder === self { window.makeFirstResponder(nil) }
                } else if !(window.firstResponder is NSTextView),
                          self.fullscreen || window.firstResponder === self,
                          self.onKey(event) { return nil }
                return event
            }
        }
        func removeMonitor() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
