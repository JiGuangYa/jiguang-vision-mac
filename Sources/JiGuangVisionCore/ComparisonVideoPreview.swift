import CoreGraphics
import Foundation

public struct ComparisonVideoVariant: Equatable, Sendable {
    public var model: UpscaleModel
    public var denoise: VideoDenoiseLevel
    public var deblock: Bool
    public var deband: Bool

    public init(model: UpscaleModel, denoise: VideoDenoiseLevel = .off, deblock: Bool = false, deband: Bool = false) {
        self.model = model
        self.denoise = denoise
        self.deblock = deblock
        self.deband = deband
    }

    public var title: String {
        var labels = [model.title, "降噪\(denoise.title)"]
        if deblock { labels.append("去方块") }
        if deband { labels.append("去色带") }
        return labels.joined(separator: " · ")
    }

    public func applying(to options: ProcessingOptions) -> ProcessingOptions {
        var result = options
        result.customModelName = nil
        result.model = model
        result.videoInputHandling.denoise = denoise
        result.videoInputHandling.deblock = deblock
        result.videoInputHandling.deband = deband
        return result
    }
}

public struct ComparisonVideoRequest: Equatable, Sendable {
    public var seconds: Double
    public var scale: Int
    public var useTTA: Bool
    public var tileSize: Int
    public var center: CGPoint
    public var left: ComparisonVideoVariant
    public var right: ComparisonVideoVariant

    public init(seconds: Double = 0, scale: Int = 2, useTTA: Bool = false, tileSize: Int = 0,
                center: CGPoint = CGPoint(x: 0.5, y: 0.5),
                left: ComparisonVideoVariant = .init(model: .general),
                right: ComparisonVideoVariant = .init(model: .fidelity)) {
        self.seconds = seconds
        self.scale = scale
        self.useTTA = useTTA
        self.tileSize = tileSize
        self.center = center
        self.left = left
        self.right = right
    }

    public func validate() throws {
        guard seconds.isFinite, seconds >= 0, seconds <= 1_000_000 else {
            throw ProcessorError.invalidOptions("参考帧时间必须是 0–1000000 之间的有限秒数")
        }
        guard (2...4).contains(scale), (0...1).contains(center.x), (0...1).contains(center.y) else {
            throw ProcessorError.invalidOptions("预览倍率应为 2–4，区域中心横纵坐标应在 0–1 之间")
        }
        guard left != right else {
            throw ProcessorError.invalidOptions("请为两侧选择不同模型或不同的素材清理参数")
        }
        guard tileSize == 0 || (32...32768).contains(tileSize) else {
            throw ProcessorError.invalidOptions("预览分块大小必须为自动或 32–32768")
        }
    }

    /// Select the picture visible at this time on the original timeline.
    /// Resampling to the encoder's CFR clock first can skip a short exposure.
    package func sample(in probe: MediaProbe) throws -> (frame: Int, time: Double, x: Int, y: Int, side: Int) {
        try validate()
        guard probe.duration.isFinite, probe.duration > 0, seconds < probe.duration,
              MediaProcessor.videoFrameRateRange.contains(probe.fps),
              MediaProcessor.videoFrameCountRange.contains(probe.frameCount),
              let estimate = Int(exactly: floor(seconds * probe.fps)) else {
            throw ProcessorError.invalidOptions("参考帧时间超出视频范围，请指定小于片长的秒数")
        }
        guard (1...32_768).contains(probe.width), (1...32_768).contains(probe.height) else {
            throw ProcessorError.invalidMedia("无法确定参考帧的画面尺寸")
        }
        let side = min(320, probe.width, probe.height)
        func origin(_ center: CGFloat, _ length: Int) -> Int {
            min(length - side, max(0, Int((center * CGFloat(length) - CGFloat(side) / 2).rounded())))
        }
        let frame: Int
        let time: Double
        if let timestamps = probe.source.timeline?.timestamps, let first = timestamps.first {
            var lo = 0, hi = timestamps.count
            let target = first + seconds
            while lo < hi {
                let middle = (lo + hi) / 2
                if timestamps[middle] <= target { lo = middle + 1 } else { hi = middle }
            }
            frame = max(0, lo - 1)
            time = timestamps[frame] - first
        } else {
            // Compare in seconds to compensate for rounding in the product
            // without moving an instant just before a boundary into the next frame.
            var index = min(estimate, probe.frameCount - 1)
            if index > 0 && Double(index) / probe.fps > seconds { index -= 1 }
            if index + 1 < probe.frameCount && Double(index + 1) / probe.fps <= seconds { index += 1 }
            frame = index
            time = Double(index) / probe.fps
        }
        return (frame, time, origin(center.x, probe.width), origin(center.y, probe.height), side)
    }

