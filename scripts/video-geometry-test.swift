import AppKit
import AVFoundation
import JiGuangVisionCore

/// Linked only into the temporary native acceptance app.
@MainActor
struct GeometryDialogs: AppDialogPresenting {
    func choose(_ dialog: AppDialog) -> Int { 0 }
    func chooseItems(_ panel: AppOpenPanel) -> [URL] { [] }
    func chooseText(_ dialog: AppDialog, initialValue: String) -> String? { nil }
    func chooseSaveLocation(_ panel: AppSavePanel) -> URL? { nil }
}

@MainActor
enum GeometryAcceptance {
    private static var launched = false

    private static func require(_ value: Bool, _ message: String) throws {
        if !value { throw ProcessorError.invalidOptions(message) }
    }

    private static func wait(_ title: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(30))
        while !condition() {
            try require(.now < end, "\(title)超时")
            try await Task.sleep(for: .milliseconds(25))
        }
    }

    static func start(_ model: AppModel) {
        guard !launched else { return }
        launched = true
        Task {
            do {
                let env = ProcessInfo.processInfo.environment
                guard let home = env["JGV_UI_SMOKE_TEST_ROOT"], env["HOME"] == home, env["CFFIXED_USER_HOME"] == home,
                      model.settingsStore == nil, env["JGV_DISABLE_UPDATES"] == "1",
                      let ffmpeg = model.toolStatus.ffmpeg, let ffprobe = model.toolStatus.ffprobe,
                      model.toolStatus.coreMLUpscaleModels != nil else { throw ProcessorError.missingTools("配置隔离或模型发现失败") }
                let root = URL(fileURLWithPath: home, isDirectory: true)
                let input = root.deletingLastPathComponent().appendingPathComponent("turned.mp4")
                let other = root.deletingLastPathComponent().appendingPathComponent("plain.mp4")
                try await wait("原生主窗口") { model.queueStatusItem.mainWindow?.isVisible == true }
                model.mode = .videoUpscale
                model.options = ProcessingOptions(scale: 2, model: .anime, outputDirectory: root.appendingPathComponent("out"), videoCodec: .h264)
                model.selectedFiles = [input]
                model.browsingURL = input
                try await wait("元数据") { model.browsingVideoDuration != nil }
                let actions = InspectorActions(model: model, displayCatalog: DisplayCatalog(), openImageProtectionEditor: {})
                @MainActor func controls(_ plan: VideoGeometryPlan? = nil) -> VideoGeometryControls {
                    .init(actions: actions, input: input, revision: model.workspacePreviewSourceRevision,
                          handling: model.options.videoInputHandling, plan: plan, scale: 2)
                }
                let editor = controls()
                try require(editor.mode.wrappedValue == .off && editor.rotation.wrappedValue == .automatic, "旧设置默认值错误")
                editor.rotation.wrappedValue = .inverted
                editor.settings.flipHorizontal.wrappedValue = true
                editor.settings.flipVertical.wrappedValue = true
                editor.rotation.wrappedValue = .automatic
                try require(editor.settings.wrappedValue == .init(), "回到自动方向没有清除手动翻转")
                editor.mode.wrappedValue = .aspect
                editor.aspect(width: true).wrappedValue = 9
                editor.aspect(width: false).wrappedValue = 16
                try require(editor.settings.wrappedValue.crop == .aspect(width: 9, height: 16), "自定比例绑定失效")
                editor.mode.wrappedValue = .automatic
                let inspection = VideoInputConversionView.Request(input: input, revision: model.workspacePreviewSourceRevision,
                    ffprobe: ffprobe, ffmpeg: ffmpeg, handling: model.options.videoInputHandling,
                    containerSettings: .init(), videoCodec: .h264, mode: .videoUpscale, interpolationSettings: .init(), cutsRange: false)
                guard let plan = await inspection.inspect().geometry else { throw ProcessorError.noFrames }
                try require(plan.width == 80 && plan.height == 128 && !plan.automaticFallback, "旋转后自动取景不符")
                let adjusted = controls(plan)
                adjusted.mode.wrappedValue = .margins
                try require(adjusted.margin(\.top).wrappedValue == 16 && adjusted.margin(\.left).wrappedValue == 12,
                            "实际边距未转为手动值")
                adjusted.margin(\.bottom).wrappedValue = 24
                try await wait("裁切后估时") { model.videoWorkloadTask == nil && model.videoUpscaleEstimate != nil }
                let reduced = model.videoUpscaleEstimate?.seconds ?? 0
                editor.mode.wrappedValue = .automatic
                try await wait("自动取景估时") { model.videoWorkloadTask == nil && model.videoUpscaleEstimate != nil }
                try require(reduced > 0 && (model.videoUpscaleEstimate?.seconds ?? 0) > reduced, "估时没有使用实际画面面积")
                let metadata = try await WorkspaceVideoMetadata.shared.source(for: input, ffprobe: ffprobe, ffmpeg: ffmpeg)
                let thumb = try await MediaProcessor().geometryThumbnail(input: input, probe: metadata.probe,
                    fieldOrder: nil, plan: plan, seconds: 1.5, ffmpeg: ffmpeg)
                try thumb.write(to: root.appendingPathComponent("thumbnail.png"))
                model.selectedFiles = [other]
                model.browsingURL = other
                try await Task.sleep(for: .milliseconds(60))
                model.selectedFiles = [input]
                model.browsingURL = input
                try await wait("切回原素材") {
                    model.browsingVideoDuration != nil && model.videoWorkloadTask == nil && model.videoUpscaleEstimate?.frameCount == 48
                }
                print("实测控件、切换素材、预览及估时 \(reduced) → \(model.videoUpscaleEstimate?.seconds ?? 0)")
                model.sampleComparison.player.isMuted = true
                for seconds in [3, 5, 10] {
                    if seconds == 5 {
                        // A locked row overrides global geometry.
                        var options = model.options
                        options.videoInputHandling.geometry = .init(crop: .automatic, rotation: .original, flipHorizontal: true)
                        model.queuePresetLocks.assign(.init(name: "试做翻转", mode: .videoUpscale, options: options), to: [input])
                    } else {
                        model.queuePresetLocks.assign(nil, to: [input])
                    }
                    let saved = model.options
                    model.browsingVideoTime = 1
                    model.sampleSeconds = seconds
                    try require(model.canStartSample, "不能试做")
                    model.startSample()
                    await model.processingTask?.value
                    let player = model.sampleComparison
                    try require(player.window?.isVisible == true, "没有弹出试做播放器")
                    try await wait("播放器") { player.issue != nil || (player.playing && player.elapsed > 0) }
                    guard let item = player.player.currentItem, let output = player.output,
                          let resolved = player.plan?.geometry, player.issue == nil else {
                        throw ProcessorError.invalidMedia(player.issue ?? "播放器未装入两侧画面")
                    }
                    try require(resolved.width == (seconds == 5 ? 128 : 80) && abs(player.duration - Double(seconds)) < 0.04,
                                "试做没有沿用几何或时间")
                    let generator = AVAssetImageGenerator(asset: item.asset)
                    generator.videoComposition = item.videoComposition
                    generator.requestedTimeToleranceBefore = .zero
                    generator.requestedTimeToleranceAfter = .zero
                    let clips = try await item.asset.loadTracks(withMediaType: .video)
                    if let original = clips.first as? AVCompositionTrack,
                       let segment = try await original.load(.segments).first as? AVCompositionTrackSegment,
                       let proxy = segment.sourceURL {
                        try FileManager.default.copyItem(at: proxy, to: root.appendingPathComponent("proxy-\(seconds).mp4"))
                    } else {
                        throw ProcessorError.noFrames
                    }
                    for n in 0..<4 {
                        let sample = try await generator.image(at: CMTime(value: Int64(n), timescale: 4))
                        let bitmap = NSBitmapImageRep(cgImage: sample.image)
                        guard let png = bitmap.representation(using: .png, properties: [:]) else { throw ProcessorError.noFrames }
                        let centers = [1, 3].map { bitmap.colorAt(x: bitmap.pixelsWide * $0 / 4, y: bitmap.pixelsHigh / 2) }
                        print("实测 \(seconds) 秒原片起点 \(resolved.width)×\(resolved.height) · \(player.plan?.sourceStart ?? -1) · 帧 \(n) · \(sample.actualTime.seconds) · \(centers)")
                        try png.write(to: root.appendingPathComponent("player-\(seconds)-\(n).png"))
                    }
                    player.close()
                    try require(model.options == saved && model.runningQueue == nil && model.completedOutputs.isEmpty,
                                "试做改写队列或持久选项")
                    print("实测 \(seconds) 秒 \(output.lastPathComponent) · \(resolved.summary)")
                }
                print("GEOMETRY_GUI_OK")
                exit(0)
            } catch {
                print("画面几何验收失败 \(error.localizedDescription) \(model.live.stage) \(model.live.stageDetail) \(model.alertMessage ?? "")")
                model.cancel()
                await model.processingTask?.value
                model.sampleComparison.close()
                exit(1)
            }
        }
    }
}
