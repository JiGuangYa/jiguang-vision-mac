import Accelerate
import CoreGraphics
import Foundation
import os

/// Read-ahead can report tiles while VideoToolbox is still processing the
/// previous pair. Combine both fractions monotonically, including retries.
package struct VideoStreamProgress: Sendable {
    private struct State: Sendable {
        var inferred = 0.0
        var generated = 0.0
        var coalescer = PercentProgressCoalescer()
        var delivering = false
        var pending: ProgressUpdate?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let stage: String
    let start: Double
    let span: Double
    let progress: MediaProcessor.ProgressHandler

    package init(stage: String, start: Double, span: Double, progress: @escaping MediaProcessor.ProgressHandler) {
        self.stage = stage
        self.start = start
        self.span = span
        self.progress = progress
    }

    package func inferred(_ frames: Double, total: Int, interpolates: Bool) {
        update(detail: "Core ML · 已处理 \(Int(frames))/\(total) 帧") { value in
            value.inferred = min(1, frames / Double(max(1, total))) * (interpolates ? 0.75 : 1)
        }
    }

    package func generated(_ frames: Int, total: Int, upscales: Bool) {
        update(detail: "已生成 \(frames)/\(total) 帧") { value in
            value.generated = min(1, Double(frames) / Double(max(1, total))) * (upscales ? 0.25 : 1)
        }
    }

    private func update(detail: String, change: @Sendable (inout State) -> Void) {
        // Only one caller drains updates. Coalesce while a callback is busy,
        // and never invoke arbitrary client code under the state lock.
        var next: ProgressUpdate? = state.withLock { value in
            change(&value)
            guard let percent = value.coalescer.consume(reportedPercent: (value.inferred + value.generated) * 100) else { return nil }
            let event = ProgressUpdate(fraction: start + span * 0.89 * percent / 100, stage: stage,
                                       detail: String(format: "%.1f%% · ", percent) + detail)
            if value.delivering {
                value.pending = event
                return nil
            }
            value.delivering = true
            return event
        }
        while let event = next {
            progress(event)
            next = state.withLock { value in
                defer { value.pending = nil }
                value.delivering = value.pending != nil
                return value.pending
            }
        }
    }
}

/// One decision per job, before any segment file is created. The override
/// keeps the previous lossless path available for diagnosis and comparisons.
package enum VideoFrameRoute: Equatable, Sendable {
    case pictures(reason: String?)
    case system
    case coreML(URL)

    package static func choose(
        mode: TaskMode, options: ProcessingOptions, tools: ToolchainStatus, color: VideoColorTraits,
        disableStreaming: Bool = ProcessInfo.processInfo.environment["JGV_DISABLE_COREML_VIDEO_STREAM"] == "1"
    ) -> Self {
        let interpolation = options.interpolationSettings
        if mode == .videoInterpolate {
            return options.videoInputHandling.hdr == .keep && interpolation.engine == .system && !interpolation.deduplicateAnimationFrames
                ? .system : .pictures(reason: nil)
        }
        let scale = options.currentModel.inferenceScale(for: options.scale)
        guard let model = tools.coreMLModelURL(for: options, inferenceScale: scale) else {
            return .pictures(reason: "外部超分工具需要读取图片序列")
        }
        if disableStreaming { return .pictures(reason: "已通过环境设置关闭 Core ML 视频直连") }
        if mode.performsInterpolation {
            if interpolation.engine != .system { return .pictures(reason: "RIFE 补帧需要读取图片序列") }
            if interpolation.deduplicateAnimationFrames { return .pictures(reason: "动画去重复帧需要回看整段关键画面") }
            if color.mayCarryAlpha { return .pictures(reason: "透明视频的系统补帧需要保留预乘透明通道") }
        }
        return .coreML(model)
    }

    var isDirect: Bool {
        if case .pictures = self { return false }
        return true
    }
}

extension VideoColorTraits {
    // Some sources (paletted video in particular) can be transparent without
    // an explicit alpha plane. Never treat RGBX padding as a matte.
    var mayCarryAlpha: Bool {
        pixelFormat == "pal8" || ["rgba", "bgra", "argb", "abgr", "gbrap", "yuva", "ya", "ayuv", "vuya", "uyva"]
            .contains(where: pixelFormat.hasPrefix)
    }
}

extension CoreMLUpscaleRunner {
    static func inferVideoFrame(
        rgba: Data, width: Int, height: Int, hasAlpha: Bool, modelURL: URL, scale: Int, useTTA: Bool,
        checkCancellation: @Sendable () throws -> Void, progress: @Sendable (Double) -> Void
    ) async throws -> (image: CoreMLUpscaleImage, seconds: Double) {
        // FFmpeg has already applied the matrix, transfer and range conversion.
        // Treat the bytes as straight RGB(A), without another colour transform.
        let image = CoreMLUpscaleImage(width: width, height: height,
            space: CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB(),
            hasAlpha: hasAlpha, rgba: rgba)
        return try await shared.infer(image, modelURL: modelURL, expectedScale: scale, useTTA: useTTA,
                                      checkCancellation: checkCancellation, progress: progress)
    }
}

/// An immutable, per-job transform. It holds neither a network nor any pixels.
/// All predictions go through the same actor, model cache and tile loop as photos.
package struct VideoCoreMLStream: Sendable {
    let width: Int
    let height: Int
    let modelURL: URL
    let inferenceScale: Int
    let requestedScale: Int
    let useTTA: Bool
    let hasAlpha: Bool
    let interpolates: Bool
    let costKey: AIUpscaleCostKey

    package var inputBytes: Int { width * height * 4 }
    var pipeScale: Int { interpolates ? requestedScale : inferenceScale }

    package init(probe: MediaProbe, model: URL, options: ProcessingOptions, interpolates: Bool) throws {
        width = probe.width
        height = probe.height
        modelURL = model
        inferenceScale = options.currentModel.inferenceScale(for: options.scale)
        requestedScale = options.scale
        hasAlpha = probe.source.color.mayCarryAlpha
        useTTA = options.useTTA
        self.interpolates = interpolates
        costKey = AIUpscaleCostKey(currentModel: options.currentModel, requestedScale: inferenceScale,
                                  usesTTA: useTTA, usesCoreML: true)
        guard Self.canAllocate(width: width, height: height, scale: max(inferenceScale, requestedScale)) else {
            throw ProcessorError.invalidMedia("超分画面过大，请降低放大倍率或先缩小视频尺寸")
        }
    }

    // Bound the largest single RGBA canvas before allocating any frame or
    // launching the encoder probe. Covers UHD and DCI 4K even at native 4×.
    package static func canAllocate(width: Int, height: Int, scale: Int) -> Bool {
        (2...4).contains(scale) && width > 0 && height > 0
            && max(width, height) <= 32_768 / scale
            && width <= (16_384 * 9_216) / height / scale / scale
    }

    func infer(_ pixels: Data, pipes: DirectPipePair, progress: @Sendable (Double) -> Void) async throws -> (rgba: Data, seconds: Double) {
        guard pixels.count == inputBytes else { throw ProcessorError.outputValidationFailed("解码画面不完整") }
        let result = try await CoreMLUpscaleRunner.inferVideoFrame(
            rgba: pixels, width: width, height: height, hasAlpha: hasAlpha, modelURL: modelURL,
            scale: inferenceScale, useTTA: useTTA, checkCancellation: { try pipes.check() }, progress: progress
        )
        try pipes.check()
        // With interpolation, VT must see the chosen size. Without it FFmpeg
        // applies the usual Lanczos resize as part of the encode filter.
        if pipeScale == inferenceScale { return (result.image.rgba, result.seconds) }
        let resized = try autoreleasepool {
            try Self.resize(result.image, width: width * pipeScale, height: height * pipeScale)
        }
        return (resized, result.seconds)
    }

    private static func resize(_ image: CoreMLUpscaleImage, width: Int, height: Int) throws -> Data {
        var resized = Data(count: width * height * 4)
        let scheduling = QueueExecutionPolicy.current.allowsOverlap ? 0 : kvImageDoNotTile
        let status = image.rgba.withUnsafeBytes { source in
            resized.withUnsafeMutableBytes { target in
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress!),
                    height: UInt(image.height), width: UInt(image.width), rowBytes: image.width * 4)
                var output = vImage_Buffer(data: target.baseAddress!, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                // Channel-independent Lanczos resampling of four 8-bit planes.
                return vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(kvImageHighQualityResampling | scheduling))
            }
        }
        guard status == kvImageNoError else { throw ProcessorError.outputValidationFailed("系统补帧前无法缩放到目标倍率") }
        return resized
    }

    /// A single writer overlaps the next inference. At 4K input and above,
    /// drain the previous canvas before constructing another one.
    func run(pipes: DirectPipePair, progress: @escaping @Sendable (Double) -> Void) async throws -> DirectInterpolationPipeline.Result {
        let overlap = QueueExecutionPolicy.current.allowsOverlap
        var writing: Task<Void, Error>?
        var count = 0
        var seconds = 0.0
        do {
            while let pixels = try await pipes.read(byteCount: inputBytes) {
                let index = count
                let frame = try await infer(pixels, pipes: pipes) { progress(Double(index) + $0) }
                try await writing?.value
                try pipes.check()
                let rgba = frame.rgba
                if !overlap || rgba.count >= 96 * 1_024 * 1_024 {
                    try await pipes.write { _ in rgba }
                } else {
                    QueueExecutionPolicy.observe?(.asyncWrite, 1)
                    writing = Task { try await pipes.write { _ in rgba } }
                }
                seconds += frame.seconds
                count += 1
            }
            if let failure = try await pipes.decoderFailure() { throw failure }
            guard count > 0 else { throw ProcessorError.noFrames }
            try await writing?.value
            try await pipes.finishEncoding()
            return .init(sourceFrameCount: count, outputFrameCount: count, cutCount: 0,
                         trailingSceneSignature: nil, inferenceSeconds: seconds)
        } catch {
            pipes.stop()
            _ = await writing?.result
            throw error
        }
    }

    func report(seconds: Double, frames: Int, fraction: Double, stage: String, progress: MediaProcessor.ProgressHandler) {
        let cost = seconds / (Double(width) * Double(height) * Double(frames) / 1_000_000)
        guard cost.isFinite, cost > 0 else { return }
        let detail = String(format: "Core ML · 推理 %.2f 秒（%.3f 秒/MP）", seconds, cost)
        progress(ProgressUpdate(fraction: fraction, stage: stage, detail: detail,
            aiCostSample: AIUpscaleCostSample(key: costKey, secondsPerInputMegapixel: cost)))
    }
}