    package func options(for variant: ComparisonVideoVariant, directory: URL) -> ProcessingOptions {
        ProcessingOptions(scale: scale, model: variant.model, tileSize: tileSize,
                          outputDirectory: directory, useTTA: useTTA, preserveMetadata: false)
    }
}

extension MediaProcessor {
    /// Keep the production deinterlacing, orientation, cleanup and color
    /// chain. For VFR only, request the unresampled stream and select by
    /// absolute PTS after the temporal filters have seen their preroll.
    static func comparisonSource(input: URL, frame: Int, probe: MediaProbe,
                                 fieldOrder: VideoFieldOrder?, handling: VideoInputHandling,
                                 geometry: VideoGeometryPlan? = nil) -> (input: [String], filters: [String]) {
        guard let timestamps = probe.source.timeline?.timestamps, timestamps.indices.contains(frame) else {
            let chunk = VideoChunkFrameRange(index: 0, firstFrame: frame, frameCount: 1)
            let source = videoExtractionSource(input: input, chunk: chunk, probe: probe,
                fieldOrder: fieldOrder, handling: handling, allowHardwareDecoding: false, geometry: geometry)
            return (source.input, source.filters)
        }
        var traits = probe.source
        traits.timeline = nil
        let native = MediaProbe(width: probe.width, height: probe.height, fps: probe.fps, duration: probe.duration,
            frameCount: timestamps.count, audioStreamCount: probe.audioStreamCount, videoStartTime: timestamps[0],
            containerStartTime: probe.containerStartTime, source: traits)
        let chunk = VideoChunkFrameRange(index: 0, firstFrame: 0, frameCount: nil)
        let source = videoExtractionSource(input: input, chunk: chunk, probe: native,
            fieldOrder: fieldOrder, handling: handling, allowHardwareDecoding: false, geometry: geometry)
        guard frame > 0 else { return (source.input, source.filters) }
        // Start slightly before this picture and after its predecessor. This
        // avoids ambiguity when FFprobe's six-decimal PTS is rounded up.
        let threshold = timestamps[frame] - min(0.000_1, (timestamps[frame] - timestamps[frame - 1]) / 2)
        let cleaning = handling.denoise != .off || handling.deblock || handling.deband
        let preroll = cleaning ? videoCleanupSeekPreroll : videoChunkSeekPreroll
        let seek = min(threshold - preroll, timestamps[max(0, frame - 2)] - 0.001) - probe.containerStartTime
        let start = seek > 0 ? ["-ss", decimalArgument(seek)] : []
        return (start + source.input, source.filters + ["select=gte(t\\,\(decimalArgument(threshold)))"])
    }
}

