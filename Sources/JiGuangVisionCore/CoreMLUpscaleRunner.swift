import CoreGraphics
import CoreML
import Foundation
import os

/// All processors (including preview, video chunks and parallel image groups)
/// share a serial prediction lane. Only immutable decoded pixels and completed
/// canvases cross the actor boundary. Core ML chooses ANE, GPU or CPU per op.
package actor CoreMLUpscaleRunner {
    static let shared = CoreMLUpscaleRunner()
    private var cache: [Network] = []
    private var preparingModel = false
    // Only native stills and their benchmark opt in. Keep single-tile
    // prediction for other callers, including the shared video lane.
    @TaskLocal private static var photoBatching = false
    package static let memoryRecovered = Notification.Name("JiGuangVision.CoreML.memoryRecovered")
    private static let memory = OSAllocatedUnfairLock(initialState: (epoch: UInt64(0), constrained: false))
    private let preparation = DispatchQueue(label: "JiGuangVision.CoreML.prepare", qos: .userInitiated)
    private let composition = DispatchQueue(label: "JiGuangVision.CoreML.compose", qos: .userInitiated)
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical])

    private init() {
        pressure.setEventHandler { [weak pressure] in
            guard let event = pressure?.data else { return }
            // Invalidate a debounce or a load immediately, even while the
            // actor is finishing a synchronous prediction.
            let constrained = event.contains(.warning) || event.contains(.critical)
            Self.setMemoryConstrained(constrained)
        }
        pressure.resume()
    }

    private func purge() { cache.removeAll() }

    @discardableResult
    package static func setMemoryConstrained(_ constrained: Bool) -> Task<Void, Never>? {
        memory.withLock {
            $0.constrained = constrained
            if constrained { $0.epoch &+= 1 }
        }
        if constrained { return Task { await shared.purge() } }
        NotificationCenter.default.post(name: memoryRecovered, object: nil)
        return nil
    }

    package static func releaseModels() async {
        memory.withLock { $0.epoch &+= 1 }
        await shared.purge()
    }

    private var loadedURLs: [URL] { cache.map(\.url) }

    package static func cachedModels() async -> [URL] { await shared.loadedURLs }

    /// Called by a background-priority view task. A cancelled selection or
    /// memory warning can never repopulate the LRU after the synchronous load.
    package static func prewarm(_ url: URL, delay: Duration = .seconds(2)) async throws {
        let runner = shared
        let state = memory.withLock { $0 }
        let start = PhotoPerformance.now
        PhotoPerformance.record("prewarmRequested", seconds: 0)
        do {
            guard !state.constrained else { throw CancellationError() }
            try await Task.sleep(for: delay)
            try await runner.prime(url, epoch: state.epoch)
            PhotoPerformance.record("prewarmReady", since: start)
        } catch {
            let pressure = memory.withLock { $0.constrained || $0.epoch != state.epoch }
            let reason = pressure ? "prewarmPressure" : (error is CancellationError ? "prewarmCancelled" : "prewarmFailed")
            PhotoPerformance.record(reason, since: start)
            throw error
        }
    }

    // Transfer a freshly created network exactly once to the prediction
    // actor. Loading another model must not block a foreground render.
    private nonisolated static func loadOffActor(_ url: URL) async throws -> sending Network {
        try Task.checkCancellation()
        return try autoreleasepool { try Network(url: url) }
    }

    private func prime(_ url: URL, epoch: UInt64) async throws {
        @Sendable func check() throws {
            try Task.checkCancellation()
            guard Self.memory.withLock({ $0.epoch == epoch && !$0.constrained }) else { throw CancellationError() }
        }
        try check()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProcessorError.missingTools("尚未找到要预热的 Core ML 模型")
        }
        // A superseded selection may still be inside MLModel's synchronous
        // initializer. Its reservation is released as soon as it returns.
        while preparingModel {
            try await Task.sleep(for: .milliseconds(100))
            try check()
        }
        if cache.contains(where: { $0.url == url }) {
            _ = try network(at: url)
            return
        }
        preparingModel = true
        defer { preparingModel = false }
        if cache.count == 2 { cache.removeFirst() }
        let loaded = try await Self.loadOffActor(url)
        try check()
        guard !cache.contains(where: { $0.url == url }) else { return }
        cache.append(loaded)
        do {
            // Force deferred compilation and the first prediction as well.
            let tile = CoreMLUpscaleImage(width: 16, height: 16, space: CGColorSpaceCreateDeviceRGB(),
                                          hasAlpha: false, rgba: Data(repeating: 128, count: 16 * 16 * 4))
            _ = try infer(tile, modelURL: url, expectedScale: loaded.scale, useTTA: false,
                          checkCancellation: check, progress: { _ in })
            try check()
        } catch {
            cache.removeAll { $0.url == url }
            throw error
        }
    }

    private struct Network {
        let url: URL
        let model: MLModel
        let width: Int, height: Int, scale: Int
        let outputShape: [NSNumber]
        // CPU preparation and synchronous prediction alternate input banks.
        let inputs: [OSAllocatedUnfairLock<MLMultiArray>]

        init(url: URL) throws {
            self.url = url
            let config = MLModelConfiguration()
            config.computeUnits = .all
            config.allowLowPrecisionAccumulationOnGPU = true
            let model = try MLModel(contentsOf: url, configuration: config)
            self.model = model
            let description = model.modelDescription
            func shape(_ feature: MLFeatureDescription?) throws -> [NSNumber] {
                guard let array = feature?.multiArrayConstraint, array.dataType == .float16,
                      array.shape.count == 4, array.shape[0] == 1, array.shape[1] == 3,
                      array.shape[2].intValue > 0, array.shape[3].intValue > 0 else {
                    throw ProcessorError.missingTools("Core ML 超分模型需要 NCHW RGB FP16 张量：\(url.lastPathComponent)")
                }
                return array.shape
            }
            let inputShape = try shape(description.inputDescriptionsByName["input"])
            outputShape = try shape(description.outputDescriptionsByName["output"])
            width = inputShape[3].intValue
            height = inputShape[2].intValue
            let w = outputShape[3].intValue, h = outputShape[2].intValue
            scale = w / width
            guard (2...4).contains(scale), w % width == 0, h % height == 0, h / height == scale else {
                throw ProcessorError.missingTools("Core ML 超分模型输出倍率无效：\(url.lastPathComponent)")
            }
            inputs = try (0..<2).map { _ in
                OSAllocatedUnfairLock(uncheckedState: try MLMultiArray(shape: inputShape, dataType: .float16))
            }
        }

        func inputBanks(batch: Int) throws -> [OSAllocatedUnfairLock<MLMultiArray>] {
            guard batch > 1 else { return inputs }
            let shape: [NSNumber] = [1, 3, NSNumber(value: height), NSNumber(value: width)]
            return try inputs + (2..<(2 * batch)).map { _ in
                OSAllocatedUnfairLock(uncheckedState: try MLMultiArray(shape: shape, dataType: .float16))
            }
        }
    }

    private func network(at url: URL) throws -> Network {
        if let index = cache.firstIndex(where: { $0.url == url }) {
            let network = cache.remove(at: index)
            cache.append(network)
            return network
        }
        // Count an in-flight background load against the same two slots.
        if cache.count >= (preparingModel ? 1 : 2) { cache.removeFirst() }
        let network: Network
        do { network = try Network(url: url) }
        catch { throw ProcessorError.missingTools("无法加载 Core ML 超分模型 \(url.lastPathComponent)：\(error.localizedDescription)") }
        cache.append(network)
        return network
    }

    func infer(
        _ image: CoreMLUpscaleImage, modelURL: URL, expectedScale: Int, useTTA: Bool,
        checkCancellation: @Sendable () throws -> Void, progress: @Sendable (Double) -> Void
    ) throws -> (image: CoreMLUpscaleImage, seconds: Double) {
        try checkCancellation()
        defer { if Self.memory.withLock({ $0.constrained }) { purge() } }
        PhotoPerformance.record(cache.contains { $0.url == modelURL } ? "cacheHit" : "cacheMiss", seconds: 0)
        let loading = PhotoPerformance.now
        let network = try network(at: modelURL)
        PhotoPerformance.record("load", since: loading)
        let scale = network.scale
        guard scale == expectedScale else {
            throw ProcessorError.missingTools("Core ML 模型实际倍率 \(scale)× 与预期 \(expectedScale)× 不符")
        }
        try checkCancellation()
        let processing = PhotoPerformance.now
        let canvas = OSAllocatedUnfairLock(initialState: (image: try image.canvas(scale: scale), sums: [Float]()))
        // Transposed passes also need to fit a rectangular model's shorter axis.
        let side = min(network.width, network.height)
        let tiles = CoreMLTilePlan(width: image.width, height: image.height,
                                   tileWidth: useTTA ? side : network.width,
                                   tileHeight: useTTA ? side : network.height).tiles
        let passes = useTTA ? 8 : 1
        let count = tiles.count * passes
        let overlap = QueueExecutionPolicy.current.allowsOverlap
        let batch = overlap && Self.photoBatching && !useTTA && count >= 4 && network.width == 512 && network.height == 512
            && network.scale == 2 && modelURL.deletingPathExtension().lastPathComponent == "span-photo-x2" ? 4 : 1
        let inputs = try network.inputBanks(batch: batch)
        @Sendable func prepare(_ first: Int) {
            for index in first..<min(first + batch, count) {
                inputs[index % inputs.count].withLockUnchecked { input in
                    CoreMLUpscalePixels.prepare(input, image: image, tile: tiles[index / passes], transform: index % passes)
                    if index == 0 && image.cameraRGB16 { PhotoPerformance.record("cameraRGB16ToFloat16", seconds: 0) }
                }
            }
        }

        var seconds = 0.0
        let pending = DispatchGroup()
        let writing = DispatchGroup()
        defer { pending.wait(); writing.wait() }
        if overlap { prepare(0) }
        for first in stride(from: 0, to: count, by: batch) {
            try checkCancellation()
            pending.wait()
            let end = min(count, first + batch)
            if !overlap {
                // Stay on the caller's utility lane, with no speculative tile
                // preparation or composition on the interactive queues.
                prepare(first)
            } else if end < count {
                preparation.async(group: pending) { prepare(end) }
            }
            try autoreleasepool {
                // Do not recycle this bank until the synchronous batch returns.
                // Only output tensors are handed to the composition queue.
                let features = try (first..<end).map { index in
                    try inputs[index % inputs.count].withLockUnchecked { input in
                        try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: input)])
                    }
                }
                let results: [any MLFeatureProvider]
                QueueExecutionPolicy.observe?(.prediction, features.count)
                if features.count == 1 {
                    let start = PhotoPerformance.now
                    results = [try network.model.prediction(from: features[0])]
                    seconds += PhotoPerformance.now - start
                } else {
                    let provider = MLArrayBatchProvider(array: features)
                    let start = PhotoPerformance.now
                    let predictions = try network.model.predictions(fromBatch: provider)
                    seconds += PhotoPerformance.now - start
                    guard predictions.count == features.count else {
                        throw ProcessorError.outputValidationFailed("Core ML 未返回全部图片分块")
                    }
                    results = (0..<predictions.count).map { predictions.features(at: $0) }
                }
                // Retain at most one completed batch alongside the next
                // prediction. The serial queue keeps TTA in strict pass order.
                writing.wait()
                for (offset, result) in results.enumerated() {
                    try checkCancellation()
                    let index = first + offset
                    let tile = tiles[index / passes], transform = index % passes
                    guard let output = result.featureValue(for: "output")?.multiArrayValue,
                          output.dataType == .float16, output.shape == network.outputShape else {
                        throw ProcessorError.outputValidationFailed("Core ML 超分模型返回的张量与模型描述不符")
                    }
                    let tensor = OSAllocatedUnfairLock(uncheckedState: output)
                    let compose: @Sendable () -> Void = {
                        autoreleasepool {
                            tensor.withLockUnchecked { output in
                                canvas.withLockUnchecked { target in
                                    if useTTA && transform == 0 {
                                        target.sums = [Float](repeating: 0, count: tile.x.count * tile.y.count * scale * scale * 3)
                                    }
                                    CoreMLUpscalePixels.write(output, tile: tile, transform: transform, scale: scale,
                                        width: target.image.width, rgba: &target.image.rgba, sums: &target.sums)
                                }
                            }
                        }
                    }
                    if overlap { composition.async(group: writing, execute: compose) }
                    else { compose() }
                }
            }
            progress(Double(end) / Double(count))
        }
        writing.wait()
        try checkCancellation()
        PhotoPerformance.record("stitch", seconds: PhotoPerformance.now - processing - seconds)
        PhotoPerformance.record("prediction", seconds: seconds)
        return (canvas.withLock { $0.image }, seconds)
    }

    /// One warm-up, then four real tiles in one render. Charge the same
    /// interior pixels as a large image (two 16-pixel halos per axis).
    static func benchmark(_ url: URL, scale: Int) async throws -> EngineBenchmarkReport.Measurement {
        try await $photoBatching.withValue(true) { try await shared.measure(url, scale: scale) }
    }

    /// A first-ever system compilation can take seconds. Let a foreground
    /// render take the other model slot immediately, even if the OS is still
    /// completing a cancelled benchmark's synchronous initializer. The loader
    /// retains its reservation until it returns and cannot publish after cancel.
    private func prepareForBenchmark(_ url: URL) async throws {
        while preparingModel && !cache.contains(where: { $0.url == url }) {
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        guard !cache.contains(where: { $0.url == url }) else { return }
        let completion = OSAllocatedUnfairLock<CheckedContinuation<Void, Error>?>(initialState: nil)
        @Sendable func takeWaiter() -> CheckedContinuation<Void, Error>? {
            completion.withLock { pending in
                defer { pending = nil }
                return pending
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                let registered = completion.withLock { pending in
                    guard !Task.isCancelled else { return false }
                    pending = waiter
                    return true
                }
                guard registered else { return waiter.resume(throwing: CancellationError()) }
                preparingModel = true
                if cache.count == 2 { cache.removeFirst() }
                Task(priority: .utility) {
                    defer { preparingModel = false }
                    guard completion.withLock({ $0 != nil }) else { return }
                    do {
                        PhotoPerformance.record("benchmarkLoadStart", seconds: 0)
                        let loaded = try await Self.loadOffActor(url)
                        guard let ready = takeWaiter() else { return }
                        if !cache.contains(where: { $0.url == url }) { cache.append(loaded) }
                        ready.resume()
                    } catch {
                        takeWaiter()?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            takeWaiter()?.resume(throwing: CancellationError())
        }
    }

    private func measure(_ url: URL, scale: Int) async throws -> EngineBenchmarkReport.Measurement {
        try Task.checkCancellation()
        defer { if Self.memory.withLock({ $0.constrained }) { purge() } }
        while !cache.contains(where: { $0.url == url }) {
            try await prepareForBenchmark(url)
            try Task.checkCancellation()
        }
        let network = try network(at: url)
        let width = network.width - 32, height = network.height - 32
        guard (1...1024).contains(width), (1...1024).contains(height) else {
            throw ProcessorError.invalidMedia("基准模型分块尺寸无效")
        }
        func predict(_ side: Int) throws -> (image: CoreMLUpscaleImage, seconds: Double) {
            let w = width * side, h = height * side
            var bytes = Data(count: w * h * 4)
            bytes.withUnsafeMutableBytes { raw in
                let pixels = raw.bindMemory(to: UInt8.self)
                for y in 0..<h {
                    for x in 0..<w {
                        let offset = (y * w + x) * 4
                        pixels[offset] = UInt8(truncatingIfNeeded: x)
                        pixels[offset + 1] = UInt8(truncatingIfNeeded: y)
                        pixels[offset + 2] = UInt8(truncatingIfNeeded: x ^ y)
                        pixels[offset + 3] = 255
                    }
                }
            }
            let sample = CoreMLUpscaleImage(width: w, height: h, space: CGColorSpaceCreateDeviceRGB(),
                                            hasAlpha: false, rgba: bytes)
            return try infer(sample, modelURL: url, expectedScale: scale, useTTA: false,
                             checkCancellation: { try Task.checkCancellation() }, progress: { _ in })
        }
        _ = try predict(1)
        let result = try predict(2)
        guard result.image.width == width * 2 * scale, result.image.height == height * 2 * scale,
              result.image.rgba.withUnsafeBytes({ raw in
                  stride(from: 0, to: raw.count, by: 4 * 101).contains { raw[$0] != raw[0] }
              }) else { throw ProcessorError.outputValidationFailed("基准模型未生成有效画面") }
        return try .init(url.deletingPathExtension().lastPathComponent, width: width, height: height,
                         count: 4, seconds: result.seconds, frames: false)
    }

    /// A still only needs its input until prediction finishes. Keep decoding
    /// outside the serial model lane and release the source before encoding.
    static func renderPhoto(
        modelURL: URL, input: URL, scale: Int, useTTA: Bool,
        checkCancellation: @Sendable () throws -> Void, progress: @Sendable (Double) -> Void
    ) async throws -> (image: CoreMLUpscaleImage, seconds: Double) {
        try checkCancellation()
        let start = PhotoPerformance.now
        let source = try autoreleasepool {
            try CoreMLUpscaleImage.decode(input, scale: scale, cameraRGB16: CameraRAW.isPrepared(input))
        }
        PhotoPerformance.record("decode", since: start)
        return try await $photoBatching.withValue(true) {
            try await shared.infer(source, modelURL: modelURL, expectedScale: scale, useTTA: useTTA,
                                   checkCancellation: checkCancellation, progress: progress)
        }
    }

    /// The caller owns the staging paths. Join both I/O tasks on every error
    /// before it can remove the directory or retry individual files.
    static func run(
        modelURL: URL, input: URL, output: URL, directory: Bool, scale: Int, useTTA: Bool,
        finalPNG: ImageMetadata.Input?, preserveLocation: Bool,
        checkCancellation: @escaping @Sendable () throws -> Void,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> (seconds: Double, secondsPerMegapixel: Double) {
        try checkCancellation()
        let files: [URL]
        if directory {
            files = try FileManager.default.contentsOfDirectory(at: input, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: .skipsHiddenFiles)
                .filter { try $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory != true }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else {
            files = [input]
        }
        guard let first = files.first else { throw ProcessorError.noFrames }
        let prefetch = QueueExecutionPolicy.current.allowsOverlap
        let cameraInputs = CameraRAW.modelInputs
        func decode(_ file: URL) -> Task<CoreMLUpscaleImage, Error> {
            QueueExecutionPolicy.detached {
                try Task.checkCancellation()
                let start = PhotoPerformance.now
                defer {
                    PhotoPerformance.record("decode", since: start)
                    QueueExecutionPolicy.observe?(.decode, 1)
                }
                return try autoreleasepool {
                    let camera = !cameraInputs.isEmpty && cameraInputs.contains(file.standardizedFileURL.path)
                    return try CoreMLUpscaleImage.decode(file, scale: scale, cameraRGB16: camera)
                }
            }
        }

        var next: Task<CoreMLUpscaleImage, Error>? = decode(first)
        var encoding: Task<Void, Error>?
        var seconds = 0.0, megapixels = 0.0
        do {
            for (index, file) in files.enumerated() {
                try checkCancellation()
                let source = try await (next ?? decode(file)).value
                let hasNext = index + 1 < files.count
                // A camera input costs eight bytes per pixel. Do not prefetch
                // another full raster alongside it or the previous canvas.
                next = prefetch && cameraInputs.isEmpty && hasNext ? decode(files[index + 1]) : nil
                let result = try await shared.infer(source, modelURL: modelURL, expectedScale: scale,
                                                    useTTA: useTTA, checkCancellation: checkCancellation) { fraction in
                    progress((Double(index) + fraction) / Double(files.count))
                }
                seconds += result.seconds
                megapixels += Double(source.width) * Double(source.height) / 1_000_000
                try await encoding?.value
                try checkCancellation()
                let destination = directory
                    ? output.appendingPathComponent(file.deletingPathExtension().lastPathComponent).appendingPathExtension("png")
                    : output
                encoding = QueueExecutionPolicy.detached {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let start = PhotoPerformance.now
                        try result.image.writePNG(to: destination, finalPNG: finalPNG, preserveLocation: preserveLocation)
                        PhotoPerformance.record("png", since: start)
                        QueueExecutionPolicy.observe?(.encode, 1)
                    }
                }
                // For very large photos, never keep two output canvases alive.
                if !cameraInputs.isEmpty || !EnginePerformanceProfile.current.mayOverlapImageEncoding(bytes: result.image.rgba.count) {
                    try await encoding?.value
                    encoding = nil
                }
                if hasNext && !prefetch {
                    try checkCancellation()
                    next = decode(files[index + 1])
                }
            }
            try await encoding?.value
            try checkCancellation()
            return (seconds, seconds / megapixels)
        } catch {
            next?.cancel()
            encoding?.cancel()
            _ = await next?.result
            _ = await encoding?.result
            throw error
        }
    }
}
