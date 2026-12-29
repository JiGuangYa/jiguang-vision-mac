import JiGuangVisionCore
import SwiftUI

struct VideoGeometryControls: View {
    let actions: InspectorActions
    let input: URL?
    let revision: WorkspaceSourceRevision?
    let handling: VideoInputHandling
    let plan: VideoGeometryPlan?
    let scale: Int

    var settings: Binding<VideoGeometry> { actions.options.videoInputHandling.geometry }
    enum CropMode: String, CaseIterable {
        case off = "不裁切", automatic = "自动去黑边", margins = "四边边距", aspect = "居中按比例"
    }

    var mode: Binding<CropMode> {
        Binding(get: {
            switch settings.wrappedValue.crop {
            case .off: .off
            case .automatic: .automatic
            case .margins: .margins
            case .aspect: .aspect
            }
        }, set: { selection in
            settings.wrappedValue.crop = switch selection {
            case .off: .off
            case .automatic: .automatic
            case .margins: .margins(plan?.margins ?? .init())
            case .aspect: .aspect(width: 16, height: 9)
            }
        })
    }

    var rotation: Binding<VideoGeometry.Rotation> {
        Binding(get: { settings.wrappedValue.rotation }, set: { direction in
            var next = settings.wrappedValue
            next.rotation = direction
            if direction == .automatic {
                next.flipHorizontal = false
                next.flipVertical = false
            }
            settings.wrappedValue = next
        })
    }