extension PreviewComparisonGenerator {
    public static func generateVideo(
        input: URL, request: ComparisonVideoRequest, processor: MediaProcessor,
        handling: VideoInputHandling = VideoInputHandling(), parentDirectory: URL? = nil,
        progress: @escaping @Sendable (String) -> Void
    ) async throws -> PreviewComparison {
        try request.validate()
        try Task.checkCancellation()
        guard input.isFileURL, SupportedMedia.accepts(input, for: .videoUpscale),
              (try? input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw ProcessorError.invalidMedia("请选择本机上可读取的视频文件")
        }
        guard let ffmpeg = ToolLocator.discover().ffmpeg else { throw ProcessorError.missingTools("缺少 FFmpeg") }
        processor.resetCancellation()
        let fingerprint = try VideoSegmentTaskSignature.fingerprint(of: input)
        progress("读取视频时间轴")
        let probe = try await processor.probe(input)
        try processor.checkCancellation()
        let geometry = try await processor.resolveVideoGeometry(input, probe: probe, settings: handling.geometry, ffmpeg: ffmpeg)
        let sample = try request.sample(in: probe.applying(geometry))
        if let geometry { progress(geometry.summary) }
        if let issue = handling.rejection(of: probe.source) { throw ProcessorError.invalidMedia(issue) }
        if handling.keepsColor(of: probe.source.color) {
            throw ProcessorError.invalidOptions("视频超分局部对比需要将 HDR 转换为 SDR")
        }
        let order = handling.deinterlace == .automatic
            ? try await processor.detectedFieldOrder(input, probe: probe, ffmpeg: ffmpeg) : nil
        let description = "\(VideoRange.display(sample.time)) · 第 \(sample.frame + 1) 帧"
            + " · \(sample.side)×\(sample.side) 局部（\(sample.x), \(sample.y)）"
        let parent = parentDirectory ?? FileManager.default.temporaryDirectory
        let root = parent.appendingPathComponent("jgv-preview-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            // Extract *before* inference, on the same absolute timestamps and
            // with the same cleanup preroll as a real chunk. Never rescale.
            func extract(_ settings: VideoInputHandling, name: String) async throws -> URL {
                try processor.checkCancellation()
                let output = root.appendingPathComponent(name + ".png")
                let source = MediaProcessor.comparisonSource(input: input, frame: sample.frame, probe: probe,
                    fieldOrder: order, handling: settings, geometry: geometry)
                let filters = source.filters + ["format=rgb24", "crop=\(sample.side):\(sample.side):\(sample.x):\(sample.y)"]
                let args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + source.input
                    + ["-vf", filters.joined(separator: ","), "-frames:v", "1", "-fps_mode", "passthrough",
                       "-update", "1", "-map_metadata", "-1", output.path]
                _ = try await processor.runner.run(executable: ffmpeg, arguments: args,
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes)
                try processor.checkCancellation()
                guard ComparisonImagePipeline.pixelSize(at: output) == ComparisonPixelSize(width: sample.side, height: sample.side) else {
                    throw ProcessorError.invalidMedia("未能提取指定参考帧，请在时间轴上换一个位置")
                }
                return output
            }

            progress("提取 \(description)")
            let base = VideoInputHandling(deinterlace: handling.deinterlace, hdr: handling.hdr, geometry: handling.geometry)
            let original = try await extract(base, name: "preview-source")
            var sources = [(base, original)]
            func run(_ variant: ComparisonVideoVariant, name: String, label: String) async throws -> URL {
                try processor.checkCancellation()
                progress("生成\(label)：\(variant.title)")
                let settings = VideoInputHandling(deinterlace: base.deinterlace, hdr: base.hdr,
                    denoise: variant.denoise, deblock: variant.deblock, deband: variant.deband, geometry: handling.geometry)
                let inputCrop: URL
                if let existing = sources.first(where: { $0.0 == settings }) {
                    inputCrop = existing.1
                } else {
                    inputCrop = try await extract(settings, name: name + "-source")
                    sources.append((settings, inputCrop))
                }
                try processor.checkCancellation()
                let directory = root.appendingPathComponent(name, isDirectory: true)
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let options = request.options(for: variant, directory: directory)
                let results = try await processor.process(inputs: [inputCrop], mode: .imageUpscale, options: options) { _ in }
                guard let result = results.first else { throw ProcessorError.invalidMedia("预览模型未生成图片") }
                return result
            }
            let left = try await run(request.left, name: "left", label: "左侧")
            let right = try await run(request.right, name: "right", label: "右侧")
            try processor.checkCancellation()
            guard try VideoSegmentTaskSignature.fingerprint(of: input) == fingerprint else {
                throw ProcessorError.invalidMedia("视频在预览期间已更改，请重新选择参考帧")
            }
            for (_, url) in sources.dropFirst() { try manager.removeItem(at: url) }
            try processor.checkCancellation()
            return PreviewComparison(inputName: input.lastPathComponent, cropKind: description, originalURL: original,
                leftURL: left, rightURL: right, leftModel: request.left.model, rightModel: request.right.model,
                workingDirectory: root, video: request)
        } catch {
            try? manager.removeItem(at: root)
            try processor.rethrowIfCancelled(error)
            throw error
        }
    }
}
