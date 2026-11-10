import AppKit
import JiGuangVisionCore
import SwiftUI

struct ResultComparisonView: View {
    let result: ImageResult
    let model: AppModel
    @ObservedObject var fullscreen: ComparisonFullscreenController
    @VisionAccessibility private var accessibility
    @Environment(\.displayScale) private var backingScale
    @State private var mode = ComparisonMode.slider
    @State private var usesActualPixels = false
    @State private var zoom: CGFloat = 1
    @State private var pan = CGSize.zero
    @State private var split = 0.5
    @State private var showsOriginal = false
    @State private var dragOrigin: CGSize?
    @State private var movesDivider = false
    @State private var pinchOrigin: CGFloat?
    @State private var canvasHasFocus = false
    @State private var outputExists = true

    private enum ComparisonMode: String, CaseIterable {
        case toggle = "点击切换", sideBySide = "左右并排", slider = "滑块"
    }
    private var imageSize: ComparisonPixelSize { result.outputSize ?? ComparisonPixelSize(width: 1, height: 1) }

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
                Picker("对比模式", selection: $mode) {
                    ForEach(ComparisonMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented).frame(maxWidth: 300)
                    .accessibilityIdentifier("result.compare.mode")
                Spacer(minLength: 4)
            }.padding(.horizontal, 10)
            GeometryReader { proxy in
                VStack(spacing: 6) {
                    HStack(spacing: 10) {
                        Button { setZoom(zoom / 1.5, canvas: canvasSize(proxy.size)) } label: { Image(systemName: "minus.magnifyingglass") }
                            .accessibilityLabel("缩小")
                        Button { setZoom(zoom * 1.5, canvas: canvasSize(proxy.size)) } label: { Image(systemName: "plus.magnifyingglass") }
                            .accessibilityLabel("放大")
                        Button("适应窗口") { usesActualPixels = false; zoom = 1; pan = .zero }
                        Button("1:1") {
                            setZoom(actualZoom(canvasSize(proxy.size)), canvas: canvasSize(proxy.size))
                            usesActualPixels = true
                        }
                            .accessibilityLabel("实际像素（1:1）")
                            .accessibilityIdentifier("result.compare.actualPixels")
                        Text("\(Int((zoom * 100).rounded()))%\(showsOriginal && mode == .toggle ? " · 原图" : "")")
                            .font(.caption.monospacedDigit())
                            .accessibilityLabel("缩放 \(Int((zoom * 100).rounded()))%")
                        Spacer()
                    }.buttonStyle(.borderless).padding(.horizontal, 10).frame(height: 28)
                    let size = canvasSize(proxy.size)
                    comparison(size: size)
                        .background(ComparisonKeyboardSurface(onFocusChange: { canvasHasFocus = $0 }) { event in
                            handleKey(event, canvas: size)
                        })
                        .overlay {
                            if canvasHasFocus && accessibility.emphasizesBoundaries {
                                Rectangle().strokeBorder(Color.primary, lineWidth: 2)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                                    .transaction { $0.animation = nil }
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { if mode == .toggle { showsOriginal.toggle() } }
                        .gesture(drag(canvas: size))
                        .simultaneousGesture(MagnificationGesture().onChanged { value in
                            if pinchOrigin == nil { pinchOrigin = zoom }
                            setZoom((pinchOrigin ?? zoom) * value, canvas: size)
                        }.onEnded { _ in pinchOrigin = nil })
                        .accessibilityZoomAction { action in
                            switch action.direction {
                            case .zoomIn: setZoom(zoom * 1.5, canvas: size)
                            case .zoomOut: setZoom(zoom / 1.5, canvas: size)
                            @unknown default: break
                            }
                        }
                        .onChange(of: size) { updateViewport($0) }
                        .onChange(of: backingScale) { _ in updateViewport(size) }
                        .onChange(of: mode) { _ in usesActualPixels = false; pan = .zero; zoom = 1 }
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

    private func canvasSize(_ size: CGSize) -> CGSize {
        CGSize(width: max(1, size.width), height: max(1, size.height - 34))
    }

    @ViewBuilder private func comparison(size: CGSize) -> some View {
        if !outputExists {
            VStack(spacing: 12) {
                Text("结果文件已不存在")
                Button("从列表移除") { model.removeImageResult(result.id) }
            }.frame(width: size.width, height: size.height)
        } else {
            ZStack(alignment: .topLeading) {
                if mode == .sideBySide {
                    HStack(spacing: 1) {
                        pane(original: true, size: CGSize(width: (size.width - 1) / 2, height: size.height))
                        pane(original: false, size: CGSize(width: (size.width - 1) / 2, height: size.height))
                    }
                } else if mode == .toggle {
                    pane(original: showsOriginal, size: size)
                        .accessibilityAction(named: Text(showsOriginal ? "显示结果" : "显示原图")) {
                            showsOriginal.toggle()
                        }
                } else {
                    // Disjoint clips prevent transparent results showing the source beneath them.
                    HStack(spacing: 0) {
                        pane(original: true, size: size)
                            .frame(width: size.width * split, alignment: .leading).clipped()
                        pane(original: false, size: size)
                            .frame(width: size.width * (1 - split), alignment: .trailing).clipped()
                    }
                    // Labels stay at the canvas corners, outside the sliding
                    // pane clips. Draw the divider last so its handle stays visible.
                    HStack {
                        comparisonLabel(original: true)
                        Spacer()
                        comparisonLabel(original: false)
                    }.frame(width: size.width)
                    Rectangle().fill(accessibility.emphasizesBoundaries ? Color.primary : Color.accentColor)
                        .frame(width: accessibility.emphasizesBoundaries ? 3 : 2, height: size.height)
                        .overlay {
                            Image(systemName: "arrow.left.and.right")
                                .padding(8)
                                .background(Color(nsColor: .windowBackgroundColor), in: Capsule())
                        }
                        .position(x: size.width * split, y: size.height / 2)
                        .accessibilityRepresentation {
                            Slider(value: $split, in: 0...1, step: 0.01) { Text("原图与结果分隔线") }
                        }
                }
            }.frame(width: size.width, height: size.height).clipped()
        }
    }

    private func pane(original: Bool, size: CGSize) -> some View {
        let region = original ? result.sourceRegion : CGRect(x: 0, y: 0, width: 1, height: 1)
        let dimension = ComparisonResolution.targetPixelDimension(
            viewSize: CGSize(width: max(1, size.width - 36), height: max(1, size.height - 36)),
            backingScale: backingScale, zoom: zoom, imageSize: imageSize)
        // A cropped source needs enough pixels in the retained region too.
        let sourceDimension = original ? min(32768, Int(ceil(Double(dimension) / max(0.0001, min(region.width, region.height))))) : dimension
        return ComparisonImagePane(url: original ? result.input : result.output, region: region,
            dimension: sourceDimension, viewport: ComparisonViewport(size: size, padding: 18, zoom: zoom, offset: pan))
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .topLeading) {
                if mode != .slider { comparisonLabel(original: original) }
            }
            .accessibilityLabel(original ? "原图" : "结果")
            .id(original ? result.input : result.output)
    }

    private func comparisonLabel(original: Bool) -> some View {
        Text(original ? "原图" : "结果").font(.caption).padding(6)
            .background(Color(nsColor: .windowBackgroundColor)).padding(6)
            .allowsHitTesting(false)
            .accessibilityLabel(original ? "原图" : "结果")
            .accessibilityIdentifier(original ? "result.compare.originalLabel" : "result.compare.resultLabel")
    }

    private func actualZoom(_ canvas: CGSize) -> CGFloat {
        ComparisonResolution.actualPixelZoom(imageSize: imageSize, canvasSize: canvas,
            sideBySide: mode == .sideBySide, padding: 18, backingScale: backingScale, interfaceScale: 1)
    }
    private func updateViewport(_ canvas: CGSize) {
        let actualPixels = usesActualPixels
        setZoom(actualPixels ? actualZoom(canvas) : zoom, canvas: canvas)
        usesActualPixels = actualPixels
    }
    private func setZoom(_ value: CGFloat, canvas: CGSize) {
        guard value.isFinite else { return }
        usesActualPixels = false
        zoom = min(max(value, min(actualZoom(canvas), 1)), max(actualZoom(canvas), 12))
        clampPan(canvas: canvas)
    }
    private func clampPan(canvas: CGSize) {
        pan = ComparisonResolution.clampedPan(pan, limits: ComparisonResolution.panLimits(
            imageSize: imageSize, canvasSize: canvas, sideBySide: mode == .sideBySide, padding: 18, zoom: zoom))
    }
    private func drag(canvas: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2).onChanged { value in
            if dragOrigin == nil {
                dragOrigin = pan
                movesDivider = mode == .slider && (zoom <= 1 || abs(value.startLocation.x - canvas.width * split) <= 22)
            }
            if movesDivider { split = min(1, max(0, value.location.x / canvas.width)) }
            else if zoom > 1 {
                pan = CGSize(width: (dragOrigin?.width ?? 0) + value.translation.width,
                             height: (dragOrigin?.height ?? 0) + value.translation.height)
                clampPan(canvas: canvas)
            }
        }.onEnded { _ in dragOrigin = nil }
    }
    private func handleKey(_ event: NSEvent, canvas: CGSize) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if event.modifierFlags.contains(.shift), [123, 124, 125, 126].contains(event.keyCode) {
                switch event.keyCode {
                case 123: pan.width -= 64
                case 124: pan.width += 64
                case 125: pan.height += 64
                default: pan.height -= 64
                }
                clampPan(canvas: canvas)
                return true
            }
            if mode == .slider, event.keyCode == 123 || event.keyCode == 124 {
                split = min(1, max(0, split + (event.keyCode == 123 ? -0.05 : 0.05)))
                return true
            }
            if mode == .toggle, [36, 49, 76].contains(event.keyCode) { showsOriginal.toggle(); return true }
        }
        return false
    }
}

