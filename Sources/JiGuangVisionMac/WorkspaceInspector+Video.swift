import JiGuangVisionCore
import SwiftUI

struct InspectorInterpolation: InspectorSection {
    let actions: InspectorActions
    let settings: InterpolationSettings
    let factor: Int

    var body: some View {
        Section("帧率") {
            Picker("补帧引擎", selection: actions.options.interpolationSettings.engine) {
                ForEach(InterpolationEngine.allCases) { engine in
                    Text(engine.title).tag(engine)
                        .disabled(engine == .system && !SystemInterpolationEngineAvailability.isSupported)
                }
            }
            .accessibilityIdentifier("settings.interpolationEngine")
            if settings.engine == .system && !SystemInterpolationEngineAvailability.isSupported {
                Text(SystemInterpolationEngineAvailability.unavailableReason)
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("目标帧率", selection: actions.options.interpolationSettings.target) {
                Text("按倍率").tag(InterpolationTargetRate.factor)
                Text("到 60 fps").tag(InterpolationTargetRate.fps60)
                Text("到 120 fps").tag(InterpolationTargetRate.fps120)
            }
            .pickerStyle(.segmented)
            .disabled(settings.isSlowMotion)
            .accessibilityIdentifier("settings.interpolationTarget")
            if settings.target == .factor, !settings.isSlowMotion {
                Picker("倍率", selection: actions.options.interpolationFactor) {
                    Text("2x").tag(2)
                    Text("4x").tag(4)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.interpolationFactor")
            }
            Picker("慢动作", selection: actions.options.interpolationSettings.slowMotionFactor) {
                Text("关闭").tag(1)
                Text("2x").tag(2)
                Text("4x").tag(4)
                if settings.engine == .system || settings.slowMotionFactor == 8 {
                    Text("8x").tag(8)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("settings.slowMotion")
            if settings.isSlowMotion {
                Text("慢动作保持原片帧率，成品不含原声。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: settings.engine) { engine in
            guard engine == .rife else { return }
            var updated = model.options.interpolationSettings
            updated.target = .factor
            if updated.slowMotionFactor == 8 { updated.slowMotionFactor = 4 }
            if updated != settings { model.options.interpolationSettings = updated }
        }
        .onChange(of: settings.slowMotionFactor) { factor in
            if factor > 1 && settings.target != .factor { model.options.interpolationSettings.target = .factor }
        }
    }
}

struct InspectorVideo: InspectorSection {
    let actions: InspectorActions
    let mode: TaskMode
    let finding: VideoInputConversionView.Finding?
    let container: VideoContainerSettings
    let codec: VideoCodec
    let quality: VideoQuality
    let handling: VideoInputHandling
    let interpolation: InterpolationSettings
    let chunkLimit: Double
    let input: URL?
    let revision: WorkspaceSourceRevision?
    let geometry: VideoGeometryPlan?
    let scale: Int

    var body: some View {
        Section("画面裁切与方向") {
            VideoGeometryControls(actions: actions, input: input, revision: revision,
                                  handling: handling, plan: geometry, scale: scale)
        }
        Section("视频") {
            Picker("输出容器", selection: actions.options.videoContainerSettings.container) {
                ForEach(VideoOutputContainer.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityLabel("输出容器")
            .accessibilityIdentifier("settings.videoContainer")
            Toggle("保留字幕", isOn: actions.options.videoContainerSettings.preserveSubtitles)
                .accessibilityLabel("保留字幕")
                .accessibilityHint("保留字幕轨、语言、标题、默认和强制标记；需要时自动选择 MKV")
                .accessibilityIdentifier("settings.preserveSubtitles")
            if container.container == .auto {
                Text("自动会根据字幕类型选择 MP4 或 MKV。MKV 不能在访达快速查看和 QuickTime 中直接播放。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("视频编码", selection: actions.options.videoCodec) {
                ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.videoCodec")
            if (codec == .prores422 || codec == .prores422HQ), container.container == .auto {
                Text("ProRes 将自动使用 MOV 容器。需要 MKV 时可以手动选择 MKV。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("视频质量", selection: actions.options.videoQuality) {
                ForEach(VideoQuality.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(codec == .prores422 || codec == .prores422HQ)
            .help(codec == .prores422 || codec == .prores422HQ ? "ProRes 使用固定的 Apple/标准码率档位，视频质量设置不起作用" : "视频质量同时影响视频硬件质量和不兼容音轨的 AAC 码率")
            .accessibilityIdentifier("settings.videoQuality")
            if codec == .hevc10 {
                Text("AI 推理仍是 8 位画面，HEVC 10 位只减少压缩造成的渐变断层，不会增加原片没有的细节。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if codec == .prores422 || codec == .prores422HQ {
                Text("ProRes 以 10 位 4:2:2 输出，适合剪辑。AI 推理仍是 8 位画面，10 位编码不会增加原片没有的细节。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("隔行视频", selection: actions.options.videoInputHandling.deinterlace) {
                ForEach(VideoInputHandling.Deinterlace.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.deinterlace")
            Picker("HDR 视频", selection: actions.options.videoInputHandling.hdr) {
                ForEach(VideoInputHandling.HDR.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.hdrInput")
            if handling.hdr == .keep {
                Text("HDR 和广色域视频用系统引擎补帧时保留原来的颜色，成品为 HEVC 10 位（自动）或 ProRes。普通视频不受影响。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Picker("素材降噪", selection: actions.options.videoInputHandling.denoise) {
                ForEach(VideoDenoiseLevel.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .accessibilityLabel("素材降噪")
            .accessibilityIdentifier("settings.videoDenoise")
            Toggle("去压缩方块", isOn: actions.options.videoInputHandling.deblock)
                .accessibilityLabel("去压缩方块")
                .accessibilityIdentifier("settings.videoDeblock")
            Toggle("去色带", isOn: actions.options.videoInputHandling.deband)
                .accessibilityLabel("去色带")
                .accessibilityIdentifier("settings.videoDeband")
            if mode.performsInterpolation {
                Toggle("动画先去掉重复画面", isOn: actions.options.interpolationSettings.deduplicateAnimationFrames)
                    .disabled(interpolation.engine != .system)
                    .help("只对系统补帧引擎生效，先合并短重复画面再在关键画面之间补帧")
                    .accessibilityLabel("动画先去掉重复画面")
                    .accessibilityIdentifier("settings.videoDedupe")
                if interpolation.engine != .system {
                    Text("当前不是系统补帧引擎，动画去重复帧设置会被忽略。命令行明确写入 --dedupe 并选择 RIFE 时会拒绝。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VideoInputConversionView(finding: finding)
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("每段临时空间上限") {
                    Text("\(Int(chunkLimit)) GB").monospacedDigit()
                }
                Slider(value: actions.options.chunkStorageLimitGB, in: 2...16, step: 1)
                    .accessibilityLabel("每段临时空间上限")
                    .accessibilityValue("\(Int(chunkLimit)) GB")
                    .accessibilityIdentifier("settings.chunkStorageLimit")
                .labelsHidden()
                .frame(maxWidth: .infinity)
            }
        }
    }
}
