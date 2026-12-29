import JiGuangVisionCore
import SwiftUI

struct PhotoFocusOverlay: View {
    let crop: PhotoCrop
    let canPoint: Bool
    let onFocus: (CGPoint) -> Void

    var body: some View {
        GeometryReader { proxy in
            let x = proxy.size.width * crop.x
            let y = proxy.size.height * crop.y
            ZStack {
                Color.clear
                Circle().stroke(.black, lineWidth: 4)
                    .overlay(Circle().stroke(.white, lineWidth: 2))
                    .frame(width: 16, height: 16).position(x: x, y: y)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { event in
                guard proxy.size.width > 0, proxy.size.height > 0 else { return }
                onFocus(CGPoint(x: event.location.x / proxy.size.width, y: event.location.y / proxy.size.height))
            })
        }
        .allowsHitTesting(canPoint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("画幅裁切焦点")
        .accessibilityValue("从左 \(Int((crop.x * 100).rounded()))%，从上 \(Int((crop.y * 100).rounded()))%")
        .accessibilityHint("可在质量设置中调整横向和纵向焦点")
        .accessibilityIdentifier("workspace.preview.photoFocus")
    }
}

struct PhotoAdjustmentRows: View {
    @Binding var photo: PhotoAdjustments
    let sizing: ImageOutputSizing
    let strength: Double
    @State private var seedDraft = ""

    var body: some View {
        level("超分前降噪与去块", selection: $photo.preDenoise, identifier: "settings.photo.preDenoise")
            .help("减少高感噪点和压缩块。保留明显边缘，保护区域仍使用原图。")
        level("输出锐化", selection: $photo.sharpen, identifier: "settings.photo.sharpen")
            .help("融合后轻量增强明暗细节，保护区内不锐化。")
        VStack(alignment: .leading) {
            LabeledContent("自然微颗粒") { Text("\(photo.grainPercent)%").monospacedDigit() }
            Slider(value: Binding(get: { Double(photo.grainPercent) },
                                  set: { photo.grainPercent = Int($0.rounded()) }), in: 0...100, step: 1)
                .accessibilityLabel("自然微颗粒强度")
                .accessibilityValue("\(photo.grainPercent)%")
                .accessibilityIdentifier("settings.photo.grain")
        }
        if photo.grainPercent > 0 {
            LabeledContent("微颗粒种子") {
                TextField("0–4294967295", text: $seedDraft)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 116)
                    .onAppear { seedDraft = String(photo.grainSeed) }
                    .onChange(of: seedDraft) { text in
                        if let value = Int(text), PhotoAdjustments.seedRange.contains(value) { photo.grainSeed = value }
                    }
                    .onChange(of: photo.grainSeed) { value in
                        if Int(seedDraft) != value { seedDraft = String(value) }
                    }
                    .help("同一照片、参数和种子会产生相同的颗粒。")
                    .accessibilityLabel("微颗粒种子")
                    .accessibilityIdentifier("settings.photo.grainSeed")
                Stepper("调整微颗粒种子", value: $photo.grainSeed, in: PhotoAdjustments.seedRange)
                    .labelsHidden()
                    .accessibilityLabel("调整微颗粒种子")
                    .accessibilityValue(String(photo.grainSeed))
            }
            if Int(seedDraft) != photo.grainSeed {
                Text("请输入 0–4294967295 的整数。目前仍使用 \(String(photo.grainSeed))。")
                    .font(.caption).foregroundStyle(.red)
            }
        }
        if case .display = sizing {
            Text("切换为按倍率或像素输出后可选择画幅。").font(.caption).foregroundStyle(.secondary)
        } else {
            cropRows
        }
        if photo.isActive {
            if strength == 0 {
                Text("仅插值，仍应用所选照片调整。保护区域保留未调整的原图。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("超分网络的输入和输出为 8 位。保留原图低位细节可选 16 位 TIFF 并降低 AI 强度。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Button("重置照片调整和裁切") { photo = PhotoAdjustments() }
                .accessibilityIdentifier("settings.photo.reset")
        }
    }

    @ViewBuilder private var cropRows: some View {
        Picker("画幅裁切", selection: $photo.crop.ratio) {
            ForEach(PhotoCrop.Ratio.allCases, id: \.self) { ratio in
                Text(ratio.title).tag(ratio)
            }
        }
        .accessibilityLabel("画幅裁切比例和方向")
        .accessibilityIdentifier("settings.photo.crop")
        if photo.crop.isActive {
            if photo.crop.ratio == .free {
                coordinate("保留宽度", $photo.crop.width, lower: 0.01, identifier: "width")
                coordinate("保留高度", $photo.crop.height, lower: 0.01, identifier: "height")
            }
            Picker("裁切位置", selection: $photo.crop.position) {
                Text("居中").tag(PhotoCrop.Position.center)
                Text("自选焦点").tag(PhotoCrop.Position.focus)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("裁切位置")
            .accessibilityIdentifier("settings.photo.position")
            if photo.crop.position == .focus {
                coordinate("横向焦点", $photo.crop.x, identifier: "focusX")
                coordinate("纵向焦点", $photo.crop.y, identifier: "focusY")
                Text("在原图点选或拖动焦点，也可用方向键调整滑块。坐标从左上角起算，靠边时自动限制裁框。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func coordinate(_ label: String, _ value: Binding<Double>, lower: Double = 0, identifier: String) -> some View {
        let percent = "\(Int((value.wrappedValue * 100).rounded()))%"
        return VStack(alignment: .leading) {
            LabeledContent(label) { Text(percent).monospacedDigit() }
            Slider(value: value, in: lower...1, step: 0.01)
                .accessibilityLabel(label)
                .accessibilityValue(percent)
                .accessibilityIdentifier("settings.photo." + identifier)
        }
    }

    private func level(_ title: String, selection: Binding<PhotoFilterLevel>, identifier: String) -> some View {
        Picker(title, selection: selection) {
            ForEach(PhotoFilterLevel.allCases, id: \.self) { level in
                Text(level.title).tag(level)
            }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}