private struct ComparisonImagePane: View {
    let url: URL
    let region: CGRect
    let dimension: Int
    let viewport: ComparisonViewport
    @State private var raster: ComparisonRaster?
    @State private var overview: ComparisonRaster?
    @State private var failed = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(nsColor: .underPageBackgroundColor)
            if let raster = (dimension <= 4096 ? overview ?? raster : raster)?.cropped(to: region),
               let crop = viewport.crop(imageSize: raster.pixelSize,
                   rasterSize: ComparisonPixelSize(width: raster.image.width, height: raster.image.height)),
               let image = raster.image.cropping(to: crop.pixels) {
                Image(decorative: image, scale: 1).resizable()
                    .frame(width: crop.frame.width, height: crop.frame.height)
                    .background {
                        if PreviewImageSurface.hasAlpha(image) { PreviewTransparencyGrid().clipped() }
                    }
                    .position(x: crop.frame.midX, y: crop.frame.midY)
                    .transaction { $0.animation = nil }
            } else if failed {
                Text("图片不可访问，请检查文件位置或访问权限").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.clipped()
        .task(id: dimension) {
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

/// The local monitor only handles keys while this canvas owns first responder.
/// Clicking a toolbar or list transfers focus and restores normal key handling.
private struct ComparisonKeyboardSurface: NSViewRepresentable {
    let onFocusChange: (Bool) -> Void
    let onKey: (NSEvent) -> Bool
    func makeNSView(context: Context) -> KeyView { KeyView(onFocusChange: onFocusChange, onKey: onKey) }
    func updateNSView(_ view: KeyView, context: Context) {
        view.onFocusChange = onFocusChange
        view.onKey = onKey
    }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.removeMonitor() }

    final class KeyView: NSView {
        var onFocusChange: (Bool) -> Void
        var onKey: (NSEvent) -> Bool
        var monitor: Any?
        init(onFocusChange: @escaping (Bool) -> Void, onKey: @escaping (NSEvent) -> Bool) {
            self.onFocusChange = onFocusChange
            self.onKey = onKey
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
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                if event.type == .leftMouseDown {
                    let point = self.convert(event.locationInWindow, from: nil)
                    if self.bounds.contains(point) { window.makeFirstResponder(self) }
                    else if window.firstResponder === self { window.makeFirstResponder(nil) }
                } else if window.firstResponder === self, self.onKey(event) { return nil }
                return event
            }
        }
        func removeMonitor() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }
}
