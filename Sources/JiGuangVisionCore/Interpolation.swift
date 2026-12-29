import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// The interpolation backend. RIFE remains the compatibility default.
public enum InterpolationEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case rife
    case system

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .rife: "RIFE（兼容）"
        case .system: "系统引擎（快）"
        }
    }
    public var summary: String {
        switch self {
        case .rife: "现有 RIFE 4.6，支持 2x 和 4x。"
        case .system: "macOS 15.4 以上 VideoToolbox，支持任意目标帧率，不下载模型。"
        }
    }
}

public enum InterpolationTargetRate: String, CaseIterable, Codable, Identifiable, Sendable {
    case factor
    case fps60
    case fps120

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .factor: "按倍率"
        case .fps60: "到 60 fps"
        case .fps120: "到 120 fps"
        }
    }
    public var requestedFPS: Double? {
        switch self {
        case .factor: nil
        case .fps60: 60
        case .fps120: 120
        }
    }
}

/// Video interpolation and slow-motion settings. Missing fields decode to the
/// RIFE 2x behavior so old settings and recovery records are unchanged.
public struct InterpolationSettings: Codable, Equatable, Sendable {
    public var engine: InterpolationEngine
    public var target: InterpolationTargetRate
    public var slowMotionFactor: Int
    /// Collapse short runs of duplicate animation frames before the system
    /// engine creates intermediate pictures.  RIFE remains unchanged.
    public var deduplicateAnimationFrames: Bool

    public init(
        engine: InterpolationEngine = .rife,
        target: InterpolationTargetRate = .factor,
        slowMotionFactor: Int = 1,
        deduplicateAnimationFrames: Bool = false
    ) {
        self.engine = engine
        self.target = target
        self.slowMotionFactor = slowMotionFactor
        self.deduplicateAnimationFrames = deduplicateAnimationFrames
    }

    private enum CodingKeys: String, CodingKey { case engine, target, slowMotionFactor, deduplicateAnimationFrames }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        engine = try values.decodeIfPresent(InterpolationEngine.self, forKey: .engine) ?? .rife
        target = try values.decodeIfPresent(InterpolationTargetRate.self, forKey: .target) ?? .factor
        slowMotionFactor = try values.decodeIfPresent(Int.self, forKey: .slowMotionFactor) ?? 1
        deduplicateAnimationFrames = try values.decodeIfPresent(Bool.self, forKey: .deduplicateAnimationFrames) ?? false
    }

    public var isSlowMotion: Bool { slowMotionFactor > 1 }
    public var requestedTargetFPS: Double? { target.requestedFPS }

    /// NTSC sources retain their exact 1000/1001 cadence when targeting 60/120.
    public func effectiveTargetFPS(sourceFPS: Double, interpolationFactor: Int) -> Double {
        if let requested = target.requestedFPS {
            let ntsc = abs(sourceFPS - 24000.0 / 1001.0) < 0.01
                || abs(sourceFPS - 30000.0 / 1001.0) < 0.01
                || abs(sourceFPS - 60000.0 / 1001.0) < 0.01
            return ntsc ? requested * 1000.0 / 1001.0 : requested
        }
        return sourceFPS * Double(interpolationFactor)
    }

    public func supportsRIFETarget(sourceFPS: Double, interpolationFactor: Int) -> Bool {
        let ratio = effectiveTargetFPS(sourceFPS: sourceFPS, interpolationFactor: interpolationFactor) / sourceFPS
        let rounded = ratio.rounded()
        return abs(ratio - rounded) <= 1e-9 && [2, 4].contains(Int(rounded))
    }

    public func validationIssue(for mode: TaskMode) -> String? {
        guard mode.performsInterpolation else {
            return nil
        }
        if isSlowMotion {
            guard [2, 4, 8].contains(slowMotionFactor) else { return "慢动作倍率必须是 2x、4x 或 8x" }
            if target != .factor { return "慢动作不能同时指定目标帧率，请选择按倍率" }
            if slowMotionFactor == 8, engine == .rife { return "RIFE 不支持 8x 慢动作，请改用系统引擎" }
            return nil
        }
        // A value restored from a preset is ignored when RIFE is selected.
        // The CLI separately rejects an explicit --dedupe request.
        if engine == .system, !SystemInterpolationEngineAvailability.isSupported {
            return SystemInterpolationEngineAvailability.unavailableReason
        }
        return nil
    }
}

