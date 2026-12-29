import Accelerate
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

// VideoToolbox works on half-float surfaces. A kept-colour stream uses
// 16-bit pipes end to end. Upscaling works on 8-bit SDR in memory.
//
// Which picture goes where is decided exactly as in the way through PNG files
// (`SystemFrameRateConversionRunner`). A part of the video starts with the last
// picture of the part before it, so parts meet without a gap and need nothing
// from each other.

package final class DirectInterpolationPipeline: Sendable {
    struct Result: Sendable {
        /// Pictures that belong to this part, without the one before it.
        let sourceFrameCount: Int
        let outputFrameCount: Int
        let cutCount: Int
        let trailingSceneSignature: InterpolationSceneSignature?
        let inferenceSeconds: Double
    }

    /// One part of the video, counted on the timeline that is processed.
    struct Part: Sendable {
        let firstFrame: Int
        /// The picture before `firstFrame` comes first out of the decoder.
        let hasLeadingFrame: Bool
        let isLast: Bool
        let expectedFrameCount: Int
        var decodedFirstFrame: Int { hasLeadingFrame ? firstFrame - 1 : firstFrame }
    }

    /// Everything known about one source picture.
    private struct Source: Sendable {
        let picture: Data
        var buffer: UncheckedBuffer?
        let signature: InterpolationSceneSignature
        let inferenceSeconds: Double

        // Only the interpolation loop mutates this value, after joining its
        // reader. The same anchor serves as the right and then left reference.
        mutating func reference(in pipeline: DirectInterpolationPipeline) throws -> UncheckedBuffer {
            if let buffer { return buffer }
            let made = try autoreleasepool { UncheckedBuffer(value: try pipeline.halfFloatBuffer(from: picture)) }
            buffer = made
            return made
        }
    }
    private struct UncheckedBuffer: @unchecked Sendable { let value: CVPixelBuffer }

    private let upscaler: VideoCoreMLStream?
    private let width: Int
    private let height: Int
    private let sceneCurve: [Float]
    private let sceneGrid: SceneGrid
    private let readScratch: Scratch
    private let writeScratch: Scratch
    private let pool: UncheckedPool
    private struct UncheckedPool: @unchecked Sendable { let value: CVPixelBufferPool }

    init(width: Int, height: Int, dynamicRange: VideoDynamicRange, upscaler: VideoCoreMLStream? = nil) throws {
        guard width > 0, height > 0, width <= 8192, height <= 4320 else {
            throw ProcessorError.invalidMedia("系统补帧尺寸上限为 8192×4320")
        }
        self.upscaler = upscaler
        self.width = width
        self.height = height
        sceneCurve = Self.sceneCurve(for: dynamicRange)
        sceneGrid = SceneGrid(width: upscaler?.width ?? width, height: upscaler?.height ?? height)
        readScratch = Scratch(width: width)
        writeScratch = Scratch(width: width)
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ] as [CFString: Any] as CFDictionary, &pool)
        guard let pool else { throw ProcessorError.outputValidationFailed("系统补帧无法分配画面内存") }
        self.pool = UncheckedPool(value: pool)
    }

    func run(
        pipes: DirectPipePair,
        part: Part, sourceFrameRate: Double, targetFrameRate: Double,
        inferenceProgress: @escaping @Sendable (Double) -> Void,
        progress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async throws -> Result {
        guard #available(macOS 15.4, *), SystemInterpolationEngineAvailability.isSupported else {
            throw ProcessorError.invalidOptions(SystemInterpolationEngineAvailability.unavailableReason)
        }
        return try await interpolate(pipes: pipes, part: part, sourceFrameRate: sourceFrameRate, targetFrameRate: targetFrameRate,
                                     inferenceProgress: inferenceProgress, progress: progress)
    }

    @available(macOS 15.4, *)
    private func interpolate(
        pipes: DirectPipePair, part: Part, sourceFrameRate: Double, targetFrameRate: Double,
        inferenceProgress: @escaping @Sendable (Double) -> Void,
        progress: @Sendable (Int, Int) -> Void
    ) async throws -> Result {
        // How many pictures the last part has is known only at its end. Until
        // then any total beyond it gives the same positions.
        let decodedFirst = part.decodedFirstFrame
        func timeline(total: Int) throws -> InterpolationTimelinePlan {
            guard let plan = InterpolationTimelinePlan(
                sourceFrameCount: total, sourceFrameRate: sourceFrameRate, targetFrameRate: targetFrameRate, chunkFirstFrame: decodedFirst
            ) else { throw ProcessorError.outputValidationFailed("无法建立系统补帧时间计划") }
            return plan
        }
        let plan = try timeline(total: part.firstFrame + part.expectedFrameCount + 1_000)
        func outputCount(for count: Int) throws -> Int {
            let owned = count + (part.hasLeadingFrame ? 1 : 0) - (part.isLast ? 0 : 1)
            guard let segment = InterpolationTimelinePlan(
                sourceFrameCount: part.firstFrame + count, sourceFrameRate: sourceFrameRate, targetFrameRate: targetFrameRate,
                chunkFirstFrame: decodedFirst, chunkFrameCount: owned
            ) else { throw ProcessorError.outputValidationFailed("无法建立系统补帧分段时间计划") }
            return segment.outputFrameCount
        }
        let expectedOutputCount = max(1, try outputCount(for: part.expectedFrameCount))
        guard let configuration = VTFrameRateConversionConfiguration(
            frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
            qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision
        ) else { throw ProcessorError.invalidOptions("系统补帧无法建立此尺寸的处理会话") }
        let session = VTFrameProcessor()
        do { try session.startSession(configuration: configuration) }
        catch { throw ProcessorError.outputValidationFailed("系统补帧会话启动失败：\(error.localizedDescription)") }
        defer {
            session.endSession()
            CVPixelBufferPoolFlush(pool.value, .excessBuffers)
        }

        // Overlap at most one read and one group write. Once even a pair
        // of destinations exceeds the surface budget, don't retain an extra
        // canvas or a previous destination while allocating the next one.
        let limit = Self.destinationBatchLimit(width: width, height: height)
        let overlap = limit > 1
        var writing: Task<Void, Error>?
        var reading: Task<Source?, Error>?
        func read(_ index: Int) -> Task<Source?, Error> {
            Task { try await self.nextSource(from: pipes, index: index, progress: inferenceProgress) }
        }
        func write(count: Int, _ make: @escaping @Sendable (Int) throws -> Data) async throws {
            if !overlap { return try await pipes.write(count: count, make) }
            try await writing?.value
            QueueExecutionPolicy.observe?(.asyncWrite, count)
            writing = Task { try await pipes.write(count: count, make) }
        }

        do {
            guard var current = try await read(0).value else { throw try await pipes.decoderFailure() ?? ProcessorError.noFrames }
            var seconds = current.inferenceSeconds
            var position = decodedFirst
            var output = plan.outputStart
            var cutCount = 0
            var previousPair: Int?
            reading = read(1)
            while var following = try await reading?.value {
                try pipes.check()
                seconds += following.inferenceSeconds
                reading = overlap ? read(position - decodedFirst + 2) : nil
                let isCut = MediaProcessor.isInterpolationSceneCut(current.signature, following.signature)
                if isCut { cutCount += 1 }
                if isCut { previousPair = nil }
                // A low source rate can put many destinations between two
                // anchors. Never allocate a whole second of 4K/8K surfaces.
                while plan.sourcePosition(forOutputIndex: output).left == position {
                    try pipes.check()
                    var repeats = 0
                    var between: [(index: Int, phase: Float)] = []
                    while repeats + between.count < limit {
                        let place = plan.sourcePosition(forOutputIndex: output)
                        guard place.left == position else { break }
                        if isCut || place.phaseNumerator == 0 { repeats += 1 }
                        else { between.append((output, Float(place.phaseNumerator) / Float(place.phaseDenominator))) }
                        output += 1
                    }
                    if repeats > 0 {
                        let picture = current.picture
                        try await write(count: repeats) { _ in picture }
                    }
                    if !between.isEmpty {
                        let made = try await convert(
                            from: current.reference(in: self), to: following.reference(in: self), phases: between.map(\.phase),
                            times: (plan.sourceRate.time(ofFrame: position), plan.sourceRate.time(ofFrame: position + 1)),
                            destinationTimes: between.map { plan.targetRate.time(ofFrame: $0.index) },
                            submissionMode: previousPair == position ? .sequentialReferencesUnchanged
                                : previousPair == position - 1 ? .sequential : .random,
                            session: session
                        )
                        previousPair = position
                        try await write(count: made.count) { try self.picture(from: made[$0].value) }
                    }
                }
                progress(min(output - plan.outputStart, expectedOutputCount), expectedOutputCount)
                current = following
                QueueExecutionPolicy.observe?(.retireAnchor, 1)
                position += 1
                if !overlap { reading = read(position - decodedFirst + 1) }
            }
            if let failure = try await pipes.decoderFailure() { throw failure }
            let sourceFrameCount = position + 1 - part.firstFrame
            guard sourceFrameCount > 0 else { throw ProcessorError.noFrames }
            if part.isLast {
                // The last picture stays up until the end, as in the other way.
                let end = try timeline(total: position + 1).outputEnd
                if output < end {
                    let picture = current.picture
                    try await write(count: end - output) { _ in picture }
                    output = end
                }
            }
            try await writing?.value
            writing = nil
            QueueExecutionPolicy.observe?(.retireAnchor, 1)
            guard output - plan.outputStart == (try outputCount(for: sourceFrameCount)) else {
                throw ProcessorError.outputValidationFailed("系统补帧分段输出帧数不完整")
            }
            try await pipes.finishEncoding()
            progress(output - plan.outputStart, output - plan.outputStart)
            return Result(
                sourceFrameCount: sourceFrameCount, outputFrameCount: output - plan.outputStart,
                cutCount: cutCount, trailingSceneSignature: current.signature, inferenceSeconds: seconds
            )
        } catch {
            pipes.stop()
            _ = await reading?.result
            _ = await writing?.result
            throw error
        }
    }

    private func nextSource(from pipes: DirectPipePair, index: Int, progress: @Sendable (Double) -> Void) async throws -> Source? {
        if let upscaler {
            guard let pixels = try await pipes.read(byteCount: upscaler.inputBytes) else { return nil }
            // Cut analysis belongs to the input, before AI processing. The
            // colour filter already converted HDR and wide gamut to SDR.
            let signature = pixels.withUnsafeBytes { raw in
                let bytes = raw.bindMemory(to: UInt8.self)
                return Self.sceneSignature(grid: sceneGrid) { Float(bytes[$0]) / 255 }
            }
            let frame = try await upscaler.infer(pixels, pipes: pipes) { progress(Double(index) + $0) }
            // Keep just the RGBX canvas during read-ahead. A spare 4K float16
            // surface would cost another 63 MiB, even for a cut or last frame.
            return Source(picture: frame.rgba, signature: signature, inferenceSeconds: frame.seconds)
        }
        guard let picture = try await pipes.read(byteCount: width * height * 8) else { return nil }
        return Source(picture: picture, signature: sceneSignature(of: picture), inferenceSeconds: 0)
    }

    package static func destinationBatchLimit(width: Int, height: Int) -> Int {
        guard width > 0, height > 0 else { return 0 }
        return QueueExecutionPolicy.current.concurrency(min(8, 128 * 1_024 * 1_024 / 8 / width / height))
    }

    /// Preserve the same references when a large pair spans multiple requests.
    @available(macOS 15.4, *)
    private func convert(
        from current: UncheckedBuffer, to following: UncheckedBuffer, phases: [Float], times: (CMTime, CMTime), destinationTimes: [CMTime],
        submissionMode: VTFrameRateConversionParameters.SubmissionMode, session: VTFrameProcessor
    ) async throws -> [UncheckedBuffer] {
        let buffers = try destinationTimes.map { _ in UncheckedBuffer(value: try makeBuffer()) }
        let destinations = zip(buffers, destinationTimes).compactMap { VTFrameProcessorFrame(buffer: $0.value, presentationTimeStamp: $1) }
        guard destinations.count == buffers.count,
              let source = VTFrameProcessorFrame(buffer: current.value, presentationTimeStamp: times.0),
              let next = VTFrameProcessorFrame(buffer: following.value, presentationTimeStamp: times.1),
              let parameters = VTFrameRateConversionParameters(
                sourceFrame: source, nextFrame: next, opticalFlow: nil, interpolationPhase: phases,
                submissionMode: submissionMode, destinationFrames: destinations
              ) else { throw ProcessorError.outputValidationFailed("系统补帧无法创建 RGhA 帧") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            QueueExecutionPolicy.observe?(.convert, destinations.count)
            session.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: ProcessorError.outputValidationFailed("系统补帧失败：\(error.localizedDescription)")) }
                else { continuation.resume() }
            }
        }
        return buffers
    }

    // MARK: Pixels

    private func makeBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool.value, &buffer) == kCVReturnSuccess, let buffer else {
            throw ProcessorError.outputValidationFailed("系统补帧无法分配画面内存")
        }
        return buffer
    }

    private static let stripHeight = 16

    /// Decoder and encoder run concurrently, each with its own cache-sized
    /// strip. Keep the two vImage conversions (and their exact HDR rounding).
    private final class Scratch: @unchecked Sendable {
        private let lock = NSLock()
        private let storage: UnsafeMutableRawPointer
        private let rowBytes: Int

        init(width: Int) {
            rowBytes = width * 4 * MemoryLayout<Float>.stride
            storage = .allocate(byteCount: rowBytes * stripHeight, alignment: 64)
        }

        deinit { storage.deallocate() }

        func forEachStrip(height: Int, _ body: (Int, Int, inout vImage_Buffer) -> Bool) throws {
            // The pointer is never exposed outside this synchronous scope.
            try lock.withLock {
                for row in stride(from: 0, to: height, by: stripHeight) {
                    let rows = min(stripHeight, height - row)
                    var floats = vImage_Buffer(data: storage, height: vImagePixelCount(rows),
                        width: vImagePixelCount(rowBytes / MemoryLayout<Float>.stride), rowBytes: rowBytes)
                    guard body(row, rows, &floats) else {
                        throw ProcessorError.outputValidationFailed("系统补帧无法转换画面格式")
                    }
                }
            }
        }
    }

    private func strip(_ base: UnsafeMutableRawPointer, rowBytes: Int, row: Int, rows: Int) -> vImage_Buffer {
        vImage_Buffer(data: base + row * rowBytes, height: vImagePixelCount(rows), width: vImagePixelCount(width * 4), rowBytes: rowBytes)
    }

    private func halfFloatBuffer(from picture: Data) throws -> CVPixelBuffer {
        let buffer = try makeBuffer()
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw ProcessorError.outputValidationFailed("系统补帧无法锁定画面内存")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法读写画面内存")
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let flags = vImage_Flags(kvImageDoNotTile)
        try picture.withUnsafeBytes { bytes in
            let source = UnsafeMutableRawPointer(mutating: bytes.baseAddress!)
            try readScratch.forEachStrip(height: height) { row, rows, floats in
                var integers = strip(source, rowBytes: width * (upscaler == nil ? 8 : 4), row: row, rows: rows)
                var halves = strip(address, rowBytes: rowBytes, row: row, rows: rows)
                if upscaler != nil {
                    guard vImageConvert_Planar8toPlanarF(&integers, &floats, 1, 0, flags) == kvImageNoError else { return false }
                    // Core ML leaves the unused fourth byte of RGBX canvases
                    // zero. VT expects opaque, premultiplied RGBA instead.
                    var opaque: Float = 1
                    vDSP_vfill(&opaque, floats.data.assumingMemoryBound(to: Float.self) + 3, 4, vDSP_Length(width * rows))
                } else if vImageConvert_16UToF(&integers, &floats, 0, 1 / 65_535, flags) != kvImageNoError { return false }
                return vImageConvert_PlanarFtoPlanar16F(&floats, &halves, flags) == kvImageNoError
            }
        }
        return buffer
    }

    private func picture(from buffer: CVPixelBuffer) throws -> Data {
        let stride = width * (upscaler == nil ? 8 : 4)
        var picture = Data(count: stride * height)
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw ProcessorError.outputValidationFailed("系统补帧无法锁定画面内存")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else {
            throw ProcessorError.outputValidationFailed("系统补帧无法读写画面内存")
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let flags = vImage_Flags(kvImageDoNotTile)
        try picture.withUnsafeMutableBytes { bytes in
            try writeScratch.forEachStrip(height: height) { row, rows, floats in
                var halves = strip(address, rowBytes: rowBytes, row: row, rows: rows)
                var integers = strip(bytes.baseAddress!, rowBytes: stride, row: row, rows: rows)
                guard vImageConvert_Planar16FtoPlanarF(&halves, &floats, flags) == kvImageNoError else { return false }
                if upscaler != nil { return vImageConvert_PlanarFtoPlanar8(&floats, &integers, 1, 0, flags) == kvImageNoError }
                return vImageConvert_FTo16U(&floats, &integers, 0, 1 / 65_535, flags) == kvImageNoError
            }
        }
        return picture
    }

    // MARK: Scene cuts

    /// Cuts are judged by the same thresholds as in the way through files,
    /// where the picture is SDR. This maps a stored value to about the value
    /// it would have there, up to reference white.
    package static func sceneCurve(for range: VideoDynamicRange) -> [Float] {
        (0..<1024).map { step in
            let value = Double(step) / 1023
            switch range {
            case .sdr: return Float(value)
            case .hlg: return Float(min(1, value / 0.75))
            case .pq, .dolbyVisionOnly:
                let power = pow(value, 1 / 78.84375)
                let nits = 10_000 * pow(max(0, power - 0.8359375) / (18.8515625 - 18.6875 * power), 1 / 0.1593017578125)
                return Float(pow(min(1, nits / VideoColorTraits.referenceWhiteNits), 1 / 2.2))
            }
        }
    }

    /// The counterpart of `MediaProcessor.interpolationSceneSignature`: 32×32
    /// averages, here of up to 8×8 points each.
    private func sceneSignature(of picture: Data) -> InterpolationSceneSignature {
        picture.withUnsafeBytes { Self.sceneSignature(of: $0.bindMemory(to: UInt16.self), grid: sceneGrid, curve: sceneCurve) }
    }

    private struct SceneGrid: Sendable {
        let columns: [[Int]]
        let rows: [[Int]]

        init(width: Int, height: Int) {
            func offsets(_ length: Int, stride: Int) -> [[Int]] {
                (0..<32).map { cell in
                    let start = cell * length / 32, end = max(start + 1, (cell + 1) * length / 32)
                    let count = min(8, end - start)
                    return (0..<count).map { index in
                        let position = start + (2 * index + 1) * (end - start) / (2 * count)
                        return min(length - 1, position) * stride
                    }
                }
            }
            columns = offsets(width, stride: 4)
            rows = offsets(height, stride: width * 4)
        }
    }

    package static func sceneSignature(of pixels: UnsafeBufferPointer<UInt16>, width: Int, height: Int, curve: [Float]) -> InterpolationSceneSignature {
        sceneSignature(of: pixels, grid: SceneGrid(width: width, height: height), curve: curve)
    }

    private static func sceneSignature(
        of pixels: UnsafeBufferPointer<UInt16>, grid: SceneGrid, curve: [Float]
    ) -> InterpolationSceneSignature {
        sceneSignature(grid: grid) { curve[Int(pixels[$0] >> 6)] }
    }

    private static func sceneSignature(grid: SceneGrid, sample: (Int) -> Float) -> InterpolationSceneSignature {
        let side = 32, bins = 8
        var rgb: [Double] = []
        rgb.reserveCapacity(side * side * 3)
        var histogram = [Double](repeating: 0, count: bins * 3)
        for row in grid.rows {
            for column in grid.columns {
                var sum = SIMD3<Float>.zero
                for y in row {
                    for x in column {
                        let at = y + x
                        sum.x += sample(at)
                        sum.y += sample(at + 1)
                        sum.z += sample(at + 2)
                    }
                }
                for channel in 0..<3 {
                    let value = Double(sum[channel]) / Double(row.count * column.count)
                    rgb.append(value)
                    histogram[channel * bins + min(bins - 1, Int(value * Double(bins)))] += 1 / Double(side * side)
                }
            }
        }
        return InterpolationSceneSignature(rgb: rgb, histogram: histogram)
    }
}

