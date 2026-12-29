import Foundation

/// One AI upscaling configuration whose speed is measured and estimated.
/// Models that always infer at 4x share a key whatever the requested scale.
public struct AIUpscaleCostKey: Hashable, Sendable {
    public let model: UpscaleModel
    public let customModelName: String?
    public let inferenceScale: Int
    public let usesTTA: Bool
    public let usesCoreML: Bool

    public init(model: UpscaleModel, requestedScale: Int, usesTTA: Bool, usesCoreML: Bool = true) {
        self.init(currentModel: CurrentUpscaleModel(source: .builtin(model)),
                  requestedScale: requestedScale, usesTTA: usesTTA, usesCoreML: usesCoreML)
    }

    public init(currentModel: CurrentUpscaleModel, requestedScale: Int, usesTTA: Bool, usesCoreML: Bool = true) {
        switch currentModel.source {
        case .builtin(let model):
            self.model = model
            self.customModelName = nil
        case .custom(let record):
            self.model = .general
            self.customModelName = record.name
        }
        self.inferenceScale = currentModel.inferenceScale(for: requestedScale)
        self.usesTTA = usesTTA
        self.usesCoreML = usesCoreML && !currentModel.isCustom
    }

    /// With no discovery snapshot, use the bundled Core ML reference speeds.
    init(options: ProcessingOptions, scale: Int, tools: ToolchainStatus?) {
        let nativeScale = options.model.inferenceScale(for: scale)
        let coreML = tools.map { $0.coreMLModelURL(for: options, inferenceScale: nativeScale) != nil } ?? true
        self.init(currentModel: options.currentModel, requestedScale: scale, usesTTA: options.useTTA, usesCoreML: coreML)
    }

    public var storageKey: String {
        let backend = usesCoreML ? "coreml" : "ncnn"
        let name = customModelName.map { "custom-\($0)" } ?? model.rawValue
        return "\(backend)-\(name)-x\(inferenceScale)\(usesTTA ? "-tta" : "")"
    }
}

/// Upscaling time per input megapixel measured during a run.
public struct AIUpscaleCostSample: Sendable, Equatable {
    public let key: AIUpscaleCostKey
    public let secondsPerInputMegapixel: Double

    public init(key: AIUpscaleCostKey, secondsPerInputMegapixel: Double) {
        self.key = key
        self.secondsPerInputMegapixel = secondsPerInputMegapixel
    }
}

/// Frame count and size of one queued video, read from its metadata.
public struct VideoWorkload: Sendable, Equatable {
    public let frameCount: Int
    public let width: Int
    public let height: Int
    /// Zero when it is not known.
    public let duration: Double

    public init(frameCount: Int, width: Int, height: Int, duration: Double = 0) {
        self.duration = duration
        self.frameCount = frameCount
        self.width = width
        self.height = height
    }

    /// The share of the work that a range leaves.
    public func limited(to range: VideoRange?) -> VideoWorkload {
        guard let range, duration.isFinite, duration > 0, frameCount > 0, range.issue(forDuration: duration) == nil
        else { return self }
        let share = (min(duration, range.end ?? duration) - range.start) / duration
        guard share < 1, let frames = Int(exactly: (Double(frameCount) * share).rounded(.towardZero)) else { return self }
        return VideoWorkload(frameCount: max(1, frames), width: width, height: height, duration: duration * share)
    }

    var frameMegapixels: Double {
        Double(max(0, frameCount)) * Double(max(0, width)) * Double(max(0, height)) / 1_000_000
    }
}

/// The AI upscaling time a queue of videos is expected to take, shown before
/// a run so a slow model choice is visible up front.
public struct VideoUpscaleEstimateSummary: Sendable, Equatable {
    public let seconds: Double
    /// False while this Mac has no measurement for the configuration and the
    /// estimate falls back to the reference speed.
    public let isMeasuredOnThisMac: Bool
    /// The same queue with “动漫视频（快速）”, when another model is selected.
    public let fastModelSeconds: Double?
    public let videoCount: Int
    public let frameCount: Int
}

public enum VideoUpscaleEstimate {
    /// M4 reference times, excluding model loading. Keep separate ncnn
    /// estimates for third-party models and machines without compiled models.
    public static func referenceSecondsPerInputMegapixel(for key: AIUpscaleCostKey) -> Double {
        let base: Double
        if key.usesCoreML {
            switch key.model {
            case .photoFast: base = key.inferenceScale == 2 ? 0.16 : 0.26
            case .anime: base = 0.15
            case .animeDetailed: base = 1
            case .fidelity where key.inferenceScale == 2: base = 0.82
            case .fidelity, .general: base = 3.2
            }
        } else {
            switch key.model {
            case .photoFast: base = ReferenceSpeed.photo / (key.inferenceScale == 2 ? 3.2 : 16.4)
            case .fidelity where key.inferenceScale == 2: base = ReferenceSpeed.photo / 3.2
            case .general, .fidelity: base = ReferenceSpeed.photo
            case .animeDetailed: base = ReferenceSpeed.illustration
            case .anime: base = key.inferenceScale >= 4 ? ReferenceSpeed.animeVideoX4 : ReferenceSpeed.animeVideoX2
            }
        }
        return key.usesTTA ? base * 8 : base
    }

