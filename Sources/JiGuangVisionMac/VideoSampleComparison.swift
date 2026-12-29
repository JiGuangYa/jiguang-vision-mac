import AppKit
import AVFoundation
import AVKit
import JiGuangVisionCore
import SwiftUI

/// The two pictures are tracks of one player item. They share the same
/// timebase for seeks, buffering, pause, replay and slow motion.
@MainActor
final class VideoSampleComparison: NSObject, NSWindowDelegate, ObservableObject {
    let player = AVPlayer()
    private(set) var window: NSWindow?
    private(set) var plan: VideoSamplePlan?
    private(set) var output: URL?
    @Published private(set) var issue: String?
    @Published private(set) var duration = 0.0
    @Published private(set) var elapsed = 0.0
    @Published private(set) var playing = false
    private var timeObserver: Any?
    private var preparation: Task<Void, Never>?
    private var scratch: URL?
    private let notifications: NotificationCenter

    init(notifications: NotificationCenter = .default) {
        self.notifications = notifications
        super.init()
    }

    func show(input: URL, output: URL, plan: VideoSamplePlan, ffmpeg: URL?) {
        close()
        self.output = output
        self.plan = plan
        issue = nil
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 460),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        self.window = window
        window.isReleasedWhenClosed = false
        window.title = "试做对比 · \(input.lastPathComponent)"
        window.identifier = .init("video.sample.comparison")
        window.delegate = self
        window.contentView = NSHostingView(rootView: VideoSamplePlayerView(comparison: self, plan: plan, output: output))
        window.contentMinSize = NSSize(width: 560, height: 260)
        window.center()
        window.makeKeyAndOrderFront(nil)
        notifications.addObserver(self, selector: #selector(terminate(_:)),
                                  name: NSApplication.willTerminateNotification, object: nil)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-sample-\(UUID())", isDirectory: true)
        scratch = temporary
        preparation = Task { [weak self] in
            defer {
                if Task.isCancelled { try? FileManager.default.removeItem(at: temporary) }
                if self?.scratch == temporary { self?.preparation = nil }
            }
            do {
                let (item, length) = try await VideoSampleComposition.make(input: input, output: output, plan: plan,
                                                                 temporary: temporary, ffmpeg: ffmpeg)
                try Task.checkCancellation()
                guard let self else { return }
                self.duration = length
                self.player.replaceCurrentItem(with: item)
                self.timeObserver = self.player.addPeriodicTimeObserver(
                    forInterval: CMTime(value: 1, timescale: 15), queue: .main
                ) { [weak self] time in
                    MainActor.assumeIsolated {
                        // A time callback can already be queued when an old
                        // player closes and the next sample opens.
                        guard let self, self.scratch == temporary else { return }
                        self.elapsed = time.seconds.isFinite ? min(self.duration, max(0, time.seconds)) : 0
                        self.playing = self.player.rate != 0
                        if self.player.currentItem?.status == .failed {
                            self.issue = "无法播放此格式，请在访达中查看试做成品。"
                        }
                    }
                }
                self.player.play()
            } catch {
                if !Task.isCancelled, self?.scratch == temporary {
                    self?.issue = "暂时无法同步播放，请在访达中查看试做成品。"
                }
            }
        }
    }

    func toggle() {
        guard duration > 0 else { return }
        if player.rate != 0 { player.pause() }
        else {
            if player.currentTime().seconds >= duration - 0.02 { seek(0) }
            player.play()
        }
        playing = player.rate != 0
    }

    func seek(_ seconds: Double) {
        guard duration > 0, seconds.isFinite else { return }
        elapsed = min(duration, max(0, seconds))
        player.seek(to: CMTime(seconds: elapsed, preferredTimescale: 60_000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    @objc private func terminate(_ notification: Notification) { close() }
    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        notifications.removeObserver(self, name: NSApplication.willTerminateNotification, object: nil)
        preparation?.cancel()
        preparation = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        window?.contentView = nil
        window?.delegate = nil
        window = nil
        plan = nil
        output = nil
        issue = nil
        duration = 0
        elapsed = 0
        playing = false
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
        scratch = nil
    }
}

private struct VideoSamplePlayerView: View {
    @ObservedObject var comparison: VideoSampleComparison
    let plan: VideoSamplePlan
    let output: URL

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text("原片 · \(plan.sourceRange.displayString())").frame(maxWidth: .infinity)
                Text(plan.slowMotion == 1 ? "试做成品" : "试做成品 · \(plan.slowMotion) 倍慢动作").frame(maxWidth: .infinity)
            }
            .font(.headline.monospacedDigit())
            ZStack {
                Color.black
                if let issue = comparison.issue { Text(issue).foregroundStyle(.white).padding() }
                else if comparison.duration > 0 {
                    VideoSampleCanvas(player: comparison.player)
                        .accessibilityLabel("左侧原片与右侧试做成品同步播放")
                        .accessibilityIdentifier("sample.player")
                } else { ProgressView("准备同步播放…").colorScheme(.dark) }
            }
            HStack {
                Button(comparison.playing ? "暂停" : "播放", action: comparison.toggle)
                    .disabled(comparison.duration == 0)
                    .keyboardShortcut(.space, modifiers: [])
                    .accessibilityIdentifier("sample.play")
                Slider(value: Binding(get: { comparison.elapsed }, set: comparison.seek), in: 0...max(0.01, comparison.duration))
                    .disabled(comparison.duration == 0)
                    .accessibilityLabel("同步播放位置")
                    .accessibilityValue(VideoRange.display(comparison.elapsed))
                    .accessibilityIdentifier("sample.seek")
                Text("\(VideoRange.display(comparison.elapsed)) / \(VideoRange.display(comparison.duration))")
                    .font(.caption.monospacedDigit())
                Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                    .accessibilityLabel("在访达显示试做成品")
                Button("关闭", action: comparison.close)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("sample.close")
            }
        }
        .padding()
        .frame(minWidth: 530, minHeight: 220)
    }
}