// MARK: - The two FFmpeg processes

final class DirectPipePair: @unchecked Sendable {
    /// One FFmpeg with the text it wrote about its problems.
    private final class Child: @unchecked Sendable {
        let process = Process()
        let name: String
        private let errors = Pipe()
        private let exited = DispatchGroup()
        private let saidEverything = DispatchGroup()
        private let lock = NSLock()
        private let text = LockedOutput(maximumBytes: ProcessRunner.maximumDiagnosticOutputBytes)
        // A wrapper can exit before its descendants close stdout or stdin.
        // Remember the private process group while the leader still exists.
        private var signalTarget: pid_t?

        init(name: String, executable: URL, arguments: [String]) {
            self.name = name
            QueueExecutionPolicy.current.configure(process, executable: executable, arguments: arguments)
            process.standardError = errors
            process.terminationHandler = { [exited] _ in exited.leave() }
        }

        func start() throws {
            exited.enter()
            do { try process.run() } catch { exited.leave(); throw error }
            let pid = process.processIdentifier
            if pid > 0 {
                let group = getpgid(pid)
                let ownsGroup = group == pid || (group == -1 && errno == ESRCH && kill(-pid, 0) == 0)
                lock.withLock { signalTarget = ownsGroup && pid != getpgrp() ? -pid : pid }
            }
            saidEverything.enter()
            errors.fileHandleForReading.readabilityHandler = { [weak self, saidEverything] handle in
                let data = handle.availableData
                guard !data.isEmpty else { handle.readabilityHandler = nil; saidEverything.leave(); return }
                self?.text.append(data)
            }
        }

