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
    public var center: CGPoint
    public var left: ComparisonVideoVariant
    public var right: ComparisonVideoVariant

    public init(seconds: Double = 0, scale: Int = 2, center: CGPoint = CGPoint(x: 0.5, y: 0.5),
                left: ComparisonVideoVariant = .init(model: .general),
                right: ComparisonVideoVariant = .init(model: .fidelity)) {
        self.seconds = seconds
        self.scale = scale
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
    }

    /// Seconds are relative to the first displayed frame. Use the same
    /// normalized frame grid as the video processor, including VFR sources.
    package func sample(in probe: MediaProbe) throws -> (frame: Int, x: Int, y: Int, side: Int) {
        try validate()
        guard probe.duration.isFinite, probe.duration > 0, seconds < probe.duration,
              MediaProcessor.videoFrameRateRange.contains(probe.fps),
              MediaProcessor.videoFrameCountRange.contains(probe.frameCount),
              let frame = Int(exactly: floor(seconds * probe.fps + 0.000_001)) else {
            throw ProcessorError.invalidOptions("参考帧时间超出视频范围，请指定小于片长的秒数")
        }
        guard (1...32_768).contains(probe.width), (1...32_768).contains(probe.height) else {
            throw ProcessorError.invalidMedia("无法确定参考帧的画面尺寸")
        }
        let side = min(320, probe.width, probe.height)
        func origin(_ center: CGFloat, _ length: Int) -> Int {
            min(length - side, max(0, Int((center * CGFloat(length) - CGFloat(side) / 2).rounded())))
        }
        return (min(frame, probe.frameCount - 1), origin(center.x, probe.width), origin(center.y, probe.height), side)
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
        let sample = try request.sample(in: probe)
        if let issue = handling.rejection(of: probe.source) { throw ProcessorError.invalidMedia(issue) }
        if handling.keepsColor(of: probe.source.color) {
            throw ProcessorError.invalidOptions("视频超分局部对比需要将 HDR 转换为 SDR")
        }
        let order = handling.deinterlace == .automatic
            ? try await processor.detectedFieldOrder(input, probe: probe, ffmpeg: ffmpeg) : nil
        let chunk = VideoChunkFrameRange(index: 0, firstFrame: sample.frame, frameCount: 1)
        let description = "\(VideoRange.display(Double(sample.frame) / probe.fps)) · 第 \(sample.frame + 1) 帧"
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
                let source = MediaProcessor.videoExtractionSource(input: input, chunk: chunk, probe: probe,
                    fieldOrder: order, handling: settings, allowHardwareDecoding: false)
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
            let base = VideoInputHandling(deinterlace: handling.deinterlace, hdr: handling.hdr)
            let original = try await extract(base, name: "preview-source")
            var sources = [(base, original)]
            func run(_ variant: ComparisonVideoVariant, name: String, label: String) async throws -> URL {
                try processor.checkCancellation()
                progress("生成\(label)：\(variant.title)")
                let settings = VideoInputHandling(deinterlace: base.deinterlace, hdr: base.hdr,
                    denoise: variant.denoise, deblock: variant.deblock, deband: variant.deband)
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
                let options = ProcessingOptions(scale: request.scale, model: variant.model, tileSize: 0,
                                                outputDirectory: directory, useTTA: false, preserveMetadata: false)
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
