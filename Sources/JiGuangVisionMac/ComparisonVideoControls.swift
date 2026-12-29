import JiGuangVisionCore
import SwiftUI

/// Keep the draft separate from the queued recipe. Read the actual canvas
/// time on click since scrubbing intentionally does not publish AppModel.
@MainActor
struct ComparisonVideoControls: View {
    let model: AppModel
    let enabled: Bool
    @State private var request: ComparisonVideoRequest
    @State private var timeText = ""
    @State private var expanded = false

    init(model: AppModel, enabled: Bool) {
        self.model = model
        self.enabled = enabled
        _request = State(initialValue: model.defaultVideoComparison())
    }

    var body: some View {
        DisclosureGroup("视频帧局部对比", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 9) {
                Text("拖动视频时间轴选择参考帧，或填入从首帧开始的秒数。对比不会改动队列。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    TextField("跟随时间轴", text: $timeText)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("参考帧秒数，留空跟随时间轴")
                        .accessibilityIdentifier("preview.video.time")
                    Text("秒")
                    Button("当前帧") { timeText = "" }
                        .accessibilityLabel("清除秒数并跟随当前时间轴")
                }
                position("水平中心", value: $request.center.x)
                position("垂直中心", value: $request.center.y)
                variant($request.left, side: "左侧")
                variant($request.right, side: "右侧")
                if request.left == request.right {
                    Text("请选择两种模型或两组不同的清理设置。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(action: generate) {
                        Label("对比参考帧", systemImage: "square.split.2x1")
                    }
                    .disabled(!enabled || request.left == request.right)
                    .accessibilityLabel("按两侧设置对比视频参考帧")
                    .accessibilityIdentifier("preview.video.compare")
                    Spacer()
                    Button("重置") { request = model.defaultVideoComparison(); timeText = "" }
                        .accessibilityLabel("按当前视频设置重置对比参数")
                }
            }
        }
        .accessibilityIdentifier("preview.video.options")
    }

    private func position(_ label: String, value: Binding<CGFloat>) -> some View {
        HStack {
            Text(label)
            Slider(value: value, in: 0...1, step: 0.01)
                .accessibilityLabel("局部区域\(label)")
            Text("\(Int((value.wrappedValue * 100).rounded()))%")
                .monospacedDigit().frame(minWidth: 42, alignment: .trailing)
        }
        .font(.caption)
    }

    private func variant(_ settings: Binding<ComparisonVideoVariant>, side: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Picker("\(side)模型", selection: settings.model) {
                ForEach(UpscaleModel.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            Picker("\(side)降噪", selection: settings.denoise) {
                ForEach(VideoDenoiseLevel.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            HStack {
                Toggle("去方块", isOn: settings.deblock).accessibilityLabel("\(side)去压缩方块")
                Toggle("去色带", isOn: settings.deband).accessibilityLabel("\(side)去色带")
            }
            .toggleStyle(.checkbox)
        }
    }

    private func generate() {
        var draft = request
        draft.scale = max(2, model.options.scale)
        draft.useTTA = model.options.useTTA
        draft.tileSize = model.options.tileSize
        let text = timeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            draft.seconds = model.browsingVideoTime
        } else {
            do { draft.seconds = try VideoRange.parse(text, field: "参考帧") }
            catch { model.alertMessage = error.localizedDescription; return }
        }
        model.launchComparison(video: draft)
    }
}
