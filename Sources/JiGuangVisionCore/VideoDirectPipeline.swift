import CoreMedia
import CoreVideo
import Darwin
import Foundation
import VideoToolbox

/// A bounded decoder → VideoToolbox → encoder stream. Only the current and
/// next source pictures, plus one destination picture, are retained.
final class DirectSystemInterpolationPipeline: @unchecked Sendable {
    private let processor: MediaProcessor

    init(processor: MediaProcessor) { self.processor = processor }

    struct Result: Sendable {
        let sourceFrameCount: Int
        let outputFrameCount: Int
        let cutCount: Int
        let trailingSceneSignature: InterpolationSceneSignature?
    }

    func run(
        input: URL,
        ffmpeg: URL,
        ffprobe: URL? = nil,
        encoder: MediaProcessor.VideoEncoder,
        probe: MediaProbe,
        chunk: VideoChunkFrameRange,
        expectedSourceCount: Int? = nil,
        output: URL,
        targetFPS: Double,
        interpolationFPS: Double? = nil,
        fieldOrder: VideoFieldOrder?,
        preserveHDR: Bool,
        hasFollowingChunk: Bool = false,
        progress: @escaping @Sendable (ProgressUpdate) -> Void
    ) async throws -> Result {
        guard #available(macOS 15.4, *), SystemInterpolationEngineAvailability.isSupported else {
            throw ProcessorError.invalidOptions(SystemInterpolationEngineAvailability.unavailableReason)
        }
        let width = probe.width
        let height = probe.height
        guard width > 0, height > 0 else { throw ProcessorError.invalidMedia("系统补帧尺寸无效") }
        let expected = expectedSourceCount ?? chunk.frameCount ?? probe.frameCount
        let decoderArguments = MediaProcessor.directRawExtractionArguments(
            input: input, chunk: chunk, probe: probe, fieldOrder: fieldOrder, preserveHDR: preserveHDR,
            includeFollowingFrame: hasFollowingChunk
        )
        let masteringParameters = preserveHDR && probe.source.color.dynamicRange == .pq
            ? await processor.hdrX265Parameters(input: input, ffprobe: ffprobe)
            : nil
        let encodeArguments = MediaProcessor.directRawEncodingArguments(
            width: width, height: height, fps: targetFPS, encoder: encoder,
            source: probe.source, preserveHDR: preserveHDR, output: output,
            x265Parameters: masteringParameters
        )
        let pair = try DirectBinaryProcessPair(decoder: (ffmpeg, decoderArguments), encoder: (ffmpeg, encodeArguments))
        defer { pair.stop() }
        try pair.start()
        return try await withTaskCancellationHandler(operation: {
            try await runFrames(
                pair: pair, expectedSourceCount: expected, sourceFrameRate: probe.fps,
                        targetFrameRate: interpolationFPS ?? targetFPS, width: width, height: height,
                chunkFirstFrame: chunk.firstFrame, hasFollowingChunk: hasFollowingChunk, onProgress: progress
            )
        }, onCancel: { pair.stop() })
    }

    @available(macOS 15.4, *)
    private func runFrames(
        pair: DirectBinaryProcessPair,
        expectedSourceCount: Int,
        sourceFrameRate: Double,
        targetFrameRate: Double,
        width: Int,
        height: Int,
        chunkFirstFrame: Int,
        hasFollowingChunk: Bool,
        onProgress: @escaping @Sendable (ProgressUpdate) -> Void
    ) async throws -> Result {
        let bytesPerFrame = width * height * 8
        guard bytesPerFrame > 0 else { throw ProcessorError.invalidMedia("系统补帧帧尺寸无效") }
        let plan = InterpolationTimelinePlan(
            sourceFrameCount: expectedSourceCount + (hasFollowingChunk ? 1 : 0),
            sourceFrameRate: sourceFrameRate,
            targetFrameRate: targetFrameRate,
            chunkFrameCount: hasFollowingChunk ? expectedSourceCount : nil
        )
        guard let plan else { throw ProcessorError.outputValidationFailed("无法建立系统补帧时间计划") }
        let configuration = VTFrameRateConversionConfiguration(
            frameWidth: width, frameHeight: height, usePrecomputedFlow: false,
            qualityPrioritization: .normal, revision: VTFrameRateConversionConfiguration.defaultRevision
        )
        guard let configuration else { throw ProcessorError.invalidOptions("系统补帧无法建立此尺寸的处理会话") }
        var pixelPool: CVPixelBufferPool?
        let poolAttributes: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_64RGBAHalf,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttributes as CFDictionary, pixelAttributes as CFDictionary, &pixelPool)
        let processor = VTFrameProcessor()
        do { try processor.startSession(configuration: configuration) }
        catch { throw ProcessorError.outputValidationFailed("系统补帧会话启动失败：\(error.localizedDescription)") }
        defer { processor.endSession() }

        var current = try await pair.readFrameAsync(byteCount: bytesPerFrame)
        guard !current.isEmpty else { throw ProcessorError.noFrames }
        var sourceCount = 1
        var currentIndex = 0
        var next: Data?
        var cutPairs = Set<Int>()
        var trailingSceneSignature: InterpolationSceneSignature?
        var outputCount = 0
        var lastPairLeft: Int?
        var lastPairRight: Int?
        var leftBuffer: CVPixelBuffer?
        var rightBuffer: CVPixelBuffer?
        var leftBufferIndex = -1
        var rightBufferIndex = -1
        let total = plan.outputFrameCount

        func readNext() async throws -> Data {
            let data = try await pair.readFrameAsync(byteCount: bytesPerFrame)
            guard data.count == bytesPerFrame else {
                throw ProcessorError.outputValidationFailed("系统补帧解码器少给一帧：应为 \(bytesPerFrame) 字节，实际为 \(data.count)")
            }
            sourceCount += 1
            let previousSignature = rawSceneSignature(current, width: width, height: height)
            let currentSignature = rawSceneSignature(data, width: width, height: height)
            if MediaProcessor.isInterpolationSceneCut(previousSignature, currentSignature) { cutPairs.insert(currentIndex) }
            trailingSceneSignature = currentSignature
            return data
        }

        for outputIndex in plan.outputStart..<plan.outputEnd {
            try processorCheckCancellation()
            let position = plan.sourcePosition(forOutputIndex: outputIndex)
            let left = max(0, position.left)
            while currentIndex < left {
                guard let nextData = next else { throw ProcessorError.outputValidationFailed("系统补帧源帧顺序中断") }
                current = nextData
                currentIndex += 1
                next = nil
            }
            let phase = Float(position.phaseNumerator) / Float(position.phaseDenominator)
            let frame: Data
            if position.phaseNumerator == 0 || left >= expectedSourceCount - 1 || cutPairs.contains(left) {
                frame = current
                lastPairLeft = nil
                lastPairRight = nil
            } else {
                if next == nil { next = try await readNext() }
                guard let right = next else { throw ProcessorError.outputValidationFailed("系统补帧缺少后一帧") }
                if leftBufferIndex != currentIndex {
                    if rightBufferIndex == currentIndex {
                        leftBuffer = rightBuffer
                    } else {
                        leftBuffer = makeBuffer(from: current, width: width, height: height, pool: pixelPool)
                    }
                    leftBufferIndex = currentIndex
                    rightBuffer = nil
                    rightBufferIndex = -1
                }
                if rightBufferIndex != currentIndex + 1 {
                    rightBuffer = makeBuffer(from: right, width: width, height: height, pool: pixelPool)
                    rightBufferIndex = currentIndex + 1
                }
                guard let leftBuffer, let rightBuffer else { throw ProcessorError.outputValidationFailed("系统补帧无法缓存 RGhA 源帧") }
                let submission: VTFrameRateConversionParameters.SubmissionMode
                if let lastPairLeft, let lastPairRight, lastPairLeft == left, lastPairRight == left + 1 {
                    submission = .sequentialReferencesUnchanged
                } else if let lastPairLeft, let lastPairRight, lastPairLeft + 1 == left, lastPairRight + 1 == left + 1 {
                    submission = .sequential
                } else {
                    submission = .random
                }
                frame = try await convert(
                    leftBuffer: leftBuffer, rightBuffer: rightBuffer, phase: phase,
                    sourceTime: FrameRateRational.from(sourceFrameRate)!.time(ofFrame: left),
                    nextTime: FrameRateRational.from(sourceFrameRate)!.time(ofFrame: left + 1),
                    destinationTime: FrameRateRational.from(targetFrameRate)!.time(ofFrame: outputIndex),
                    width: width, height: height, configuration: configuration,
                    processor: processor, submissionMode: submission, pool: pixelPool
                )
                lastPairLeft = left
                lastPairRight = left + 1
            }
            try await pair.writeFrameAsync(frame)
            outputCount += 1
            let percent = Double(outputCount) / Double(max(1, total))
            onProgress(ProgressUpdate(
                fraction: 0.2 + percent * 0.65,
                stage: "系统补帧直连",
                detail: "保留内存帧 · \(Int((percent * 100).rounded()))% · 已生成 \(outputCount)/\(total) 帧"
            ))
        }
        // The decoder must have produced exactly the planned source pictures.
        let expectedDecodedCount = expectedSourceCount + (hasFollowingChunk ? 1 : 0)
        while sourceCount < expectedDecodedCount {
            _ = try await readNext()
        }
        pair.finishInput()
        try await pair.waitForChildrenAsync()
        guard sourceCount == expectedDecodedCount else { throw ProcessorError.outputValidationFailed("系统补帧源帧数不完整") }
        if trailingSceneSignature == nil { trailingSceneSignature = rawSceneSignature(current, width: width, height: height) }
        return Result(sourceFrameCount: expectedSourceCount, outputFrameCount: outputCount, cutCount: cutPairs.count, trailingSceneSignature: trailingSceneSignature)
    }

    private func processorCheckCancellation() throws { try processor.checkCancellation() }

    @available(macOS 15.4, *)
    private func convert(
        leftBuffer: CVPixelBuffer, rightBuffer: CVPixelBuffer, phase: Float, sourceTime: CMTime, nextTime: CMTime,
        destinationTime: CMTime, width: Int, height: Int,
        configuration: VTFrameRateConversionConfiguration, processor: VTFrameProcessor,
        submissionMode: VTFrameRateConversionParameters.SubmissionMode, pool: CVPixelBufferPool?
    ) async throws -> Data {
        guard let destination = makeBuffer(width: width, height: height, pool: pool),
              let sourceFrame = VTFrameProcessorFrame(buffer: leftBuffer, presentationTimeStamp: sourceTime),
              let nextFrame = VTFrameProcessorFrame(buffer: rightBuffer, presentationTimeStamp: nextTime),
              let destinationFrame = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: destinationTime),
              let parameters = VTFrameRateConversionParameters(
                sourceFrame: sourceFrame, nextFrame: nextFrame, opticalFlow: nil,
                interpolationPhase: [phase], submissionMode: submissionMode,
                destinationFrames: [destinationFrame]
              ) else { throw ProcessorError.outputValidationFailed("系统补帧无法创建 RGhA 帧") }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: ProcessorError.outputValidationFailed("系统补帧失败：\(error.localizedDescription)")) }
                else { continuation.resume() }
            }
        }
        return rawData(from: destination, width: width, height: height)
    }

    @available(macOS 15.4, *)
    private func makeBuffer(from data: Data, width: Int, height: Int, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard let buffer = makeBuffer(width: width, height: height, pool: pool) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowWords = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<UInt16>.stride
        data.withUnsafeBytes { raw in
            let source = raw.bindMemory(to: UInt16.self)
            for y in 0..<height {
                let words = address.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).bindMemory(to: UInt16.self, capacity: rowWords)
                for x in 0..<(width * 4) {
                    words[x] = Float16(Float(source[y * width * 4 + x]) / 65535).bitPattern
                }
            }
        }
        return buffer
    }

    @available(macOS 15.4, *)
    private func makeBuffer(width: Int, height: Int, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        if let pool {
            var buffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess else { return nil }
            return buffer
        }
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_64RGBAHalf, attributes as CFDictionary, &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    @available(macOS 15.4, *)
    private func rawData(from buffer: CVPixelBuffer, width: Int, height: Int) -> Data {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var result = Data(count: width * height * 8)
        guard let address = CVPixelBufferGetBaseAddress(buffer) else { return result }
        let rowWords = CVPixelBufferGetBytesPerRow(buffer) / MemoryLayout<UInt16>.stride
        result.withUnsafeMutableBytes { raw in
            let destination = raw.bindMemory(to: UInt16.self)
            for y in 0..<height {
                let source = address.advanced(by: y * CVPixelBufferGetBytesPerRow(buffer)).bindMemory(to: UInt16.self, capacity: rowWords)
                for x in 0..<(width * 4) {
                    let value = min(1, max(0, Float(Float16(bitPattern: source[x]))))
                    destination[y * width * 4 + x] = UInt16((value * 65535).rounded())
                }
            }
        }
        return result
    }

    private func rawSceneSignature(_ data: Data, width: Int, height: Int) -> InterpolationSceneSignature {
        let sampleWidth = 32, sampleHeight = 32, bins = 8
        var rgb: [Double] = []; rgb.reserveCapacity(sampleWidth * sampleHeight * 3)
        var histogram = [Double](repeating: 0, count: bins * 3)
        data.withUnsafeBytes { raw in
            let pixels = raw.bindMemory(to: UInt16.self)
            for y in 0..<sampleHeight {
                let sourceY = min(height - 1, y * height / sampleHeight)
                for x in 0..<sampleWidth {
                    let sourceX = min(width - 1, x * width / sampleWidth)
                    let base = (sourceY * width + sourceX) * 4
                    for channel in 0..<3 {
                        let value = Double(pixels[base + channel]) / 65535
                        rgb.append(value)
                        histogram[channel * bins + min(bins - 1, Int(value * Double(bins)))] += 1
                    }
                }
            }
        }
        let normalization = Double(sampleWidth * sampleHeight)
        histogram = histogram.map { $0 / normalization }
        return InterpolationSceneSignature(rgb: rgb, histogram: histogram)
    }
}