public extension ProcessingOptions {
    var interpolationOutputSuffix: String {
        if interpolationSettings.isSlowMotion { return "SlowMotion-\(interpolationSettings.slowMotionFactor)x" }
        switch interpolationSettings.engine {
        case .rife: return "RIFE-\(interpolationFactor)xFPS"
        case .system:
            if let requested = interpolationSettings.target.requestedFPS {
                return "System-\(Int(requested))FPS"
            }
            return "System-\(interpolationFactor)xFPS"
        }
    }
}

public enum SystemInterpolationEngineAvailability {
    public static var isSupported: Bool {
        guard #available(macOS 15.4, *) else { return false }
        return VTFrameRateConversionConfiguration.isSupported
    }

    public static var unavailableReason: String {
        if #unavailable(macOS 15.4) { return "系统补帧引擎需要 macOS 15.4 或更高版本" }
        return "此 Mac 不支持 VideoToolbox 系统补帧引擎"
    }
}

public struct FrameRateRational: Equatable, Sendable {
    public let numerator: Int64
    public let denominator: Int64

    public init?(numerator: Int64, denominator: Int64) {
        guard numerator > 0, denominator > 0 else { return nil }
        let divisor = Self.gcd(numerator, denominator)
        self.numerator = numerator / divisor
        self.denominator = denominator / divisor
    }

    public static func from(_ value: Double) -> FrameRateRational? {
        guard value.isFinite, value > 0 else { return nil }
        for denominator in 1...1_001 {
            let numerator = Int64((value * Double(denominator)).rounded())
            if numerator > 0, abs(Double(numerator) / Double(denominator) - value) <= max(1e-9, value * 1e-9) {
                return FrameRateRational(numerator: numerator, denominator: Int64(denominator))
            }
        }
        let denominator: Int64 = 1_000_000
        return FrameRateRational(numerator: Int64((value * Double(denominator)).rounded()), denominator: denominator)
    }

    /// A whole multiple of the source rate stays exactly that multiple, so
    /// rounding two unusual rates separately cannot shift the source frames.
    static func targetRate(_ value: Double, sourceRate: FrameRateRational) -> FrameRateRational? {
        guard value.isFinite, value > 0 else { return nil }
        let ratio = value * Double(sourceRate.denominator) / Double(sourceRate.numerator)
        let multiple = ratio.rounded()
        if multiple >= 1, multiple <= 64, abs(ratio - multiple) < 1e-6 {
            return FrameRateRational(numerator: sourceRate.numerator * Int64(multiple), denominator: sourceRate.denominator)
        }
        return from(value)
    }

    /// The time of frame `index` at this rate.
    func time(ofFrame index: Int) -> CMTime {
        guard let timescale = Int32(exactly: numerator) else {
            return CMTime(seconds: Double(index) * Double(denominator) / Double(numerator), preferredTimescale: 600_000)
        }
        return CMTime(value: Int64(index) * denominator, timescale: timescale)
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var x = a, y = b
        while y != 0 { let remainder = x % y; x = y; y = remainder }
        return max(1, x)
    }
}

/// Which output frames a run of source frames owns, on the whole video's timeline.
///
/// Output frame `k` sits at source position `k * step`. A run owns every output
/// whose position is inside its source range, so consecutive runs meet without
/// a gap or an overlap whatever the ratio is.
public struct InterpolationTimelinePlan: Equatable, Sendable {
    public let totalOutputFrameCount: Int
    public let outputStart: Int
    public let outputEnd: Int
    public let sourceRate: FrameRateRational
    public let targetRate: FrameRateRational
    /// Source frames per output frame, in lowest terms.
    private let step: FrameRateRational

    public var outputFrameCount: Int { outputEnd - outputStart }