    public static func seconds(for workloads: [VideoWorkload], secondsPerInputMegapixel: Double) -> Double {
        workloads.reduce(0) { $0 + $1.frameMegapixels } * max(0, secondsPerInputMegapixel)
    }

    /// Estimates the selected configuration and, unless it already is the
    /// fast animation model, the same queue with that model. `measured`
    /// returns this Mac's recorded speed for a configuration, if any.
    public static func summary(
        for workloads: [VideoWorkload],
        options: ProcessingOptions,
        tools: ToolchainStatus? = nil,
        measured: (AIUpscaleCostKey) -> Double?
    ) -> VideoUpscaleEstimateSummary? {
        let usable = workloads.filter { $0.frameMegapixels > 0 }
        guard !usable.isEmpty else { return nil }
        var frameCount = 0
        for workload in usable {
            let (total, overflow) = frameCount.addingReportingOverflow(workload.frameCount)
            guard !overflow else { return nil }
            frameCount = total
        }
        let key = AIUpscaleCostKey(options: options, scale: options.scale, tools: tools)
        let measuredCost = measured(key)
        let cost = measuredCost ?? referenceSecondsPerInputMegapixel(for: key)
        let estimatedSeconds = seconds(for: usable, secondsPerInputMegapixel: cost)
        guard roundedMinutes(estimatedSeconds) != nil else { return nil }
        var fastSeconds: Double?
        if !options.currentModel.isCustom && options.model != .anime {
            let fastKey = AIUpscaleCostKey(options: ProcessingOptions(model: .anime, useTTA: options.useTTA),
                                           scale: options.scale, tools: tools)
            let fastCost = measured(fastKey) ?? referenceSecondsPerInputMegapixel(for: fastKey)
            let comparison = seconds(for: usable, secondsPerInputMegapixel: fastCost)
            guard roundedMinutes(comparison) != nil else { return nil }
            fastSeconds = comparison
        }
        return VideoUpscaleEstimateSummary(
            seconds: estimatedSeconds,
            isMeasuredOnThisMac: measuredCost != nil,
            fastModelSeconds: fastSeconds,
            videoCount: usable.count,
            frameCount: frameCount
        )
    }

    /// Frame count and size from container metadata, without decoding any
    /// frames. Uses the frame count the container reports, otherwise the
    /// duration times the average frame rate.
    public static func workload(
        for url: URL,
        ffprobe: URL,
        runner: ProcessRunner = ProcessRunner()
    ) async -> VideoWorkload? {
        guard let output = try? await runner.run(
            executable: ffprobe,
            arguments: [
                "-v", "error", "-select_streams", "v:0",
                "-show_entries", "stream=width,height,nb_frames,avg_frame_rate,r_frame_rate,duration:format=duration",
                "-of", "json", url.path,
            ],
            separatesStandardError: true
        ),
            let data = output.data(using: .utf8),
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let stream = (json["streams"] as? [[String: Any]])?.first else { return nil }
        func number(_ value: Any?) -> Double? {
            if let value = value as? NSNumber { return value.doubleValue }
            if let value = value as? String { return Double(value) }
            return nil
        }
        // FFprobe reports dimensions as signed 32-bit integers. Missing or
        // "N/A" frame counts may fall back to duration, unsafe numbers may not.
        guard let width = Int32(exactly: number(stream["width"]) ?? 0), width > 0,
              let height = Int32(exactly: number(stream["height"]) ?? 0), height > 0,
              let reportedFrames = Int(exactly: number(stream["nb_frames"]) ?? 0), reportedFrames >= 0 else { return nil }
        let averageRate = MediaProcessor.parseRate(stream["avg_frame_rate"] as? String ?? "")
        let realRate = MediaProcessor.parseRate(stream["r_frame_rate"] as? String ?? "")
        let streamDuration = number(stream["duration"])
        let formatDuration = number((json["format"] as? [String: Any])?["duration"])
        guard [averageRate, realRate].allSatisfy({ $0 == 0 || MediaProcessor.videoFrameRateRange.contains($0) }),
              [streamDuration, formatDuration].compactMap({ $0 }).allSatisfy({ (0...MediaProcessor.maximumDuration).contains($0) })
        else { return nil }
        let fps = averageRate > 0 ? averageRate : realRate
        let duration = streamDuration ?? formatDuration ?? 0
        let frames = reportedFrames > 0 ? reportedFrames : Int(exactly: (duration * fps).rounded())
        guard let frames, MediaProcessor.videoFrameCountRange.contains(frames) else { return nil }
        return VideoWorkload(frameCount: frames, width: Int(width), height: Int(height), duration: duration)
    }