        func waitForExit(milliseconds: Int) -> Bool { exited.wait(timeout: .now() + .milliseconds(milliseconds)) == .success }

        @discardableResult
        func signal(_ number: Int32) -> Bool {
            guard let target = lock.withLock({ signalTarget }), target < 0 || process.isRunning else { return false }
            // An early decoder may finish long before the encoder. Never
            // signal a new leader that has since inherited the old PID.
            if target < 0, !process.isRunning, getpgid(-target) >= 0 { return false }
            return kill(target, number) == 0
        }

        func join() {
            exited.wait()
            // Orphaned helpers are reaped by launchd. Allow the kernel time
            // to remove the group before reporting cancellation to the UI.
            let deadline = DispatchTime.now() + .milliseconds(200)
            while signal(0), DispatchTime.now() < deadline { usleep(5_000) }
            lock.withLock { signalTarget = nil }
        }

        /// Call after the process has ended. nil when it succeeded.
        var failure: ProcessorError? {
            guard process.terminationStatus != 0 || process.terminationReason != .exit else { return nil }
            _ = saidEverything.wait(timeout: .now() + 0.2)
            return .processFailed(command: name, code: process.terminationStatus, output: text.value)
        }
    }

    private let decoder: Child
    private let encoder: Child
    private let pictures = Pipe()
    private let results = Pipe()
    private let processor: MediaProcessor
    private let readQueue: DispatchQueue
    private let writeQueue: DispatchQueue
    private let lock = NSLock()
    private var stopped = false
    private var firstFailure: Error?