private struct VideoSampleCanvas: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) {}
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

@MainActor
private enum VideoSampleComposition {
    private struct Clip {
        let asset: AVURLAsset
        let track: AVAssetTrack
        let time: CMTimeRange
        let size: CGSize
        let transform: CGAffineTransform
    }

    private static func clip(_ url: URL, plan: VideoSamplePlan?, ffmpeg: URL?, temporary: URL) async throws -> Clip {
        try Task.checkCancellation()
        if let plan, plan.geometry != nil, let ffmpeg {
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let proxy = temporary.appendingPathComponent("\(UUID()).mp4")
            try await MediaProcessor().makeGeometrySample(input: url, plan: plan, ffmpeg: ffmpeg, output: proxy)
            return try await clip(proxy, plan: nil, ffmpeg: nil, temporary: temporary)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        if (try? await asset.load(.isPlayable)) == true,
           let track = try? await asset.loadTracks(withMediaType: .video).first,
           try await track.load(.isDecodable) {
            let (time, size, transform) = try await track.load(.timeRange, .naturalSize, .preferredTransform)
            let start = time.start + CMTime(seconds: plan?.sourceStart ?? 0, preferredTimescale: 600_000)
            let duration = min(time.end - start, CMTime(seconds: plan?.sourceDuration ?? time.duration.seconds, preferredTimescale: 600_000))
            guard duration.isNumeric, duration.seconds > 0, size.width > 0, size.height > 0 else { throw ProcessorError.noFrames }
            return Clip(asset: asset, track: track, time: CMTimeRange(start: start, duration: duration), size: size, transform: transform)
        }
        // AVFoundation cannot decode all the containers accepted by FFmpeg.
        // Decode only this short interval to a private playback copy.
        guard let ffmpeg else { throw ProcessorError.invalidMedia("系统无法解码此视频") }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let proxy = temporary.appendingPathComponent("\(UUID()).mp4")
        var args = ["-v", "error", "-nostdin"]
        if let plan { args += ["-ss", String(plan.containerSeek)] }
        args += ["-i", url.path, "-map", "0:V:0"]
        if let plan { args += ["-t", String(plan.sourceDuration), "-an"] }
        else { args += ["-map", "0:a:0?", "-c:a", "aac"] }
        // Matroska may put the first picture one AAC packet after time
        // zero. An implicit CFR conversion can duplicate it and lengthen
        // both sides of the comparison by a frame.
        args += ["-fps_mode", "passthrough", "-vf", "setpts=PTS-STARTPTS,scale=w='min(1920,iw)':h=-2:force_original_aspect_ratio=decrease:force_divisible_by=2",
                 "-c:v", "libx264", "-threads", "2", "-preset", "veryfast", "-crf", "13", "-pix_fmt", "yuv420p", proxy.path]
        try await ProcessRunner().run(executable: ffmpeg, arguments: args, maximumCapturedOutputBytes: 65536)
        return try await clip(proxy, plan: nil, ffmpeg: nil, temporary: temporary)
    }

    static func make(input: URL, output: URL, plan: VideoSamplePlan, temporary: URL, ffmpeg: URL?) async throws -> (AVPlayerItem, Double) {
        let original = try await clip(input, plan: plan, ffmpeg: ffmpeg, temporary: temporary)
        let result = try await clip(output, plan: nil, ffmpeg: ffmpeg, temporary: temporary)
        try Task.checkCancellation()
        let composition = AVMutableComposition()
        let span = CMTimeRange(start: .zero, duration: result.time.duration)
        let natural = CGRect(origin: .zero, size: result.size).applying(result.transform).standardized.size
        let scale = min(1, 1920 / natural.width, 1080 / natural.height)
        let cell = CGSize(width: (natural.width * scale).rounded(.up), height: (natural.height * scale / 2).rounded(.up) * 2)
        var layers: [AVVideoCompositionLayerInstruction] = []
        for (index, clip) in [original, result].enumerated() {
            guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw ProcessorError.noFrames }
            try track.insertTimeRange(clip.time, of: clip.track, at: .zero)
            if index == 0 {
                track.scaleTimeRange(CMTimeRange(start: .zero, duration: clip.time.duration), toDuration: span.duration)
            }
            let rect = CGRect(origin: .zero, size: clip.size).applying(clip.transform).standardized
            let ratio = min(cell.width / rect.width, cell.height / rect.height)
            let offset = CGPoint(x: cell.width * (CGFloat(index) + 0.5) - rect.midX * ratio,
                                 y: cell.height * 0.5 - rect.midY * ratio)
            let transform = clip.transform.concatenating(CGAffineTransform(scaleX: ratio, y: ratio))
                .concatenating(CGAffineTransform(translationX: offset.x, y: offset.y))
            let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
            layer.setTransform(transform, at: .zero)
            layers.append(layer)
        }
        if plan.slowMotion == 1, let audio = try? await result.asset.loadTracks(withMediaType: .audio).first,
           let time = try? await audio.load(.timeRange) {
            let part = CMTimeRangeGetIntersection(time, otherRange: result.time)
            if part.duration.seconds > 0 {
                try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?
                    .insertTimeRange(part, of: audio, at: part.start - result.time.start)
            }
        }
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = span
        instruction.layerInstructions = layers
        let video = AVMutableVideoComposition()
        video.instructions = [instruction]
        video.renderSize = CGSize(width: cell.width * 2, height: cell.height)
        video.frameDuration = CMTime(seconds: 1 / plan.outputFPS, preferredTimescale: 60_000_000)
        let item = AVPlayerItem(asset: composition)
        item.videoComposition = video
        return (item, span.duration.seconds)
    }
}