    private static func roundedMinutes(_ seconds: Double) -> Int? {
        Int(exactly: (seconds / 60).rounded())
    }

    /// "不到 1 分钟", "约 12 分钟", "约 4 小时 30 分", "约 2 天 3 小时".
    public static func durationDescription(seconds: Double) -> String {
        guard seconds >= 60, let minutes = roundedMinutes(seconds) else { return "不到 1 分钟" }
        if minutes < 60 { return "约 \(minutes) 分钟" }
        let hours = minutes / 60, remainingMinutes = minutes % 60
        if hours < 24 {
            return remainingMinutes == 0 ? "约 \(hours) 小时" : "约 \(hours) 小时 \(remainingMinutes) 分"
        }
        let days = hours / 24, remainingHours = hours % 24
        return remainingHours == 0 ? "约 \(days) 天" : "约 \(days) 天 \(remainingHours) 小时"
    }

    /// Per-frame times on 640×360 frames: x4plus 6.48 s, x4plus-anime
    /// 2.03 s, animevideov3 0.21 s at both scales.
    private enum ReferenceSpeed {
        static let photo = 28.0
        static let illustration = 8.8
        static let animeVideoX2 = 0.9
        static let animeVideoX4 = 0.91
    }
}

/// This Mac's measured AI upscaling speeds, keyed by configuration. Isolated
/// UI tests pass nil defaults and keep measurements in memory only.
public final class AIUpscaleCalibrationStore: @unchecked Sendable {
    private static let defaultsKey = "JiGuangVisionMac.aiUpscaleSecondsPerMegapixel.v2"
    private static let timestampsKey = "JiGuangVisionMac.aiUpscaleSampleDates.v1"

    private let defaults: (any SettingsBackend)?
    private let lock = NSLock()
    private let persistenceLock = NSLock()
    private var values: [String: Double]
    private var timestamps: [String: Double]
    private var benchmark: EngineBenchmarkReport?

    public convenience init(defaults: UserDefaults?) {
        self.init(backend: defaults.map(UserDefaultsBackend.init))
    }

    package init(backend: (any SettingsBackend)?) {
        self.defaults = backend
        values = backend?.doubles(forKey: Self.defaultsKey) ?? [:]
        timestamps = backend?.doubles(forKey: Self.timestampsKey) ?? [:]
    }

    @discardableResult
    package func apply(_ report: EngineBenchmarkReport?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard benchmark != report else { return false }
        benchmark = report
        return true
    }

    package var benchmarkReport: EngineBenchmarkReport? {
        lock.lock()
        defer { lock.unlock() }
        return benchmark
    }

    private func cost(for key: AIUpscaleCostKey) -> Double? {
        if let benchmark, (timestamps[key.storageKey] ?? 0) < benchmark.measuredAt.timeIntervalSince1970,
           let speed = benchmark.secondsPerInputMegapixel(for: key) { return speed }
        return values[key.storageKey].flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public func secondsPerInputMegapixel(for key: AIUpscaleCostKey) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return cost(for: key)
    }

    /// Keeps the latest measurement. Returns true when the stored value
    /// changed by more than 1 %, so callers refresh estimates only then.
    @discardableResult
    public func record(_ sample: AIUpscaleCostSample) -> Bool {
        let value = sample.secondsPerInputMegapixel
        guard value.isFinite, value > 0 else { return false }
        lock.lock()
        let previous = cost(for: sample.key)
        guard previous.map({ abs($0 - value) / $0 > 0.01 }) ?? true else {
            lock.unlock()
            return false
        }
        values[sample.key.storageKey] = value
        timestamps[sample.key.storageKey] = Date().timeIntervalSince1970
        lock.unlock()
        // Serialize writes from concurrent jobs and snapshot only after
        // acquiring the writer slot. Settings notifications may read the store.
        persistenceLock.withLock {
            let snapshot = lock.withLock { (values, timestamps) }
            defaults?.set(snapshot.0, forKey: Self.defaultsKey)
            defaults?.set(snapshot.1, forKey: Self.timestampsKey)
        }
        return true
    }
}