    init(ffmpeg: URL, decoderArguments: [String], encoderArguments: [String], processor: MediaProcessor) {
        // Backpressure on one descriptor must never occupy the other lane.
        let qos = QueueExecutionPolicy.current.ioQoS
        readQueue = DispatchQueue(label: "com.jiguang.vision.direct.read", qos: qos)
        writeQueue = DispatchQueue(label: "com.jiguang.vision.direct.write", qos: qos)
        decoder = Child(name: "FFmpeg（解码）", executable: ffmpeg, arguments: decoderArguments)
        encoder = Child(name: "FFmpeg（编码）", executable: ffmpeg, arguments: encoderArguments)
        self.processor = processor
        decoder.process.standardInput = FileHandle.nullDevice
        decoder.process.standardOutput = pictures
        encoder.process.standardInput = results
        encoder.process.standardOutput = FileHandle.nullDevice
    }

    /// Both children belong to this attempt. Don't let a retry, clean-up or
    /// publication start until they and any in-flight I/O have finished.
    func run<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            try processor.checkCancellation()
            try start()
            let result = try await withTaskCancellationHandler(operation: operation, onCancel: { self.stop() })
            try processor.checkCancellation()
            await close()
            return result
        } catch {
            stop()
            await close()
            if processor.isCancellationRequested || Task.isCancelled { throw ProcessorError.cancelled }
            throw lock.withLock { firstFailure } ?? error
        }
    }

    private func start() throws {
        // A dead encoder must show up as an error, not as a signal.
        let descriptor = results.fileHandleForWriting.fileDescriptor
        let input = pictures.fileHandleForReading.fileDescriptor
        guard fcntl(descriptor, F_SETNOSIGPIPE, 1) == 0,
              fcntl(input, F_SETFL, fcntl(input, F_GETFL, 0) | O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL, 0) | O_NONBLOCK) == 0 else {
            throw ProcessorError.outputValidationFailed("无法建立视频直连管道")
        }
        try encoder.start()
        try? results.fileHandleForReading.close()
        try processor.checkCancellation()
        try decoder.start()
        try? pictures.fileHandleForWriting.close()
    }

    /// Safe from any thread. The pipes stay open until `close`, so no thread
    /// can meet a descriptor that already belongs to something else.
    func stop(failure: Error? = nil) {
        lock.withLock {
            guard !stopped else { return }
            stopped = true
            firstFailure = failure
            for child in [decoder, encoder] {
                child.signal(SIGCONT)
                child.signal(SIGTERM)
            }
        }
    }

    /// Returns after both processes have ended.
    private func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writeQueue.async { [self] in
                try? results.fileHandleForWriting.close()
                try? pictures.fileHandleForReading.close()
                let deadline = DispatchTime.now() + .milliseconds(200)
                while DispatchTime.now() < deadline, decoder.signal(0) || encoder.signal(0) { usleep(5_000) }
                for child in [decoder, encoder] where child.signal(0) { child.signal(SIGKILL) }
                decoder.join()
                encoder.join()
                continuation.resume()
            }
        }
    }

    /// Unstructured read-ahead and I/O queues do not inherit Task cancellation.
    /// Stop at a tile or pipe boundary. Backpressure then pauses both tools.
    func check() throws {
        while true {
            if processor.isCancellationRequested || Task.isCancelled { throw ProcessorError.cancelled }
            try lock.withLock {
                if stopped { throw firstFailure ?? ProcessorError.cancelled }
            }
            if !processor.isPaused { return }
            Thread.sleep(forTimeInterval: 0.025)
        }
    }

    private func perform<T: Sendable>(on queue: DispatchQueue, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        let policy = QueueExecutionPolicy.current, observer = QueueExecutionPolicy.observe
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    let result = try QueueExecutionPolicy.$current.withValue(policy) {
                        try QueueExecutionPolicy.$observe.withValue(observer) { try autoreleasepool(invoking: body) }
                    }
                    continuation.resume(returning: result)
                } catch {
                    // The other queue may be blocked waiting for another
                    // frame. Wake it now, before anyone awaits this task.
                    stop(failure: error)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Waits until the descriptor is ready or its other end is gone.
    private func wait(for descriptor: Int32, events: Int32) throws {
        var exited = false
        while true {
            try check()
            var entry = pollfd(fd: descriptor, events: Int16(events), revents: 0)
            let ready = poll(&entry, 1, 50)
            if ready > 0 { return }
            if ready < 0 {
                if errno == EINTR { continue }
                throw ProcessorError.outputValidationFailed("画面管道出错：\(String(cString: strerror(errno)))")
            }
            let end = events == POLLIN ? decoder : encoder
            if exited {
                // The child was already gone before poll, yet the pipe
                // still has neither data nor EOF. A helper inherited it.
                throw end.failure ?? ProcessorError.outputValidationFailed("\(end.name)提前结束，管道未关闭")
            }
            exited = end.waitForExit(milliseconds: 0)
            if events == POLLIN, encoder.waitForExit(milliseconds: 0) {
                throw encoder.failure ?? ProcessorError.outputValidationFailed("编码器提前结束")
            }
            if events == POLLOUT, decoder.waitForExit(milliseconds: 0), let failure = decoder.failure { throw failure }
        }
    }

    /// The next picture, or nil at the end.
    func read(byteCount: Int) async throws -> Data? {
        try await perform(on: readQueue) { [self] in
            var picture = Data(count: byteCount)
            let descriptor = pictures.fileHandleForReading.fileDescriptor
            let filled = try picture.withUnsafeMutableBytes { bytes in
                var offset = 0
                while offset < byteCount {
                    try wait(for: descriptor, events: POLLIN)
                    let count = Darwin.read(descriptor, bytes.baseAddress! + offset, byteCount - offset)
                    if count > 0 { offset += count }
                    else if count == 0 { break }
                    else if errno != EINTR, errno != EAGAIN { throw ProcessorError.outputValidationFailed("画面管道出错：\(String(cString: strerror(errno)))") }
                }
                return offset
            }
            guard filled > 0 else { return nil }
            guard filled == byteCount else {
                if let failure = try waitForDecoder() { throw failure }
                throw ProcessorError.outputValidationFailed("解码器给出的最后一张画面不完整")
            }
            QueueExecutionPolicy.observe?(.read, 1)
            return picture
        }
    }

    func write(count: Int = 1, _ make: @escaping @Sendable (Int) throws -> Data) async throws {
        try await perform(on: writeQueue) { [self] in
            let descriptor = results.fileHandleForWriting.fileDescriptor
            for index in 0..<count {
                try check()
                try make(index).withUnsafeBytes { bytes in
                    var written = 0
                    while written < bytes.count {
                        try wait(for: descriptor, events: POLLOUT)
                        let size = Darwin.write(descriptor, bytes.baseAddress! + written, bytes.count - written)
                        if size > 0 { written += size; continue }
                        if size < 0, errno == EINTR || errno == EAGAIN { continue }
                        // A broken pipe may precede the termination handler.
                        for _ in 0..<10 {
                            if encoder.waitForExit(milliseconds: 50) { break }
                            try check()
                        }
                        if encoder.waitForExit(milliseconds: 0), let failure = encoder.failure { throw failure }
                        throw ProcessorError.outputValidationFailed("编码器提前结束")
                    }
                }
                QueueExecutionPolicy.observe?(.write, 1)
            }
        }
    }

    private func waitForDecoder() throws -> ProcessorError? {
        // Only reached after read returned EOF. There's no more video to
        // decode and the encoder is waiting for us to close its input.
        // Bound this shutdown handshake, excluding user pauses. Never put
        // this deadline on active decoding, backpressure or encoder flush.
        for _ in 0..<100 {
            if decoder.waitForExit(milliseconds: 50) { return decoder.failure }
            try check()
            if encoder.waitForExit(milliseconds: 0) {
                throw encoder.failure ?? ProcessorError.outputValidationFailed("编码器提前结束")
            }
        }
        throw ProcessorError.outputValidationFailed("解码管道已关闭，但解码器未退出，请重试")
    }

    /// Call after the last picture. Why the decoder ended, if it had a reason.
    func decoderFailure() async throws -> ProcessorError? {
        try await perform(on: readQueue) { [self] in try waitForDecoder() }
    }

    func finishEncoding() async throws {
        try await perform(on: writeQueue) { [self] in
            try results.fileHandleForWriting.close()
            while !encoder.waitForExit(milliseconds: 100) { try check() }
            if let failure = encoder.failure { throw failure }
        }
    }
}