    public init?(sourceFrameCount: Int, sourceFrameRate: Double, targetFrameRate: Double, chunkFirstFrame: Int = 0, chunkFrameCount: Int? = nil) {
        guard sourceFrameCount > 0, chunkFirstFrame >= 0,
              let sourceRate = FrameRateRational.from(sourceFrameRate),
              let targetRate = FrameRateRational.targetRate(targetFrameRate, sourceRate: sourceRate) else { return nil }
        let stepNumerator = sourceRate.numerator.multipliedReportingOverflow(by: targetRate.denominator)
        let stepDenominator = sourceRate.denominator.multipliedReportingOverflow(by: targetRate.numerator)
        guard !stepNumerator.overflow, !stepDenominator.overflow,
              let step = FrameRateRational(numerator: stepNumerator.partialValue, denominator: stepDenominator.partialValue),
              // Every product below is at most (frames + 1) * the larger term.
              !Int64(sourceFrameCount + 1).multipliedReportingOverflow(by: step.denominator).overflow
        else { return nil }
        let total = Int((Int64(sourceFrameCount) * step.denominator + step.numerator / 2) / step.numerator)
        let endSource = chunkFrameCount.map { chunkFirstFrame + $0 } ?? sourceFrameCount
        guard total > 0, endSource >= chunkFirstFrame, endSource <= sourceFrameCount,
              !Int64(total).multipliedReportingOverflow(by: step.numerator).overflow else { return nil }
        /// The first output at or after a source frame.
        func firstOutput(atSourceFrame frame: Int) -> Int {
            min(total, Int((Int64(frame) * step.denominator + step.numerator - 1) / step.numerator))
        }
        totalOutputFrameCount = total
        outputStart = firstOutput(atSourceFrame: chunkFirstFrame)
        outputEnd = endSource == sourceFrameCount ? total : firstOutput(atSourceFrame: endSource)
        self.sourceRate = sourceRate
        self.targetRate = targetRate
        self.step = step
    }

    public func sourcePosition(forOutputIndex index: Int) -> (left: Int, phaseNumerator: Int64, phaseDenominator: Int64) {
        let numerator = Int64(index) * step.numerator
        return (Int(numerator / step.denominator), numerator % step.denominator, step.denominator)
    }

    public static func outputCount(sourceFrameCount: Int, sourceFrameRate: Double, targetFrameRate: Double) -> Int? {
        InterpolationTimelinePlan(sourceFrameCount: sourceFrameCount, sourceFrameRate: sourceFrameRate, targetFrameRate: targetFrameRate)?.totalOutputFrameCount
    }
}

/// VTFrameProcessor-backed interpolation of a PNG sequence. Source anchors are
/// copied byte-for-byte, while only inserted frames pass through RGhA buffers.
final class SystemFrameRateConversionRunner: @unchecked Sendable {
    private let processor: MediaProcessor

    init(processor: MediaProcessor) { self.processor = processor }

