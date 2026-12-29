import Foundation

/// One source file. An animation is one item in the queue, with one inference per frame.
public struct ImageWorkload: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let frameCount: Int

    public init(width: Int, height: Int, frameCount: Int = 1) {
        self.width = width
        self.height = height
        self.frameCount = frameCount
    }
}

public struct ImageUpscaleEstimateSummary: Equatable, Sendable {
    public let imageCount: Int
    public let inputMegapixels: Double
    public let seconds: Double
    public let isMeasuredOnThisMac: Bool
    public let fastModelSeconds: Double?
    public let usesOnlyDoubleScale: Bool

    public var suggestsFastModel: Bool {
        guard let fastModelSeconds else { return false }
        return seconds >= 60 && fastModelSeconds * 2 <= seconds
    }
}

public enum ImageUpscaleEstimate {
    public static func durationDescription(seconds: Double) -> String {
        if seconds.isFinite, seconds >= 0, seconds < 60 {
            return seconds < 1 ? "不到 1 秒" : "约 \(Int(seconds.rounded())) 秒"
        }
        return VideoUpscaleEstimate.durationDescription(seconds: seconds)
    }

    /// Estimate inference only. Strength changes the final blend, not the cost of
    /// inference. Display and pixel targets may need different scales in one run.
    public static func summary(
        for workloads: [ImageWorkload],
        options: ProcessingOptions,
        tools: ToolchainStatus? = nil,
        measured: (AIUpscaleCostKey) -> Double?
    ) -> ImageUpscaleEstimateSummary? {
        guard options.imageEngine == .faithful, options.imageAIStrength > 0, options.imageAIStrength <= 1,
              (1...4).contains(options.scale) else { return nil }
        if let pixels = options.imageOutputSizing.customPixels, !(1...32_768).contains(pixels) { return nil }
        if case .display(let target, _) = options.imageOutputSizing, !target.isValid { return nil }

        var byScale: [Int: Double] = [:]
        var imageCount = 0
        var inputMegapixels = 0.0
        for image in workloads {
            guard (1...Int(Int32.max)).contains(image.width), (1...Int(Int32.max)).contains(image.height),
                  image.frameCount > 0 else { continue }
            let plan = ImageTargetPlan.plan(sourceWidth: image.width, sourceHeight: image.height,
                                            sizing: options.imageOutputSizing, scale: options.scale, crop: options.photoAdjustments.crop)
            guard !plan.outputLimitExceeded,
                  !options.photoAdjustments.isActive || (image.frameCount == 1 &&
                    options.photoAdjustments.sizeIssue(width: image.width, height: image.height, plan: plan) == nil)
            else { continue }
            let width = plan.sourceCrop?.width ?? image.width
            let height = plan.sourceCrop?.height ?? image.height
            imageCount += 1
            let frames = Double(image.frameCount)
            inputMegapixels += Double(width) * Double(height) * frames / 1_000_000
            guard let scale = plan.requestedScale else { continue }
            byScale[scale, default: 0] += Double(width) * Double(height) * frames / 1_000_000
        }
        guard !byScale.isEmpty else { return nil }

        let model = options.currentModel
        func cost(_ key: AIUpscaleCostKey) -> (seconds: Double, local: Bool) {
            if let speed = measured(key), speed.isFinite, speed > 0 { return (speed, true) }
            return (VideoUpscaleEstimate.referenceSecondsPerInputMegapixel(for: key), false)
        }
        var seconds = 0.0
        var local = true
        var fastSeconds = 0.0
        let compare = !model.isCustom && options.model != .photoFast
        for (scale, megapixels) in byScale {
            let selected = cost(AIUpscaleCostKey(options: options, scale: scale, tools: tools))
            seconds += megapixels * selected.seconds
            local = local && selected.local
            if compare {
                let fast = cost(AIUpscaleCostKey(options: ProcessingOptions(model: .photoFast, useTTA: options.useTTA),
                                                 scale: scale, tools: tools))
                fastSeconds += megapixels * fast.seconds
            }
        }
        guard seconds > 0, Int(exactly: seconds.rounded()) != nil, Int(exactly: fastSeconds.rounded()) != nil else { return nil }
        return ImageUpscaleEstimateSummary(
            imageCount: imageCount, inputMegapixels: inputMegapixels, seconds: seconds,
            isMeasuredOnThisMac: local, fastModelSeconds: compare ? fastSeconds : nil,
            usesOnlyDoubleScale: byScale.count == 1 && byScale[2] != nil
        )
    }
}