// MARK: - FFmpeg arguments

extension MediaProcessor {
    var isCancellationRequested: Bool { cancellationLock.withLock { cancellationRequested } }

    /// What an HDR10 file says about the display it was made on, as x265 takes it.
    func hdr10Parameters(of input: URL, streamOrdinal: Int, ffprobe: URL) async throws -> String? {
        let text = try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-select_streams", "v:\(streamOrdinal)", "-show_frames", "-show_streams", "-read_intervals", "%+#1", "-of", "json", input.path],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
            separatesStandardError: true
        )
        let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        return Self.hdr10Parameters(sideData: ["frames", "streams"].flatMap { key in
            ((object?[key] as? [[String: Any]])?.first?["side_data_list"] as? [[String: Any]]) ?? []
        })
    }

    package static func hdr10Parameters(sideData: [[String: Any]]) -> String? {
        var result: [String] = []
        if let master = sideData.first(where: { $0["red_x"] != nil }) {
            func units(_ key: String, per one: Double) -> String? {
                let parts = ((master[key] as? String) ?? "").split(separator: "/").compactMap { Double($0) }
                guard let value = parts.first, parts.count < 3, parts.count == 1 || parts[1] > 0 else { return nil }
                let scaled = (value / (parts.count == 2 ? parts[1] : 1) * one).rounded()
                return scaled >= 0 && scaled <= Double(UInt32.max) ? String(Int(scaled)) : nil
            }
            let points = ["green", "blue", "red", "white_point"].compactMap { name -> String? in
                guard let x = units(name + "_x", per: 50_000), let y = units(name + "_y", per: 50_000) else { return nil }
                return "(\(x),\(y))"
            }
            if points.count == 4, let brightest = units("max_luminance", per: 10_000), let darkest = units("min_luminance", per: 10_000) {
                result.append("master-display=G\(points[0])B\(points[1])R\(points[2])WP\(points[3])L(\(brightest),\(darkest))")
            }
        }
        if let light = sideData.first(where: { $0["max_content"] != nil }),
           let content = (light["max_content"] as? NSNumber)?.intValue, let average = (light["max_average"] as? NSNumber)?.intValue,
           (0...65_535).contains(content), (0...65_535).contains(average), content > 0 || average > 0 {
            result.append("max-cll=\(content),\(average)")
        }
        return result.isEmpty ? nil : result.joined(separator: ":")
    }

    /// All exits share videoExtractionSource, including colour conversion,
    /// trimming, deinterlacing and cleanup. Only the final byte layout differs.
    package static func rawExtractionArguments(
        input: URL, chunk: VideoChunkFrameRange, probe: MediaProbe, fieldOrder: VideoFieldOrder?,
        handling: VideoInputHandling, allowHardwareDecoding: Bool = true, coreML: Bool = false,
        geometry: VideoGeometryPlan? = nil
    ) -> [String] {
        let source = videoExtractionSource(input: input, chunk: chunk, probe: probe, fieldOrder: fieldOrder,
                                           handling: handling, allowHardwareDecoding: allowHardwareDecoding, geometry: geometry)
        let layout: String
        if geometry != nil {
            layout = coreML ? "format=rgba" : "format=rgba64le"
        } else if coreML {
            // Match the PNG encoder's RGB24 chroma rounding on opaque inputs.
            layout = probe.source.color.mayCarryAlpha ? "format=rgba" : "format=rgb24,format=rgba"
        } else {
            layout = handling.keepsColor(of: probe.source.color)
                ? "scale=flags=bicubic+accurate_rnd+full_chroma_int,format=rgba64le" : "format=rgb24,format=rgba64le"
        }
        return ["-hide_banner", "-loglevel", "warning", "-nostats", "-y"] + source.input
            + ["-vf", (source.filters + [layout]).joined(separator: ",")] + source.frameLimit
            + (coreML ? ["-threads:v", "1"] : [])
            + ["-fps_mode", "passthrough", "-f", "rawvideo", "pipe:1"]
    }

    static func rawEncodingArguments(
        width: Int, height: Int, fps: Double, encoder: VideoEncoder, source: VideoSourceTraits, keepsColor: Bool,
        hdr10Parameters: String?, output: URL, coreML: Bool = false, resize: String? = nil
    ) -> [String] {
        // Output video codecs have no alpha. Explicitly discard RGBX padding
        // (or straight alpha), so it cannot darken the colour channels.
        var filter = (coreML ? "format=rgb24," : "") + videoEncodeFilter(resize: resize, source: source, pixelFormat: encoder.pixelFormat)
        if keepsColor {
            let tags = source.color.keptTags(isProRes: encoder.isProRes)
            let matrix = tags.matrix.hasPrefix("bt2020") ? "bt2020" : tags.matrix
            let shape = videoPixelAspectFilter(source)
            filter = "scale=trunc(iw/2)*2:trunc(ih/2)*2:flags=bicubic+accurate_rnd+full_chroma_inp:out_color_matrix=\(matrix):out_range=\(tags.range),"
                + "format=\(encoder.pixelFormat),\(shape)setparams=range=\(tags.range):color_primaries=\(tags.primaries):color_trc=\(tags.transfer):colorspace=\(tags.matrix)"
        }
        let keepsHDR10 = keepsColor && encoder.backend == .hevc10Software
        return [
            "-hide_banner", "-loglevel", "warning", "-nostats", "-y",
            "-f", "rawvideo", "-pixel_format", coreML ? "rgb0" : "rgba64le", "-video_size", "\(width)x\(height)", "-framerate", frameRateArgument(fps), "-i", "pipe:0",
            "-an", "-vf", filter,
        ] + encoder.arguments + (keepsHDR10 ? hdr10Parameters.map { ["-x265-params", $0] } ?? [] : [])
            + ["-pix_fmt", encoder.pixelFormat] + (encoder.isProRes ? [] : ["-movflags", "+faststart"]) + [output.path]
    }
}