    var body: some View {
        Picker("画面方向", selection: rotation) {
            ForEach(VideoGeometry.Rotation.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("settings.videoRotation")
        if handling.geometry.rotation != .automatic {
            Toggle("水平翻转", isOn: settings.flipHorizontal)
                .accessibilityIdentifier("settings.videoFlipHorizontal")
            Toggle("垂直翻转", isOn: settings.flipVertical)
                .accessibilityIdentifier("settings.videoFlipVertical")
        }
        Picker("裁切方式", selection: mode) {
            ForEach(CropMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("settings.videoCrop")
        Text("手动方向会忽略来源旋转和镜像。先旋转、再翻转，最后从左上角按像素裁切。奇数宽高从右侧或底部收去 1 像素。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        switch handling.geometry.crop {
        case .automatic:
            Text("全片多点检测，黑边不稳定时保留画面。试做与各区间采用同一范围。")
                .font(.caption).foregroundStyle(.secondary)
        case .margins:
            number("上边距", id: "top", value: margin(\.top))
            number("右边距", id: "right", value: margin(\.right))
            number("下边距", id: "bottom", value: margin(\.bottom))
            number("左边距", id: "left", value: margin(\.left))
        case .aspect:
            number("显示比例宽", id: "width", value: aspect(width: true), minimum: 1)
            number("显示比例高", id: "height", value: aspect(width: false), minimum: 1)
        case .off: EmptyView()
        }
        if let input, let plan, plan.geometry == handling.geometry {
            Text("推理前 \(plan.width)×\(plan.height) → 成品 \(plan.width * scale)×\(plan.height * scale)")
                .monospacedDigit().font(.callout).accessibilityIdentifier("settings.videoGeometrySize")
            Text("实际裁去（像素）\(plan.margins.description)")
                .font(.caption).foregroundStyle(.secondary)
            if handling.geometry.crop == .automatic || mode.wrappedValue == .aspect {
                Button("用实际边距微调") { settings.wrappedValue.crop = .margins(plan.margins) }
                    .accessibilityHint("改为手动四边边距，这些像素值将应用到队列中未锁定预设的视频")
                    .accessibilityIdentifier("settings.videoCropAdjust")
            }
            VideoGeometryPicture(model: actions.model, input: input, revision: revision, plan: plan,
                                 deinterlace: handling.deinterlace)
                .id(input)
        }
        if handling.geometry != .init() {
            Button("还原裁切与方向") { settings.wrappedValue = .init() }
                .accessibilityIdentifier("settings.videoGeometryReset")
        }
    }

    private func number(_ title: String, id: String, value: Binding<Int>, minimum: Int = 0) -> some View {
        LabeledContent(title) {
            TextField(title, value: value, format: .number.grouping(.never))
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 74)
                .accessibilityLabel(title).accessibilityIdentifier("settings.videoCrop.\(id)")
            Stepper(title, value: value, in: minimum...32_768)
                .labelsHidden().accessibilityLabel(title).accessibilityValue(String(value.wrappedValue))
                .accessibilityIdentifier("settings.videoCrop.\(id).stepper")
        }
    }

    func margin(_ edge: WritableKeyPath<VideoMargins, Int>) -> Binding<Int> {
        Binding(get: {
            guard case .margins(let value) = settings.wrappedValue.crop else { return 0 }
            return value[keyPath: edge]
        }, set: { number in
            guard case .margins(var value) = settings.wrappedValue.crop else { return }
            value[keyPath: edge] = min(32_768, max(0, number))
            settings.wrappedValue.crop = .margins(value)
        })
    }

    func aspect(width: Bool) -> Binding<Int> {
        Binding(get: {
            guard case .aspect(let w, let h) = settings.wrappedValue.crop else { return 1 }
            return width ? w : h
        }, set: { number in
            guard case .aspect(let w, let h) = settings.wrappedValue.crop else { return }
            let bounded = min(32_768, max(1, number))
            settings.wrappedValue.crop = .aspect(width: width ? bounded : w, height: width ? h : bounded)
        })
    }
}

private struct VideoGeometryPicture: View {
    let model: AppModel
    let input: URL
    let revision: WorkspaceSourceRevision?
    let plan: VideoGeometryPlan
    let deinterlace: VideoInputHandling.Deinterlace

    private struct Request: Equatable {
        let input: URL
        let revision: WorkspaceSourceRevision?
        let plan: VideoGeometryPlan
        let deinterlace: VideoInputHandling.Deinterlace
        let cursor: Double?
    }

    @State private var cursor: Double?
    @State private var loaded: Request?
    @State private var image: NSImage?

    var body: some View {
        let request = Request(input: input, revision: revision, plan: plan, deinterlace: deinterlace, cursor: cursor)
        VStack(alignment: .leading, spacing: 6) {
            if request != loaded {
                ProgressView("正在生成画面预览…").controlSize(.small)
            } else if let image {
                Image(nsImage: image).resizable().aspectRatio(plan.displayAspect, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: 210)
                    .accessibilityLabel("裁切后画面预览，\(plan.summary)")
                    .accessibilityIdentifier("settings.videoGeometryPicture")
            } else {
                Text("当前画面无法预览，请换个播放位置。").font(.caption)
            }
            Button("预览当前播放位置") { cursor = model.browsingVideoTime }
                .accessibilityIdentifier("settings.videoGeometryPreview")
        }
        .task(id: request) {
            image = nil
            loaded = nil
            let time = cursor ?? model.browsingVideoTime
            guard let ffprobe = model.toolStatus.ffprobe, let ffmpeg = model.toolStatus.ffmpeg else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let source = try await WorkspaceVideoMetadata.shared.source(for: input, ffprobe: ffprobe, ffmpeg: ffmpeg)
                try Task.checkCancellation()
                let data = try await MediaProcessor().geometryThumbnail(input: input, probe: source.probe,
                    fieldOrder: deinterlace == .automatic ? source.fieldOrder : nil, plan: plan, seconds: time, ffmpeg: ffmpeg)
                let current = await WorkspaceSourceRevision.read(input)
                guard !Task.isCancelled, model.browsingURL == input, revision == nil || current == revision else { return }
                image = NSImage(data: data)
            } catch {
                guard !Task.isCancelled else { return }
            }
            loaded = request
        }
    }
}
