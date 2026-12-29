import CoreGraphics
import Foundation

package enum EngineBenchmark {
    typealias Measurement = EngineBenchmarkReport.Measurement

    /// Use the exact production prediction lane, RIFE arguments and system
    /// converter. Never touch queued media, existing outputs or presets.
    package static func run(
        tools: ToolchainStatus, store: BenchmarkStore = BenchmarkStore(),
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> EngineBenchmarkReport {
        let started = PhotoPerformance.now
        var models: [Measurement] = []
        for model in UpscaleModel.allCases {
            let scales = Set((2...4).map { model.inferenceScale(for: $0) }).sorted()
            for scale in scales {
                try Task.checkCancellation()
                let options = ProcessingOptions(scale: scale, model: model)
                let id = model.coreMLModelName(forInferenceScale: scale)
                progress("\(model.title) \(scale)×")
                guard let url = tools.coreMLModelURL(for: options, inferenceScale: scale) else {
                    models.append(Measurement(id, status: .unavailable, reason: "未找到编译模型"))
                    continue
                }
                do {
                    models.append(try await CoreMLUpscaleRunner.benchmark(url, scale: scale))
                } catch {
                    try Task.checkCancellation()
                    models.append(Measurement(id, status: .failed, reason: "模型加载、推理或画面校验失败"))
                }
            }
        }
        try Task.checkCancellation()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-benchmark-\(UUID())")
        let input = root.appendingPathComponent("source")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        try generateFrames(in: input)
        var rates: [Measurement] = []
        for engine in InterpolationEngine.allCases {
            try Task.checkCancellation()
            progress(engine.title)
            if engine == .system, !SystemInterpolationEngineAvailability.isSupported {
                rates.append(Measurement(engine.rawValue, status: .unavailable,
                                         reason: SystemInterpolationEngineAvailability.unavailableReason))
                continue
            }
            if engine == .rife, tools.rife == nil || tools.rifeModel == nil {
                rates.append(Measurement(engine.rawValue, status: .unavailable, reason: "未找到 RIFE 或配套模型"))
                continue
            }
            do {
                rates.append(try await interpolate(engine, tools: tools, input: input, root: root))
            } catch {
                try Task.checkCancellation()
                rates.append(Measurement(engine.rawValue, status: .failed, reason: "补帧或输出校验失败"))
            }
        }
        try Task.checkCancellation()
        let report = EngineBenchmarkReport(models: models, interpolation: rates, elapsedSeconds: PhotoPerformance.now - started)
        if report.canSave { try store.save(report) }
        return report
    }

    private static let width = 1280, height = 720, frameCount = 12

    private static func generateFrames(in folder: URL) throws {
        for index in 0..<frameCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw ProcessorError.noFrames }
                for y in stride(from: 0, to: height, by: 40) {
                    for x in stride(from: -80, to: width, by: 40) {
                        bitmap.setFillColor(red: CGFloat((x + 80) % 360) / 360, green: CGFloat(y) / CGFloat(height),
                                            blue: CGFloat((x + 80 + y) % 440) / 440, alpha: 1)
                        bitmap.fill(CGRect(x: x + 5 * index, y: y, width: 40, height: 40))
                    }
                }
                bitmap.setFillColor(gray: 1, alpha: 1)
                bitmap.fillEllipse(in: CGRect(x: 120 + index * 12, y: 175, width: 200, height: 200))
                guard let image = bitmap.makeImage() else { throw ProcessorError.noFrames }
                let file = folder.appendingPathComponent(String(format: "%08d.png", index + 1))
                try ImageOutputEncoder.write(image, to: file, format: .png, quality: .high,
                                             capture: nil, preserveLocation: false)
            }
        }
    }

    private static func interpolate(
        _ engine: InterpolationEngine, tools: ToolchainStatus, input: URL, root: URL
    ) async throws -> Measurement {
        let output = root.appendingPathComponent(engine.rawValue)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let count = frameCount * 2
        let processor = MediaProcessor()
        let started = PhotoPerformance.now
        switch engine {
        case .rife:
            guard let rife = tools.rife, let model = tools.rifeModel else { throw ProcessorError.noFrames }
            _ = try await processor.runner.run(
                executable: rife,
                arguments: MediaProcessor.rifeArguments(input: input, output: output, generatedFrameCount: count,
                                                         model: model, width: width, height: height),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
            )
        case .system:
            try await SystemFrameRateConversionRunner(processor: processor).interpolate(
                input: input, output: output, sourceFrameCount: frameCount, sourceFrameRate: 30,
                targetFrameRate: 60, chunkFirstFrame: 0, totalSourceFrameCount: frameCount,
                hasLeadingContext: false
            )
        }
        let elapsed = PhotoPerformance.now - started
        let frames = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard frames.count == count else { throw ProcessorError.noFrames }
        for (index, frame) in frames.enumerated() {
            try Task.checkCancellation()
            try ImageOutputEncoder.validateEncoded(frame, expectedWidth: width, expectedHeight: height, expectsAlpha: false)
            let reference = input.appendingPathComponent(String(format: "%08d.png", index / 2 + 1))
            // A successful exit, a valid header and a single good frame
            // cannot establish that the converter produced the whole sequence.
            _ = try ImageQualityAuditor.auditDecoded(input: reference, output: frame, profile: .faithful)
        }
        return try Measurement(engine.rawValue, width: width, height: height, count: count, seconds: elapsed, frames: true)
    }
}