final class DirectBinaryProcessPair: @unchecked Sendable {
    private let decoder: Process
    private let encoder: Process
    private let decoderOutput: Pipe
    private let encoderInput: Pipe
    private let decoderErrorPipe: Pipe
    private let encoderErrorPipe: Pipe
    private let decoderError: LockedBinaryOutput
    private let encoderError: LockedBinaryOutput
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.jiguang.vision.direct-pipe", qos: .userInitiated)
    private var encoderDidExit = false
    private var decoderDidExit = false
    private var stopped = false

    init(decoder: (URL, [String]), encoder: (URL, [String])) throws {
        self.decoder = Process(); self.encoder = Process()
        self.decoderOutput = Pipe(); self.encoderInput = Pipe()
        self.decoderErrorPipe = Pipe(); self.encoderErrorPipe = Pipe()
        self.decoderError = LockedBinaryOutput(); self.encoderError = LockedBinaryOutput()
        self.decoder.executableURL = decoder.0; self.decoder.arguments = decoder.1
        self.encoder.executableURL = encoder.0; self.encoder.arguments = encoder.1
        self.decoder.standardOutput = decoderOutput
        self.encoder.standardInput = encoderInput
        self.decoder.standardError = decoderErrorPipe; self.encoder.standardError = encoderErrorPipe
        self.decoderErrorPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let data = try? h.read(upToCount: 65_536), !data.isEmpty else { h.readabilityHandler = nil; return }
            self?.decoderError.append(data)
        }
        self.encoderErrorPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let data = try? h.read(upToCount: 65_536), !data.isEmpty else { h.readabilityHandler = nil; return }
            self?.encoderError.append(data)
        }
        self.decoder.standardInput = FileHandle.nullDevice
        self.encoder.standardOutput = FileHandle.nullDevice
        self.encoder.environment = ProcessInfo.processInfo.environment
        self.decoder.environment = ProcessInfo.processInfo.environment
        self.encoder.terminationHandler = { [weak self] _ in
            self?.lock.lock(); self?.encoderDidExit = true; self?.lock.unlock()
        }
        self.decoder.terminationHandler = { [weak self] _ in
            self?.lock.lock(); self?.decoderDidExit = true; self?.lock.unlock()
        }
    }

    func start() throws {
        try encoder.run()
        // Keep only the parent's write end. Retaining the read end here would
        // make a dead encoder look writable forever and defeat SIGPIPE/EPIPE.
        try? encoderInput.fileHandleForReading.close()
        try decoder.run()
        try? decoderOutput.fileHandleForWriting.close()
        _ = fcntl(encoderInput.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let flags = fcntl(encoderInput.fileHandleForWriting.fileDescriptor, F_GETFL, 0)
        _ = fcntl(encoderInput.fileHandleForWriting.fileDescriptor, F_SETFL, flags | O_NONBLOCK)
    }

    func readFrame(byteCount: Int) throws -> Data {
        var data = Data()
        let fd = decoderOutput.fileHandleForReading.fileDescriptor
        while data.count < byteCount {
            lock.lock(); let pairStopped = stopped; lock.unlock()
            if pairStopped { throw ProcessorError.cancelled }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN | POLLHUP), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 100)
            if ready < 0 { throw ProcessorError.processFailed(command: "ffmpeg raw decoder", code: errno, output: decoderError.value) }
            if ready == 0 { continue }
            var bytes = [UInt8](repeating: 0, count: min(65_536, byteCount - data.count))
            let count = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 { data.append(contentsOf: bytes.prefix(count)) }
            else if count == 0 { break }
            else if errno != EAGAIN && errno != EINTR { break }
        }
        return data
    }

    func readFrameAsync(byteCount: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do { continuation.resume(returning: try self.readFrame(byteCount: byteCount)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    func writeFrame(_ data: Data) throws {
        let fd = encoderInput.fileHandleForWriting.fileDescriptor
        var offset = 0
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < raw.count {
                lock.lock(); let pairStopped = stopped; lock.unlock()
                if pairStopped { throw ProcessorError.cancelled }
                let count = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if count > 0 { offset += count; continue }
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = Darwin.poll(&descriptor, 1, 100)
                    if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                        throw ProcessorError.processFailed(command: "ffmpeg raw encoder", code: EPIPE, output: encoderError.value)
                    }
                    continue
                }
                throw ProcessorError.processFailed(command: "ffmpeg raw encoder", code: terminationCode(of: encoder), output: encoderError.value)
            }
        }
        if !encoder.isRunning, terminationCode(of: encoder) != 0 {
            throw ProcessorError.processFailed(command: "ffmpeg raw encoder", code: terminationCode(of: encoder), output: encoderError.value)
        }
    }

    func writeFrameAsync(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do { try self.writeFrame(data); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    func finishInput() { try? encoderInput.fileHandleForWriting.close() }

    func waitForChildren() throws {
        decoder.waitUntilExit(); encoder.waitUntilExit()
        if terminationCode(of: decoder) != 0 {
            throw ProcessorError.processFailed(command: "ffmpeg raw decoder", code: terminationCode(of: decoder), output: decoderError.value)
        }
        if terminationCode(of: encoder) != 0 {
            throw ProcessorError.processFailed(command: "ffmpeg raw encoder", code: terminationCode(of: encoder), output: encoderError.value)
        }
    }

    func waitForChildrenAsync() async throws {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do { try self.waitForChildren(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func terminationCode(of process: Process) -> Int32 {
        guard !process.isRunning else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    func stop() {
        lock.lock(); if stopped { lock.unlock(); return }; stopped = true; lock.unlock()
        try? encoderInput.fileHandleForWriting.close()
        try? decoderOutput.fileHandleForReading.close()
        lock.lock(); let decoderExited = decoderDidExit; let encoderExited = encoderDidExit; lock.unlock()
        if !decoderExited, decoder.isRunning { decoder.terminate(); decoder.waitUntilExit() }
        if !encoderExited, encoder.isRunning { encoder.terminate(); encoder.waitUntilExit() }
    }
}

private final class LockedBinaryOutput: @unchecked Sendable {
    private let lock = NSLock(); private var data = Data()
    func append(_ value: Data) { guard !value.isEmpty else { return }; lock.lock(); data.append(value); lock.unlock() }
    var value: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data.suffix(1_048_576), as: UTF8.self) }
}

extension MediaProcessor {
    func hdrX265Parameters(input: URL, ffprobe: URL?) async -> String? {
        guard let ffprobe, let text = try? await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-select_streams", "v:0", "-show_frames", "-read_intervals", "%+#1", "-of", "json", input.path],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
            separatesStandardError: true
        ), let data = text.data(using: .utf8),
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let frames = object["frames"] as? [[String: Any]],
        let sideData = frames.first?["side_data_list"] as? [[String: Any]] else { return nil }
        func scaled(_ value: Any?, denominator: Int64) -> String? {
            guard let value = value as? String else { return nil }
            let parts = value.split(separator: "/")
            guard let numerator = Int64(parts.first ?? ""),
                  let sourceDenominator = parts.count > 1 ? Int64(parts[1]) : 1,
                  sourceDenominator != 0 else { return nil }
            let scaled = (Double(numerator) / Double(sourceDenominator) * Double(denominator)).rounded()
            guard let result = Int64(exactly: scaled) else { return nil }
            return String(result)
        }
        guard let master = sideData.first(where: { ($0["side_data_type"] as? String) == "Mastering display metadata" }),
              let redX = scaled(master["red_x"], denominator: 50_000), let redY = scaled(master["red_y"], denominator: 50_000),
              let greenX = scaled(master["green_x"], denominator: 50_000), let greenY = scaled(master["green_y"], denominator: 50_000),
              let blueX = scaled(master["blue_x"], denominator: 50_000), let blueY = scaled(master["blue_y"], denominator: 50_000),
              let whiteX = scaled(master["white_point_x"], denominator: 50_000), let whiteY = scaled(master["white_point_y"], denominator: 50_000),
              let minL = scaled(master["min_luminance"], denominator: 10_000), let maxL = scaled(master["max_luminance"], denominator: 10_000) else { return nil }
        let light = sideData.first(where: { ($0["side_data_type"] as? String) == "Content light level metadata" })
        let maxContent = light?["max_content"] as? Int
        let maxAverage = light?["max_average"] as? Int
        var result = "master-display=G(\(greenX),\(greenY))B(\(blueX),\(blueY))R(\(redX),\(redY))WP(\(whiteX),\(whiteY))L(\(maxL),\(minL))"
        if let maxContent, let maxAverage { result += ":max-cll=\(maxContent),\(maxAverage)" }
        return result
    }

    static func directRawExtractionArguments(input: URL, chunk: VideoChunkFrameRange, probe: MediaProbe, fieldOrder: VideoFieldOrder?, preserveHDR: Bool, includeFollowingFrame: Bool = false) -> [String] {
        let turnsExplicitly = fieldOrder != nil && probe.source.orientation.filter != nil
        var arguments = ["-hide_banner", "-loglevel", "warning", "-nostats", "-y", "-copyts"] + (turnsExplicitly ? ["-noautorotate"] : [])
        var filters: [String] = []
        if let fieldOrder { filters.append("bwdif=mode=send_frame:parity=\(fieldOrder.rawValue):deint=all") }
        let map = "0:v:\(probe.source.streamOrdinal)"
        var frameLimit: [String] = []
        if let timeline = probe.source.timeline {
            if chunk.firstFrame > 0 {
                let seek = timeline.seekTime(beforeFrame: chunk.firstFrame) - probe.containerStartTime
                if seek > 0 { arguments += ["-ss", decimalArgument(seek)] }
            }
            filters.append("setpts=PTS-\(decimalArgument(timeline.timestamps[0]))/TB")
            filters.append("fps=\(frameRateArgument(timeline.frameRate)):start_time=\(decimalArgument(Double(chunk.firstFrame) / timeline.frameRate)):round=near")
            let count = chunk.frameCount ?? max(1, timeline.frameCount - chunk.firstFrame)
            frameLimit = ["-frames:v", String(count + (includeFollowingFrame ? 1 : 0))]
        } else {
            if chunk.firstFrame > 0 {
                let seek = videoChunkBoundaryTime(beforeFrame: chunk.firstFrame, fps: probe.fps, videoStartTime: probe.videoStartTime) - videoChunkSeekPreroll - probe.containerStartTime
                if seek > 0 { arguments += ["-ss", decimalArgument(seek)] }
                let endFrame = chunk.firstFrame + (chunk.frameCount ?? probe.frameCount) + (includeFollowingFrame ? 1 : 0)
                filters.append("trim=start=\(decimalArgument(videoChunkBoundaryTime(beforeFrame: chunk.firstFrame, fps: probe.fps, videoStartTime: probe.videoStartTime))):end=\(decimalArgument(videoChunkBoundaryTime(beforeFrame: endFrame, fps: probe.fps, videoStartTime: probe.videoStartTime)))")
            } else if let count = chunk.frameCount {
                let endFrame = count + (includeFollowingFrame ? 1 : 0)
                filters.append("trim=end=\(decimalArgument(videoChunkBoundaryTime(beforeFrame: endFrame, fps: probe.fps, videoStartTime: probe.videoStartTime)))")
            }
        }
        arguments += ["-i", input.path, "-map", map]
        if !preserveHDR, let color = probe.source.color.extractionFilter { filters.append(color) }
        if turnsExplicitly, let turn = probe.source.orientation.filter { filters.append(turn) }
        filters.append("format=rgba64le")
        if !filters.isEmpty { arguments += ["-vf", filters.joined(separator: ",")] }
        return arguments + frameLimit + ["-fps_mode", "passthrough", "-f", "rawvideo", "-pix_fmt", "rgba64le", "pipe:1"]
    }

    static func directRawEncodingArguments(width: Int, height: Int, fps: Double, encoder: VideoEncoder, source: VideoSourceTraits, preserveHDR: Bool, output: URL, x265Parameters: String? = nil) -> [String] {
        let matrix = preserveHDR ? source.color.effectiveMatrix : "bt709"
        let range = preserveHDR ? source.color.effectiveRange : "tv"
        let primaries = preserveHDR ? source.color.effectivePrimaries : "bt709"
        let transfer = preserveHDR
            ? (source.color.transfer ?? (source.color.primaries == "bt2020" && source.color.bitDepth > 8 ? "bt2020-10" : source.color.effectiveTransfer))
            : "bt709"
        let scaleMatrix = (matrix == "bt2020nc" || matrix == "bt2020c") ? "bt2020" : matrix
        let shape = source.hasSquarePixels ? "" : ",setsar=\(source.pixelAspectWidth)/\(source.pixelAspectHeight)"
        let filter = "scale=trunc(iw/2)*2:trunc(ih/2)*2:out_color_matrix=\(scaleMatrix):out_range=\(range),format=\(encoder.pixelFormat)\(shape),setparams=range=\(range):color_primaries=\(primaries):color_trc=\(transfer):colorspace=\(matrix)"
        let metadata = x265Parameters.map { ["-x265-params", $0] } ?? []
        return ["-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y", "-f", "rawvideo", "-pix_fmt", "rgba64le", "-s", "\(width)x\(height)", "-framerate", frameRateArgument(fps), "-i", "pipe:0", "-an", "-vf", filter] + encoder.arguments + metadata + ["-pix_fmt", encoder.pixelFormat] + (encoder.isProRes ? [] : ["-movflags", "+faststart"]) + ["-color_range", range, "-color_primaries", primaries, "-color_trc", transfer, "-colorspace", matrix, output.path]
    }
}