extension VideoColorTraits {
    /// HDR or a wide gamut: what `--hdr keep` is about.
    package var isHDROrWideGamut: Bool {
        dynamicRange.isHDR || ["bt2020", "smpte431", "smpte432"].contains(effectivePrimaries)
    }

    /// The colour description of a finished video that keeps its colours.
    /// ProRes always stores limited range.
    func keptTags(isProRes: Bool) -> (matrix: String, primaries: String, transfer: String, range: String) {
        (effectiveMatrix, effectivePrimaries, dynamicRange == .pq ? "smpte2084" : transfer ?? (mayBeUnmarkedHDR ? "bt2020-10" : effectiveTransfer),
         isProRes ? "tv" : effectiveRange)
    }
}

extension VideoInputHandling {
    package func keepsColor(of color: VideoColorTraits) -> Bool { hdr == .keep && color.isHDROrWideGamut }

    /// Why this source cannot keep its colours with these settings. Ordinary
    /// videos are not affected by the setting.
    package func keepRejection(of color: VideoColorTraits, mode: TaskMode, options: ProcessingOptions) -> String? {
        guard keepsColor(of: color) else { return nil }
        let otherwise = "，或把“HDR 视频”改为“转换为 SDR”"
        guard mode == .videoInterpolate else {
            return "保留 HDR 目前只支持单独的视频补帧，AI 放大的结果只能是 SDR。请把处理方式改为“视频补帧”并选择系统引擎\(otherwise)。"
        }
        guard options.interpolationSettings.engine == .system else {
            return "保留 HDR 需要系统补帧引擎。请把“补帧引擎”改为系统引擎\(otherwise)。"
        }
        guard !options.interpolationSettings.deduplicateAnimationFrames else {
            return "保留 HDR 时不能先去掉重复画面。请关闭“动画先去掉重复画面”\(otherwise)。"
        }
        guard [.automatic, .hevc10, .prores422, .prores422HQ].contains(options.videoCodec) else {
            return "保留 HDR 需要 HEVC 10 位（hevc10）或 ProRes。请更改“视频编码”\(otherwise)。"
        }
        return nil
    }
}