    func interpolate(
        input: URL,
        output: URL,
        sourceFrameCount: Int,
        sourceFrameRate: Double,
        targetFrameRate: Double,
        chunkFirstFrame: Int,
        totalSourceFrameCount: Int,
        hasLeadingContext: Bool,
        ownedFrameCount: Int? = nil,
        onFrame: ((Int, Int) -> Void)? = nil,
        protectedPairPositions: Set<Int> = [],
        timelineFirstFrame: Int? = nil,
        animation: AnimationKeyframes? = nil
    ) async throws {
        guard #available(macOS 15.4, *) else {
            throw ProcessorError.invalidOptions(SystemInterpolationEngineAvailability.unavailableReason)
        }
        guard SystemInterpolationEngineAvailability.isSupported else {
            throw ProcessorError.invalidOptions(SystemInterpolationEngineAvailability.unavailableReason)
        }
        guard sourceFrameCount > 0, totalSourceFrameCount > 0 else { throw ProcessorError.noFrames }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        guard let firstURL = try? frame(numbered: 1, in: input),
              let imageSource = CGImageSourceCreateWithURL(firstURL as CFURL, nil),
              let firstImage = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法读取源帧")
        }
        let width = firstImage.width
        let height = firstImage.height
        guard width <= 8192, height <= 4320 else {
            throw ProcessorError.invalidMedia("系统补帧尺寸上限为 8192×4320")
        }
        guard let configuration = VTFrameRateConversionConfiguration(
            frameWidth: width,
            frameHeight: height,
            usePrecomputedFlow: false,
            qualityPrioritization: .normal,
            revision: VTFrameRateConversionConfiguration.defaultRevision
        ) else { throw ProcessorError.invalidOptions("系统补帧无法建立此尺寸的处理会话") }
        var pixelPool: CVPixelBufferPool?
        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3,
        ]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, pixelAttributes as CFDictionary, &pixelPool)
        let vt = VTFrameProcessor()
        do {
            try vt.startSession(configuration: configuration)
        } catch {
            throw ProcessorError.outputValidationFailed("系统补帧会话启动失败：\(error.localizedDescription)")
        }
        defer { vt.endSession() }
        let plan = InterpolationTimelinePlan(
            sourceFrameCount: totalSourceFrameCount,
            sourceFrameRate: sourceFrameRate,
            targetFrameRate: targetFrameRate,
            chunkFirstFrame: timelineFirstFrame ?? chunkFirstFrame,
            chunkFrameCount: ownedFrameCount ?? sourceFrameCount
        )
        guard let plan else { throw ProcessorError.outputValidationFailed("无法建立系统补帧时间计划") }
        var outputNumber = 1
        var cachedLeftURL: URL?
        var cachedRightURL: URL?
        var cachedLeftBuffer: CVPixelBuffer?
        var cachedRightBuffer: CVPixelBuffer?
        var lastPairLeft: Int?
        var lastPairRight: Int?
        var batchedOutputIndices = Set<Int>()
        let protectedKeyPairs = animation?.pairs(cutAt: Array(protectedPairPositions)) ?? []
        for outputIndex in plan.outputStart..<plan.outputEnd {
            try processor.checkCancellation()
            if batchedOutputIndices.remove(outputIndex) != nil { continue }
            let position = plan.sourcePosition(forOutputIndex: outputIndex)
            if let animation {
                func place(_ index: Int) -> (key: Int, phase: Float) {
                    let position = plan.sourcePosition(forOutputIndex: index)
                    return animation.place(
                        numerator: Int64(position.left) * position.phaseDenominator + position.phaseNumerator,
                        denominator: position.phaseDenominator
                    )
                }
                func picture(_ key: Int) throws -> URL {
                    try frame(numbered: animation.keyPositions[key] + (hasLeadingContext ? 0 : 1), in: input)
                }
                let (key, phase) = place(outputIndex)
                let leftURL = try picture(key)
                if phase == 0 || protectedKeyPairs.contains(key) {
                    try processor.stageBatchInput(from: leftURL, to: output.appendingPathComponent(String(format: "%08d.png", outputNumber)))
                    outputNumber += 1
                    onFrame?(outputNumber - 1, plan.outputFrameCount)
                    continue
                }
                let rightURL = try picture(key + 1)
                if cachedRightURL == leftURL { cachedLeftBuffer = cachedRightBuffer; cachedLeftURL = leftURL }
                if cachedLeftURL != leftURL {
                    cachedLeftBuffer = try decodePixelBuffer(from: leftURL, width: width, height: height, pool: pixelPool)
                    cachedLeftURL = leftURL
                }
                if cachedRightURL != rightURL {
                    cachedRightBuffer = try decodePixelBuffer(from: rightURL, width: width, height: height, pool: pixelPool)
                    cachedRightURL = rightURL
                }
                guard let cachedLeftBuffer, let cachedRightBuffer else {
                    throw ProcessorError.outputValidationFailed("系统补帧无法读取关键画面")
                }
                // Everything between the same two pictures goes in one request.
                var indices = [outputIndex], phases = [phase]
                while let next = indices.last.map({ $0 + 1 }), next < plan.outputEnd {
                    let following = place(next)
                    guard following.key == key, following.phase > 0 else { break }
                    indices.append(next)
                    phases.append(following.phase)
                    batchedOutputIndices.insert(next)
                }
                let first = outputNumber
                outputNumber += indices.count
                try await convertMultiple(
                    sourceBuffer: cachedLeftBuffer, nextBuffer: cachedRightBuffer, phases: phases,
                    destinations: indices.indices.map { output.appendingPathComponent(String(format: "%08d.png", first + $0)) },
                    sourceTime: plan.sourceRate.time(ofFrame: animation.keyFrames[key]),
                    nextTime: plan.sourceRate.time(ofFrame: animation.keyFrames[key + 1]),
                    destinationTimes: indices.map { plan.targetRate.time(ofFrame: $0) },
                    submissionMode: .random, configuration: configuration, processor: vt, pool: pixelPool,
                    outputStartNumber: first, outputTotal: plan.outputFrameCount, onFrame: onFrame
                )
                continue
            }
            let left = max(0, position.left)
            let phase = Float(position.phaseNumerator) / Float(position.phaseDenominator)
            let leftURL = try sourceURL(globalIndex: left, chunkFirstFrame: chunkFirstFrame, sourceFrameCount: sourceFrameCount, input: input, hasLeadingContext: hasLeadingContext)
            let localPair = hasLeadingContext ? left - chunkFirstFrame + 1 : left - chunkFirstFrame
            if position.phaseNumerator != 0, protectedPairPositions.contains(localPair) {
                let destination = output.appendingPathComponent(String(format: "%08d.png", outputNumber))
                outputNumber += 1
                try processor.stageBatchInput(from: leftURL, to: destination)
                lastPairLeft = nil
                lastPairRight = nil
                onFrame?(outputNumber - 1, plan.outputFrameCount)
                continue
            }
            if left >= totalSourceFrameCount - 1 {
                let finalSource = try sourceURL(globalIndex: totalSourceFrameCount - 1, chunkFirstFrame: chunkFirstFrame, sourceFrameCount: sourceFrameCount, input: input, hasLeadingContext: hasLeadingContext)
                let destination = output.appendingPathComponent(String(format: "%08d.png", outputNumber))
                outputNumber += 1
                try processor.stageBatchInput(from: finalSource, to: destination)
                lastPairLeft = nil
                lastPairRight = nil
                onFrame?(outputNumber - 1, plan.outputFrameCount)
                continue
            }
            let rightURL = try sourceURL(globalIndex: left + 1, chunkFirstFrame: chunkFirstFrame, sourceFrameCount: sourceFrameCount, input: input, hasLeadingContext: hasLeadingContext)
            let destination = output.appendingPathComponent(String(format: "%08d.png", outputNumber))
            outputNumber += 1
            if position.phaseNumerator == 0 {
                try processor.stageBatchInput(from: leftURL, to: destination)
                onFrame?(outputNumber - 1, plan.outputFrameCount)
                continue
            }
            if cachedRightURL == leftURL, let previousRightBuffer = cachedRightBuffer {
                cachedLeftURL = leftURL
                cachedLeftBuffer = previousRightBuffer
                cachedRightURL = nil
                cachedRightBuffer = nil
            }
            if cachedLeftURL != leftURL || cachedLeftBuffer == nil {
                cachedLeftURL = leftURL
                cachedLeftBuffer = try decodePixelBuffer(from: leftURL, width: width, height: height, pool: pixelPool)
            }
            if cachedRightURL != rightURL || cachedRightBuffer == nil {
                cachedRightURL = rightURL
                cachedRightBuffer = try decodePixelBuffer(from: rightURL, width: width, height: height, pool: pixelPool)
            }
            guard let cachedLeftBuffer, let cachedRightBuffer else {
                throw ProcessorError.outputValidationFailed("系统补帧无法缓存 RGhA 源帧")
            }
            let submissionMode: VTFrameRateConversionParameters.SubmissionMode
            if let lastPairLeft, let lastPairRight, lastPairLeft == left, lastPairRight == left + 1 {
                submissionMode = .sequentialReferencesUnchanged
            } else if let lastPairLeft, let lastPairRight, lastPairLeft + 1 == left, lastPairRight + 1 == left + 1 {
                submissionMode = .sequential
            } else {
                submissionMode = .random
            }
            let sourceTime = plan.sourceRate.time(ofFrame: left)
            let nextTime = plan.sourceRate.time(ofFrame: left + 1)
            var phases = [phase]
            var destinations = [destination]
            var destinationTimes = [plan.targetRate.time(ofFrame: outputIndex)]
            var nextOutputIndex = outputIndex + 1
            while nextOutputIndex < plan.outputEnd {
                let nextPosition = plan.sourcePosition(forOutputIndex: nextOutputIndex)
                let nextLocalPair = hasLeadingContext ? nextPosition.left - chunkFirstFrame + 1 : nextPosition.left - chunkFirstFrame
                guard nextPosition.left == left, nextPosition.phaseNumerator != 0,
                      !protectedPairPositions.contains(nextLocalPair) else { break }
                let nextDestination = output.appendingPathComponent(String(format: "%08d.png", outputNumber))
                outputNumber += 1
                phases.append(Float(nextPosition.phaseNumerator) / Float(nextPosition.phaseDenominator))
                destinations.append(nextDestination)
                destinationTimes.append(plan.targetRate.time(ofFrame: nextOutputIndex))
                batchedOutputIndices.insert(nextOutputIndex)
                nextOutputIndex += 1
            }
            try await convertMultiple(sourceBuffer: cachedLeftBuffer, nextBuffer: cachedRightBuffer, phases: phases, destinations: destinations, sourceTime: sourceTime, nextTime: nextTime, destinationTimes: destinationTimes, submissionMode: submissionMode, configuration: configuration, processor: vt, pool: pixelPool, outputStartNumber: outputNumber - destinations.count, outputTotal: plan.outputFrameCount, onFrame: onFrame)
            lastPairLeft = left
            lastPairRight = left + 1
        }
        guard outputNumber - 1 == plan.outputFrameCount else {
            throw ProcessorError.outputValidationFailed("系统补帧数量不完整：应为 \(plan.outputFrameCount)，实际为 \(outputNumber - 1)")
        }
    }

    private func sourceURL(globalIndex: Int, chunkFirstFrame: Int, sourceFrameCount: Int, input: URL, hasLeadingContext: Bool) throws -> URL {
        if globalIndex < chunkFirstFrame {
            // The context holds the one frame before the chunk, nothing earlier.
            guard hasLeadingContext, globalIndex == chunkFirstFrame - 1 else { throw ProcessorError.outputValidationFailed("系统补帧缺少分段首帧上下文") }
            return input.appendingPathComponent("00000000.png")
        }
        return try frame(numbered: globalIndex - chunkFirstFrame + 1, in: input)
    }

    private func frame(numbered index: Int, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(String(format: "%08d.png", index))
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProcessorError.outputValidationFailed("系统补帧缺少源帧：\(url.lastPathComponent)")
        }
        return url
    }

    @available(macOS 15.4, *)
    private func convertMultiple(sourceBuffer: CVPixelBuffer, nextBuffer: CVPixelBuffer, phases: [Float], destinations: [URL], sourceTime: CMTime, nextTime: CMTime, destinationTimes: [CMTime], submissionMode: VTFrameRateConversionParameters.SubmissionMode, configuration: VTFrameRateConversionConfiguration, processor: VTFrameProcessor, pool: CVPixelBufferPool?, outputStartNumber: Int, outputTotal: Int, onFrame: ((Int, Int) -> Void)?) async throws {
        guard phases.count == destinations.count, phases.count == destinationTimes.count, !phases.isEmpty else {
            throw ProcessorError.outputValidationFailed("系统补帧批次参数不一致")
        }
        var destinationBuffers: [CVPixelBuffer] = []
        var destinationFrames: [VTFrameProcessorFrame] = []
        for time in destinationTimes {
            guard let buffer = makePixelBuffer(width: configuration.frameWidth, height: configuration.frameHeight, pool: pool),
                  let frame = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: time) else {
                throw ProcessorError.outputValidationFailed("系统补帧无法创建 RGhA 目标帧")
            }
            destinationBuffers.append(buffer)
            destinationFrames.append(frame)
        }
        guard let sourceFrame = VTFrameProcessorFrame(buffer: sourceBuffer, presentationTimeStamp: sourceTime),
              let nextFrame = VTFrameProcessorFrame(buffer: nextBuffer, presentationTimeStamp: nextTime),
              let parameters = VTFrameRateConversionParameters(sourceFrame: sourceFrame, nextFrame: nextFrame, opticalFlow: nil, interpolationPhase: phases, submissionMode: submissionMode, destinationFrames: destinationFrames) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法创建 RGhA 帧")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: ProcessorError.outputValidationFailed("系统补帧失败：\(error.localizedDescription)")) }
                else { continuation.resume() }
            }
        }
        for (offset, buffer) in destinationBuffers.enumerated() {
            try writePNG(buffer: buffer, to: destinations[offset], width: configuration.frameWidth, height: configuration.frameHeight)
            onFrame?(outputStartNumber + offset, outputTotal)
        }
    }

    private func makePixelBuffer(from url: URL, width: Int, height: Int, pool: CVPixelBufferPool?) throws -> CVPixelBuffer? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法解码 PNG：\(url.lastPathComponent)")
        }
        guard let buffer = makePixelBuffer(width: width, height: height, pool: pool) else { return nil }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw ProcessorError.outputValidationFailed("系统补帧无法锁定画面内存")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(buffer), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: address, width: width, height: height, bitsPerComponent: 16, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace, bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法建立颜色转换")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func decodePixelBuffer(from url: URL, width: Int, height: Int, pool: CVPixelBufferPool?) throws -> CVPixelBuffer? {
        var decoded: CVPixelBuffer?
        var failure: Error?
        autoreleasepool {
            do { decoded = try makePixelBuffer(from: url, width: width, height: height, pool: pool) }
            catch { failure = error }
        }
        if let failure { throw failure }
        return decoded
    }

    private func makePixelBuffer(width: Int, height: Int, pool: CVPixelBufferPool? = nil) -> CVPixelBuffer? {
        if let pool {
            var pooled: CVPixelBuffer?
            let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooled)
            return status == kCVReturnSuccess ? pooled : nil
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_64RGBAHalf, attributes as CFDictionary, &buffer)
        return status == kCVReturnSuccess ? buffer : nil
    }

    private func writePNG(buffer: CVPixelBuffer, to url: URL, width: Int, height: Int) throws {
        // Let the provider own the read lock and the buffer. CoreGraphics
        // can retain the image past draw(), so an unowned no-copy Data view
        // would race the next use of a pooled frame.
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw ProcessorError.outputValidationFailed("系统补帧无法锁定画面内存")
        }
        let retained = Unmanaged.passRetained(buffer)
        guard let address = CVPixelBufferGetBaseAddress(buffer),
              let provider = CGDataProvider(dataInfo: retained.toOpaque(), data: address,
                  size: CVPixelBufferGetBytesPerRow(buffer) * height, releaseData: { info, _, _ in
                      guard let info else { return }
                      let frame = Unmanaged<CVPixelBuffer>.fromOpaque(info).takeRetainedValue()
                      CVPixelBufferUnlockBaseAddress(frame, .readOnly)
                  }) else {
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
            retained.release()
            throw ProcessorError.outputValidationFailed("系统补帧无法读取画面内存")
        }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: colorSpace, bitmapInfo: CGBitmapInfo.byteOrder16Little.union(.floatComponents).union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)), provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法恢复 sRGB 颜色")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let outputImage = context.makeImage(), let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法写入 PNG")
        }
        CGImageDestinationAddImage(destination, outputImage, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.outputValidationFailed("系统补帧 PNG 写入失败") }
    }
}
