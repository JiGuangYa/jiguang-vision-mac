import Accelerate
import CoreGraphics
import Foundation
import os

/// Read-ahead can report tiles while VideoToolbox is still processing the
/// previous pair. Combine both fractions monotonically, including retries.
struct VideoStreamProgress: Sendable {
    private struct State: Sendable {
        var inferred = 0.0
        var generated = 0.0
        var coalescer = PercentProgressCoalescer()
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    let stage: String
    let start: Double
    let span: Double
    let progress: MediaProcessor.ProgressHandler

    func inferred(_ frames: Double, total: Int, interpolates: Bool) {
        state.withLock { value in
            value.inferred = min(1, frames / Double(max(1, total))) * (interpolates ? 0.75 : 1)
            emit(&value, detail: "Core ML · 已处理 \(Int(frames))/\(total) 帧")
        }
    }

    func generated(_ frames: Int, total: Int, upscales: Bool) {
        state.withLock { value in
            value.generated = min(1, Double(frames) / Double(max(1, total))) * (upscales ? 0.25 : 1)
            emit(&value, detail: "已生成 \(frames)/\(total) 帧")
        }
    }

    private func emit(_ value: inout State, detail: String) {
        guard let percent = value.coalescer.consume(reportedPercent: (value.inferred + value.generated) * 100) else { return }
        progress(ProgressUpdate(fraction: start + span * 0.89 * percent / 100, stage: stage,
                                detail: String(format: "%.1f%% · ", percent) + detail))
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
struct VideoCoreMLStream: Sendable {
    let width: Int
    let height: Int
    let modelURL: URL
    let inferenceScale: Int
    let requestedScale: Int
    let useTTA: Bool
    let hasAlpha: Bool
    let interpolates: Bool
    let costKey: AIUpscaleCostKey

    var inputBytes: Int { width * height * 4 }
    var pipeScale: Int { interpolates ? requestedScale : inferenceScale }

    init(probe: MediaProbe, model: URL, options: ProcessingOptions, interpolates: Bool) throws {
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
        let scale = max(inferenceScale, requestedScale)
        guard width > 0, height > 0, (2...4).contains(scale), width <= Int.max / 4 / height / scale / scale else {
            throw ProcessorError.invalidMedia("视频尺寸过大，无法分配超分画面内存")
        }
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
        let status = image.rgba.withUnsafeBytes { source in
            resized.withUnsafeMutableBytes { target in
                var input = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: source.baseAddress!),
                    height: UInt(image.height), width: UInt(image.width), rowBytes: image.width * 4)
                var output = vImage_Buffer(data: target.baseAddress!, height: UInt(height), width: UInt(width), rowBytes: width * 4)
                // Channel-independent Lanczos resampling of four 8-bit planes.
                return vImageScale_ARGB8888(&input, &output, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard status == kvImageNoError else { throw ProcessorError.outputValidationFailed("系统补帧前无法缩放到目标倍率") }
        return resized
    }

    /// A single writer overlaps the next inference. At 4K input and above,
    /// drain the previous canvas before constructing another one.
    func run(pipes: DirectPipePair, progress: @escaping @Sendable (Double) -> Void) async throws -> DirectInterpolationPipeline.Result {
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
                if rgba.count >= 96 * 1_024 * 1_024 {
                    try await pipes.write { _ in rgba }
                } else {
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
