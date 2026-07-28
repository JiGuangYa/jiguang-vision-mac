import Foundation

public struct PercentProgressCoalescer: Sendable {
    public let expectedItemCount: Int?
    public let minimumStep: Double
    public private(set) var observedItemCount = 0
    public private(set) var lastEmittedPercent: Double?

    public init(expectedItemCount: Int? = nil, minimumStep: Double = 1) {
        self.expectedItemCount = expectedItemCount.flatMap { $0 > 0 ? $0 : nil }
        self.minimumStep = max(0.01, minimumStep)
    }

    public mutating func consume(reportedPercent: Double) -> Double? {
        guard reportedPercent.isFinite else { return nil }
        if expectedItemCount != nil { observedItemCount += 1 }

        let inferredPercent = expectedItemCount.map {
            min(100, Double(observedItemCount) / Double($0) * 100)
        } ?? 0
        var effectivePercent = min(100, max(0, max(reportedPercent, inferredPercent)))
        if let lastEmittedPercent {
            effectivePercent = max(lastEmittedPercent, effectivePercent)
            guard lastEmittedPercent < 100 else { return nil }
            guard effectivePercent >= 100 || effectivePercent - lastEmittedPercent >= minimumStep else {
                return nil
            }
        }
        lastEmittedPercent = effectivePercent
        return effectivePercent
    }
}

private final class LockedPercentProgressCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    private var coalescer: PercentProgressCoalescer

    init(expectedItemCount: Int?) {
        coalescer = PercentProgressCoalescer(expectedItemCount: expectedItemCount)
    }

    func consume(reportedPercent: Double) -> (percent: Double, completed: Int, expected: Int?)? {
        lock.lock()
        defer { lock.unlock() }
        guard let percent = coalescer.consume(reportedPercent: reportedPercent) else { return nil }
        return (percent, coalescer.observedItemCount, coalescer.expectedItemCount)
    }
}

public struct InterpolationChunkFramePlan: Sendable, Equatable {
    public let inputFrameCount: Int
    public let generatedFrameCount: Int
    public let discardedTrailingFrameCount: Int
    public let retainedFrameCount: Int

    fileprivate init(
        inputFrameCount: Int,
        generatedFrameCount: Int,
        discardedTrailingFrameCount: Int,
        retainedFrameCount: Int
    ) {
        self.inputFrameCount = inputFrameCount
        self.generatedFrameCount = generatedFrameCount
        self.discardedTrailingFrameCount = discardedTrailingFrameCount
        self.retainedFrameCount = retainedFrameCount
    }
}

public final class MediaProcessor: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (ProgressUpdate) -> Void
    public typealias EncoderFallbackHandler = @Sendable (EncoderFallbackRequest) async -> Bool

    /// Temporary video frames favor fast, lossless PNG encoding. Level 1 keeps
    /// decoded pixels identical while avoiding the much heavier default zlib
    /// work; final user-facing PNGs retain their existing compression policy.
    public static let intermediatePNGCompressionLevel = 1

    /// The storage budget remains the primary chunk limit. This ceiling keeps
    /// directory sizes bounded while avoiding needless model/process restarts
    /// for low-resolution and interpolation-only videos.
    public static let maximumVideoChunkFrames = 600

    /// Converts the usable storage budget into a bounded source-frame count.
    /// The minimum guarantees forward progress; the maximum prevents tiny
    /// media from creating directories with an excessive number of entries.
    public static func videoChunkFrameCount(
        storageBudgetBytes: Double,
        estimatedBytesPerSourceFrame: Double,
        minimumFrames: Int = 8
    ) -> Int {
        let minimum = max(1, minimumFrames)
        guard storageBudgetBytes.isFinite,
              estimatedBytesPerSourceFrame.isFinite,
              storageBudgetBytes >= 0,
              estimatedBytesPerSourceFrame > 0 else {
            return minimum
        }
        let budgetFrames = storageBudgetBytes / max(1, estimatedBytesPerSourceFrame)
        return max(minimum, Int(min(Double(Self.maximumVideoChunkFrames), budgetFrames)))
    }

    /// RIFE pads the final source frame to reach `N * factor` outputs. For a
    /// non-final chunk those padded frames would create a pause and omit the
    /// interpolation across the chunk boundary. The next chunk therefore
    /// prepends the preceding source frame, while every non-final chunk drops
    /// its padded final block. Across all chunks the retained total remains
    /// exactly `sourceFrameCount * factor` with the same pairwise results as a
    /// single uninterrupted RIFE invocation.
    public static func interpolationChunkFramePlan(
        sourceFrameCount: Int,
        interpolationFactor: Int,
        hasLeadingContext: Bool,
        hasFollowingChunk: Bool
    ) -> InterpolationChunkFramePlan? {
        guard sourceFrameCount > 0, interpolationFactor > 1 else { return nil }
        let leadingContextCount = hasLeadingContext ? 1 : 0
        let (inputFrameCount, inputOverflow) = sourceFrameCount.addingReportingOverflow(leadingContextCount)
        guard !inputOverflow else { return nil }
        let (generatedFrameCount, outputOverflow) = inputFrameCount.multipliedReportingOverflow(
            by: interpolationFactor
        )
        guard !outputOverflow else { return nil }
        let discardedTrailingFrameCount = hasFollowingChunk ? interpolationFactor : 0
        guard generatedFrameCount > discardedTrailingFrameCount else { return nil }
        return InterpolationChunkFramePlan(
            inputFrameCount: inputFrameCount,
            generatedFrameCount: generatedFrameCount,
            discardedTrailingFrameCount: discardedTrailingFrameCount,
            retainedFrameCount: generatedFrameCount - discardedTrailingFrameCount
        )
    }

    private let runner: ProcessRunner
    private let generativeProcessor: GenerativeImageProcessor
    private let cancellationLock = NSLock()
    private var cancellationRequested = false

    public init(
        runner: ProcessRunner = ProcessRunner(),
        generativeProcessor: GenerativeImageProcessor = GenerativeImageProcessor()
    ) {
        self.runner = runner
        self.generativeProcessor = generativeProcessor
    }

    public func cancel() {
        markCancellationRequested()
        runner.cancel()
    }

    /// Cancels the active external tool and does not return until that child
    /// has actually exited. App termination uses this stronger boundary so a
    /// delayed SIGKILL cannot be lost when the parent process disappears.
    public func cancelAndWait() async {
        markCancellationRequested()
        await runner.cancelAndWait()
    }

    private func markCancellationRequested() {
        cancellationLock.lock()
        cancellationRequested = true
        cancellationLock.unlock()
    }

    public func process(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        encoderFallbackHandler: EncoderFallbackHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> [URL] {
        resetCancellation()
        let tools = try validatedTools(for: mode, options: options)
        guard !inputs.isEmpty else { return [] }

        var outputs: [URL] = []
        let encoderSelections = EncoderSelectionCache()
        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let mappedProgress = mappedProgressHandler(
                index: index,
                count: inputs.count,
                input: input,
                progress: progress
            )
            let output = try await processSingle(
                input,
                mode: mode,
                options: options,
                tools: tools,
                encoderSelections: encoderSelections,
                encoderFallbackHandler: encoderFallbackHandler,
                progress: mappedProgress
            )
            outputs.append(output)
            mappedProgress(ProgressUpdate(fraction: 1, stage: "已完成", detail: output.path, kind: .completedFile))
        }
        return outputs
    }

    /// Processes every file independently. Invalid media or a failed quality
    /// gate is recorded for that item while later files continue. Cancellation,
    /// invalid global options, and an unavailable toolchain still terminate the
    /// whole batch because retrying individual files cannot fix those states.
    public func processBatch(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        encoderFallbackHandler: EncoderFallbackHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        resetCancellation()
        let tools = try validatedTools(for: mode, options: options)
        guard !inputs.isEmpty else { return BatchProcessingReport(outputs: [], failures: []) }

        if mode == .imageUpscale,
           options.imageEngine == .faithful,
           inputs.count > 1 {
            return try await processFaithfulImageGroups(
                inputs: inputs,
                options: options,
                tools: tools,
                progress: progress
            )
        }
        return try await processBatchIndividually(
            inputs: inputs,
            mode: mode,
            options: options,
            tools: tools,
            encoderFallbackHandler: encoderFallbackHandler,
            progress: progress
        )
    }

    private func processBatchIndividually(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderFallbackHandler: EncoderFallbackHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        var outputs: [URL] = []
        var failures: [BatchProcessingFailure] = []
        let encoderSelections = EncoderSelectionCache()
        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let mappedProgress = mappedProgressHandler(
                index: index,
                count: inputs.count,
                input: input,
                progress: progress
            )
            do {
                let output = try await processSingle(
                    input,
                    mode: mode,
                    options: options,
                    tools: tools,
                    encoderSelections: encoderSelections,
                    encoderFallbackHandler: encoderFallbackHandler,
                    progress: mappedProgress
                )
                outputs.append(output)
                mappedProgress(ProgressUpdate(
                    fraction: 1,
                    stage: "已完成",
                    detail: output.path,
                    kind: .completedFile
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ProcessorError {
                if case .cancelled = error { throw error }
                if case .encoderFallbackDeclined = error { throw error }
                failures.append(BatchProcessingFailure(input: input, message: error.localizedDescription))
                mappedProgress(ProgressUpdate(
                    fraction: 1,
                    stage: "文件处理失败",
                    detail: "\(input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile
                ))
            } catch {
                failures.append(BatchProcessingFailure(input: input, message: error.localizedDescription))
                mappedProgress(ProgressUpdate(
                    fraction: 1,
                    stage: "文件处理失败",
                    detail: "\(input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile
                ))
            }
        }
        return BatchProcessingReport(outputs: outputs, failures: failures)
    }

    /// Processes adjacent inputs that share an output directory with one
    /// Real-ESRGAN invocation per group. Keeping groups contiguous preserves
    /// the user-visible completion order even when a selection spans folders.
    private func processFaithfulImageGroups(
        inputs: [URL],
        options: ProcessingOptions,
        tools: ToolchainStatus,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        let ranges = Self.faithfulImageBatchRanges(
            inputs: inputs,
            outputDirectory: options.outputDirectory
        )
        var outputs: [URL] = []
        var failures: [BatchProcessingFailure] = []

        for (groupIndex, range) in ranges.enumerated() {
            try checkCancellation()
            let groupInputs = Array(inputs[range])
            guard let firstInput = groupInputs.first else { continue }
            let base = Double(range.lowerBound) / Double(inputs.count)
            let span = Double(range.count) / Double(inputs.count)
            let groupedProgress: ProgressHandler = { update in
                progress(ProgressUpdate(
                    fraction: base + update.fraction * span,
                    stage: update.stage,
                    detail: update.detail,
                    kind: update.kind,
                    input: update.input
                ))
            }

            let report: BatchProcessingReport
            if groupInputs.count > 1 {
                groupedProgress(ProgressUpdate(
                    fraction: 0,
                    stage: "批量图片分组 \(groupIndex + 1)/\(ranges.count)",
                    detail: "同一输出目录复用一次模型 · \(groupInputs.count) 张",
                    kind: .log,
                    input: firstInput
                ))
                report = try await processFaithfulImageBatch(
                    inputs: groupInputs,
                    options: options,
                    tools: tools,
                    outputDirectory: Self.outputDirectory(for: firstInput, override: options.outputDirectory),
                    progress: groupedProgress
                )
            } else {
                report = try await processBatchIndividually(
                    inputs: groupInputs,
                    mode: .imageUpscale,
                    options: options,
                    tools: tools,
                    encoderFallbackHandler: nil,
                    progress: groupedProgress
                )
            }
            outputs.append(contentsOf: report.outputs)
            failures.append(contentsOf: report.failures)
        }
        return BatchProcessingReport(outputs: outputs, failures: failures)
    }

    private struct FaithfulImageBatchItem: Sendable {
        let index: Int
        let input: URL
        let preparedInput: URL
        let inputWidth: Int
        let inputHeight: Int
        let preferredOutput: URL
        let inferenceOutput: URL
        let stagedOutput: URL
    }

    private struct FaithfulImageAuditOutcome: Sendable {
        let position: Int
        let metrics: ImageQualityMetrics?
        let failure: String?
    }

    /// ImageIO may internally parallelize decoding, so quality audits use at
    /// most half of the active CPUs and never more than four workers. This
    /// removes the serial batch tail without allowing large PNGs to create an
    /// unbounded decompression or memory spike.
    public static func imageQualityAuditConcurrency(activeProcessorCount: Int) -> Int {
        min(4, max(1, activeProcessorCount / 2))
    }

    /// Returns stable contiguous groups whose inputs resolve to the same output
    /// directory. Groups are intentionally not reordered: completion events,
    /// atomic commits, failures, and the final report remain in input order.
    public static func faithfulImageBatchRanges(
        inputs: [URL],
        outputDirectory override: URL?
    ) -> [Range<Int>] {
        guard !inputs.isEmpty else { return [] }
        if override != nil { return [0..<inputs.count] }

        var ranges: [Range<Int>] = []
        var start = 0
        var previousDirectory = outputDirectory(for: inputs[0], override: nil).path
        for index in inputs.indices.dropFirst() {
            let directory = outputDirectory(for: inputs[index], override: nil).path
            if directory != previousDirectory {
                ranges.append(start..<index)
                start = index
                previousDirectory = directory
            }
        }
        ranges.append(start..<inputs.count)
        return ranges
    }

    /// Builds stable, contiguous subprocess groups constrained by both item
    /// count and decoded pixel volume. A single oversized image is still
    /// admitted so callers always make progress.
    public static func imageSubprocessBatchRanges(
        pixelCounts: [Int64],
        maximumItems: Int = 32,
        maximumPixels: Int64 = 96_000_000
    ) -> [Range<Int>] {
        guard !pixelCounts.isEmpty else { return [] }
        let itemLimit = max(1, maximumItems)
        let pixelLimit = max(1, maximumPixels)
        var ranges: [Range<Int>] = []
        var start = 0
        var accumulatedPixels: Int64 = 0

        for index in pixelCounts.indices {
            let pixels = max(1, pixelCounts[index])
            let wouldOverflow = accumulatedPixels > Int64.max - pixels
            let exceedsItemLimit = index - start >= itemLimit
            let exceedsPixelLimit = accumulatedPixels > 0
                && (wouldOverflow || accumulatedPixels + pixels > pixelLimit)
            if exceedsItemLimit || exceedsPixelLimit {
                ranges.append(start..<index)
                start = index
                accumulatedPixels = 0
            }
            accumulatedPixels = accumulatedPixels > Int64.max - pixels
                ? Int64.max
                : accumulatedPixels + pixels
        }
        ranges.append(start..<pixelCounts.count)
        return ranges
    }

    /// Real-ESRGAN can consume a directory, so images that share an output
    /// volume reuse one model/GPU initialization. Preparation and validation
    /// stay per-file: malformed inputs and missing/bad outputs are isolated in
    /// the same report rather than aborting valid neighbors.
    private func processFaithfulImageBatch(
        inputs: [URL],
        options: ProcessingOptions,
        tools: ToolchainStatus,
        outputDirectory: URL,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        guard let realESRGAN = tools.realESRGAN,
              let realESRGANModels = tools.realESRGANModels,
              let ffmpeg = tools.ffmpeg else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-batch-\(UUID().uuidString)", isDirectory: true)
        let preparedDirectory = workRoot.appendingPathComponent("prepared", isDirectory: true)
        let inferenceDirectory = workRoot.appendingPathComponent("inference", isDirectory: true)
        let finalDirectory = workRoot.appendingPathComponent("final", isDirectory: true)
        try FileManager.default.createDirectory(at: preparedDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inferenceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: finalDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        progress(ProgressUpdate(
            fraction: 0,
            stage: "记录暂存目录",
            detail: workRoot.path,
            kind: .workingDirectory,
            input: inputs.first
        ))

        let inferenceScale = options.model.inferenceScale(for: options.scale)
        var items: [FaithfulImageBatchItem] = []
        var outputsByIndex = Array<URL?>(repeating: nil, count: inputs.count)
        var failuresByIndex = Array<String?>(repeating: nil, count: inputs.count)

        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let fraction = 0.1 * Double(index + 1) / Double(inputs.count)
            do {
                guard SupportedMedia.accepts(input, for: .imageUpscale) else {
                    throw ProcessorError.unsupportedInput(input)
                }
                let orientedSize = try ImageQualityAuditor.orientedPixelSize(at: input)
                guard orientedSize.width > 0, orientedSize.height > 0 else {
                    throw ProcessorError.invalidMedia("无法读取图片尺寸：\(input.lastPathComponent)")
                }
                let identifier = String(format: "%08d", index)
                let orientation = ImageQualityAuditor.orientation(at: input)
                let preparedInput: URL
                if orientation != 1 {
                    progress(ProgressUpdate(
                        fraction: fraction,
                        stage: "准备批量图片 · \(index + 1)/\(inputs.count)",
                        detail: "应用 EXIF 方向 \(orientation)：\(input.lastPathComponent)",
                        input: input
                    ))
                    preparedInput = preparedDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                    try await Task.detached(priority: .userInitiated) {
                        try ImageQualityAuditor.writeOrientationNormalizedPNG(from: input, to: preparedInput)
                    }.value
                } else if SupportedMedia.nativeUpscaleExtensions.contains(input.pathExtension.lowercased()) {
                    preparedInput = preparedDirectory.appendingPathComponent(identifier)
                        .appendingPathExtension(input.pathExtension.lowercased())
                    try stageBatchInput(from: input, to: preparedInput)
                } else {
                    progress(ProgressUpdate(
                        fraction: fraction,
                        stage: "准备批量图片 · \(index + 1)/\(inputs.count)",
                        detail: "转换图片格式：\(input.lastPathComponent)",
                        input: input
                    ))
                    preparedInput = preparedDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                    _ = try await runner.run(
                        executable: ffmpeg,
                        arguments: [
                            "-hide_banner", "-loglevel", "warning", "-y",
                            "-i", input.path, "-frames:v", "1", preparedInput.path,
                        ],
                        maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                        onOutput: logForwarder(stage: "转换图片格式", progress: progress)
                    )
                }
                let preferredOutput = uniqueOutputURL(
                    directory: outputDirectory,
                    baseName: "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x",
                    extension: "png"
                )
                let inferenceOutput = inferenceDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                let stagedOutput = inferenceScale == options.scale
                    ? inferenceOutput
                    : finalDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                items.append(FaithfulImageBatchItem(
                    index: index,
                    input: input,
                    preparedInput: preparedInput,
                    inputWidth: orientedSize.width,
                    inputHeight: orientedSize.height,
                    preferredOutput: preferredOutput,
                    inferenceOutput: inferenceOutput,
                    stagedOutput: stagedOutput
                ))
            } catch {
                try rethrowIfCancelled(error)
                failuresByIndex[index] = error.localizedDescription
                progress(ProgressUpdate(
                    fraction: fraction,
                    stage: "文件处理失败",
                    detail: "\(input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile,
                    input: input
                ))
            }
        }

        if !items.isEmpty {
            try checkCancellation()
            progress(ProgressUpdate(
                fraction: 0.1,
                stage: "AI 批量图片超分",
                detail: "一次加载 \(options.model.title) · \(items.count) 张 · \(options.scale)x"
            ))
            do {
                let engineOutput = try await runner.run(
                    executable: realESRGAN,
                    arguments: realESRGANArguments(
                        input: preparedDirectory,
                        output: inferenceDirectory,
                        models: realESRGANModels,
                        options: options,
                        inferenceScale: inferenceScale
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: percentForwarder(
                        start: 0.1,
                        end: 0.78,
                        stage: "AI 批量图片超分",
                        expectedItemCount: items.count,
                        progress: progress
                    )
                )
                if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                    throw ProcessorError.missingTools(issue)
                }
            } catch {
                try rethrowIfCancelled(error)
                for item in items {
                    failuresByIndex[item.index] = error.localizedDescription
                    progress(ProgressUpdate(
                        fraction: 0.8,
                        stage: "文件处理失败",
                        detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                        kind: .failedFile,
                        input: item.input
                    ))
                }
                items.removeAll()
            }
        }

        var inferenceReadyItems: [FaithfulImageBatchItem] = []
        for item in items {
            try checkCancellation()
            guard FileManager.default.fileExists(atPath: item.inferenceOutput.path) else {
                let message = ProcessorError.invalidMedia("超分工具没有生成输出文件").localizedDescription
                failuresByIndex[item.index] = message
                progress(ProgressUpdate(
                    fraction: 0.8,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(message)",
                    kind: .failedFile,
                    input: item.input
                ))
                continue
            }
            inferenceReadyItems.append(item)
        }

        if inferenceScale != options.scale, !inferenceReadyItems.isEmpty {
            let resizeFailures = try await batchImageResizeFailures(
                items: inferenceReadyItems,
                inferenceScale: inferenceScale,
                requestedScale: options.scale,
                ffmpeg: ffmpeg,
                progress: progress
            )
            for item in inferenceReadyItems {
                guard let message = resizeFailures[item.index] else { continue }
                failuresByIndex[item.index] = message
                progress(ProgressUpdate(
                    fraction: 0.88,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(message)",
                    kind: .failedFile,
                    input: item.input
                ))
            }
        }

        var validationItems: [FaithfulImageBatchItem] = []
        for item in inferenceReadyItems where failuresByIndex[item.index] == nil {
            try checkCancellation()
            do {
                try validateImageOutputMetadata(
                    item.stagedOutput,
                    expectedWidth: item.inputWidth * options.scale,
                    expectedHeight: item.inputHeight * options.scale
                )
                validationItems.append(item)
            } catch {
                try rethrowIfCancelled(error)
                failuresByIndex[item.index] = error.localizedDescription
                progress(ProgressUpdate(
                    fraction: 0.9,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                    kind: .failedFile,
                    input: item.input
                ))
            }
        }

        if !validationItems.isEmpty {
            let decodeFailures = try await batchImageDecodeFailures(
                items: validationItems,
                requestedScale: options.scale,
                ffmpeg: ffmpeg,
                progress: progress
            )
            for item in validationItems {
                guard let message = decodeFailures[item.index] else { continue }
                failuresByIndex[item.index] = message
                progress(ProgressUpdate(
                    fraction: 0.92,
                    stage: "文件处理失败",
                    detail: "\(item.input.lastPathComponent)：\(message)",
                    kind: .failedFile,
                    input: item.input
                ))
            }
        }

        let qualityItems = validationItems.filter { failuresByIndex[$0.index] == nil }
        if !qualityItems.isEmpty {
            let concurrency = min(
                qualityItems.count,
                Self.imageQualityAuditConcurrency(
                    activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
                )
            )
            progress(ProgressUpdate(
                fraction: 0.92,
                stage: "并行结构质量闸门",
                detail: "最多 \(concurrency) 路 · 共 \(qualityItems.count) 张 · 保持原顺序提交"
            ))

            try await withThrowingTaskGroup(of: FaithfulImageAuditOutcome.self) { group in
                var nextToSchedule = 0
                var nextToCommit = 0
                var pending: [Int: FaithfulImageAuditOutcome] = [:]

                func schedule(_ position: Int) {
                    let item = qualityItems[position]
                    group.addTask(priority: .utility) {
                        do {
                            try Task.checkCancellation()
                            let metrics = try ImageQualityAuditor.audit(
                                input: item.preparedInput,
                                output: item.stagedOutput,
                                profile: .faithful
                            )
                            try Task.checkCancellation()
                            return FaithfulImageAuditOutcome(
                                position: position,
                                metrics: metrics,
                                failure: nil
                            )
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return FaithfulImageAuditOutcome(
                                position: position,
                                metrics: nil,
                                failure: error.localizedDescription
                            )
                        }
                    }
                }

                while nextToSchedule < concurrency {
                    schedule(nextToSchedule)
                    nextToSchedule += 1
                }

                while let outcome = try await group.next() {
                    try checkCancellation()
                    pending[outcome.position] = outcome
                    if nextToSchedule < qualityItems.count {
                        schedule(nextToSchedule)
                        nextToSchedule += 1
                    }

                    while let ready = pending.removeValue(forKey: nextToCommit) {
                        try checkCancellation()
                        let item = qualityItems[nextToCommit]
                        let base = 0.92 + 0.08 * Double(nextToCommit) / Double(qualityItems.count)
                        let end = 0.92 + 0.08 * Double(nextToCommit + 1) / Double(qualityItems.count)

                        if let quality = ready.metrics {
                            do {
                                progress(ProgressUpdate(
                                    fraction: max(base, end - 0.005),
                                    stage: "结构质量闸门 · \(nextToCommit + 1)/\(qualityItems.count)",
                                    detail: quality.summary,
                                    kind: .log,
                                    input: item.input
                                ))
                                let output = try commitValidatedOutput(
                                    stagedOutput: item.stagedOutput,
                                    preferredDestination: item.preferredOutput
                                )
                                outputsByIndex[item.index] = output
                                progress(ProgressUpdate(
                                    fraction: end,
                                    stage: "已完成",
                                    detail: output.path,
                                    kind: .completedFile,
                                    input: item.input
                                ))
                            } catch {
                                try rethrowIfCancelled(error)
                                failuresByIndex[item.index] = error.localizedDescription
                                progress(ProgressUpdate(
                                    fraction: end,
                                    stage: "文件处理失败",
                                    detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                                    kind: .failedFile,
                                    input: item.input
                                ))
                            }
                        } else {
                            let message = ready.failure ?? "图片质量审计失败"
                            failuresByIndex[item.index] = message
                            progress(ProgressUpdate(
                                fraction: end,
                                stage: "文件处理失败",
                                detail: "\(item.input.lastPathComponent)：\(message)",
                                kind: .failedFile,
                                input: item.input
                            ))
                        }
                        nextToCommit += 1
                    }
                }
            }
        }

        let outputs = outputsByIndex.compactMap { $0 }
        let failures = inputs.enumerated().compactMap { index, input -> BatchProcessingFailure? in
            failuresByIndex[index].map { BatchProcessingFailure(input: input, message: $0) }
        }
        return BatchProcessingReport(outputs: outputs, failures: failures)
    }

    private func validatedTools(for mode: TaskMode, options: ProcessingOptions) throws -> ToolchainStatus {
        if let issue = options.validationIssue(for: mode) {
            throw ProcessorError.invalidOptions(issue)
        }
        let tools = ToolLocator.discover()
        guard tools.isReady(for: mode, options: options) else {
            throw ProcessorError.missingTools(tools.missingSummary(for: mode, options: options))
        }
        if mode.performsUpscale,
           !options.usesGenerativeImageEngine(for: mode),
           let modelDirectory = tools.realESRGANModels,
           !options.model.isAvailable(in: modelDirectory) {
            throw ProcessorError.missingTools("缺少超分模型：\(options.model.title)")
        }
        return tools
    }

    private func mappedProgressHandler(
        index: Int,
        count: Int,
        input: URL,
        progress: @escaping ProgressHandler
    ) -> ProgressHandler {
        let base = Double(index) / Double(count)
        let span = 1.0 / Double(count)
        return { update in
            progress(ProgressUpdate(
                fraction: base + update.fraction * span,
                stage: update.stage,
                detail: update.detail,
                kind: update.kind,
                input: update.input ?? input
            ))
        }
    }

    private func processSingle(
        _ input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderSelections: EncoderSelectionCache,
        encoderFallbackHandler: EncoderFallbackHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard SupportedMedia.accepts(input, for: mode) else {
            throw ProcessorError.unsupportedInput(input)
        }
        if mode == .imageUpscale {
            if options.usesGenerativeImageEngine(for: mode) {
                return try await processGenerativeImage(input, options: options, tools: tools, progress: progress)
            }
            return try await processImage(input, options: options, tools: tools, progress: progress)
        }
        return try await processVideo(
            input,
            mode: mode,
            options: options,
            tools: tools,
            encoderSelections: encoderSelections,
            encoderFallbackHandler: encoderFallbackHandler,
            progress: progress
        )
    }

    private func processGenerativeImage(
        _ input: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let modelDirectory = tools.generativeModels else {
            throw ProcessorError.missingTools("缺少 VOSR 生成式模型包")
        }
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory)
        let output = uniqueOutputURL(
            directory: outputDirectory,
            baseName: "\(input.deletingPathExtension().lastPathComponent)-GenAI-4x",
            extension: "png"
        )
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        progress(ProgressUpdate(
            fraction: 0,
            stage: "记录暂存目录",
            detail: workRoot.path,
            kind: .workingDirectory
        ))
        let stagedOutput = workRoot.appendingPathComponent("generated.png")
        do {
            try await generativeProcessor.process(
                input: input,
                output: stagedOutput,
                modelDirectory: modelDirectory,
                seed: options.generativeSeed,
                colorAlignment: options.generativeColorAlignment,
                progress: progress,
                checkCancellation: { [weak self] in
                    guard let self else { throw ProcessorError.cancelled }
                    try self.checkCancellation()
                }
            )
            try checkCancellation()
            progress(ProgressUpdate(
                fraction: 0.995,
                stage: "质量闸门",
                detail: "检查空白、透明、结构失配与重复拼块"
            ))
            let quality = try await Task.detached(priority: .utility) {
                try ImageQualityAuditor.audit(input: input, output: stagedOutput, profile: .generative)
            }.value
            progress(ProgressUpdate(
                fraction: 0.995,
                stage: "质量闸门",
                detail: quality.summary,
                kind: .log
            ))
        } catch {
            throw error
        }
        return try commitValidatedOutput(stagedOutput: stagedOutput, preferredDestination: output)
    }

    public func probe(_ input: URL) async throws -> MediaProbe {
        let tools = ToolLocator.discover()
        guard let ffprobe = tools.ffprobe else { throw ProcessorError.missingTools("缺少 FFprobe") }
        return try await probe(input, ffprobe: ffprobe)
    }

    /// Audits an already-produced video without modifying it. Used by the CLI,
    /// regression fixtures, and support workflows to reproduce output validation.
    public func auditVideoOutput(
        input: URL,
        output: URL,
        expectedScale: Int,
        expectedFPS: Double,
        expectedFrameCount: Int? = nil
    ) async throws {
        let tools = ToolLocator.discover()
        guard let ffmpeg = tools.ffmpeg, let ffprobe = tools.ffprobe else {
            throw ProcessorError.missingTools("缺少 FFmpeg/FFprobe")
        }
        let inputProbe = try await probe(input, ffprobe: ffprobe)
        let expectedFrames = expectedFrameCount ?? max(1, Int((inputProbe.duration * expectedFPS).rounded()))
        try await validateVideoOutput(
            output,
            input: input,
            inputProbe: inputProbe,
            expectedScale: expectedScale,
            expectedFPS: expectedFPS,
            expectedFrameCount: expectedFrames,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe
        )
    }

    private func processImage(
        _ input: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let realESRGAN = tools.realESRGAN,
              let realESRGANModels = tools.realESRGANModels,
              let ffmpeg = tools.ffmpeg else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory)
        let output = uniqueOutputURL(
            directory: outputDirectory,
            baseName: "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x",
            extension: "png"
        )
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        progress(ProgressUpdate(
            fraction: 0,
            stage: "记录暂存目录",
            detail: workRoot.path,
            kind: .workingDirectory
        ))
        let stagedOutput = workRoot.appendingPathComponent("output.png")

        let preparedInput: URL
        let orientation = ImageQualityAuditor.orientation(at: input)
        if orientation != 1 {
            progress(ProgressUpdate(
                fraction: 0.04,
                stage: "规范图片方向",
                detail: "应用 EXIF 方向 \(orientation)，避免竖拍图片旋转"
            ))
            preparedInput = workRoot.appendingPathComponent("oriented-input.png")
            try await Task.detached(priority: .userInitiated) {
                try ImageQualityAuditor.writeOrientationNormalizedPNG(from: input, to: preparedInput)
            }.value
        } else if SupportedMedia.nativeUpscaleExtensions.contains(input.pathExtension.lowercased()) {
            preparedInput = input
        } else {
            progress(ProgressUpdate(fraction: 0.05, stage: "转换图片格式", detail: input.lastPathComponent))
            preparedInput = workRoot.appendingPathComponent("input.png")
            _ = try await runner.run(
                executable: ffmpeg,
                arguments: ["-hide_banner", "-loglevel", "warning", "-y", "-i", input.path, "-frames:v", "1", preparedInput.path],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: logForwarder(stage: "转换图片格式", progress: progress)
            )
        }
        let inputSize = try ImageQualityAuditor.orientedPixelSize(at: preparedInput)
        guard inputSize.width > 0, inputSize.height > 0 else {
            throw ProcessorError.invalidMedia("无法读取图片尺寸：\(input.lastPathComponent)")
        }

        progress(ProgressUpdate(fraction: 0.1, stage: "AI 图片超分", detail: "\(options.model.title) · \(options.scale)x"))
        let inferenceScale = options.model.inferenceScale(for: options.scale)
        let inferenceOutput = inferenceScale == options.scale
            ? stagedOutput
            : workRoot.appendingPathComponent("native-\(inferenceScale)x.png")
        do {
            let engineOutput = try await runner.run(
                executable: realESRGAN,
                arguments: realESRGANArguments(
                    input: preparedInput,
                    output: inferenceOutput,
                    models: realESRGANModels,
                    options: options,
                    inferenceScale: inferenceScale
                ),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: percentForwarder(
                    start: 0.1,
                    end: inferenceScale == options.scale ? 0.96 : 0.9,
                    stage: "AI 图片超分",
                    progress: progress
                )
            )
            if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                throw ProcessorError.missingTools(issue)
            }

            if inferenceScale != options.scale {
                try checkCancellation()
                progress(ProgressUpdate(
                    fraction: 0.91,
                    stage: "生成目标倍率",
                    detail: "原生 \(inferenceScale)x 推理 → 高质量 \(options.scale)x"
                ))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: [
                        "-hide_banner", "-loglevel", "warning", "-y",
                        "-i", inferenceOutput.path,
                        "-frames:v", "1",
                        "-update", "1",
                        "-vf", resizeFilter(from: inferenceScale, to: options.scale),
                        stagedOutput.path,
                    ],
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: logForwarder(stage: "生成目标倍率", progress: progress)
                )
            }
        } catch {
            throw error
        }
        try checkCancellation()
        guard FileManager.default.fileExists(atPath: stagedOutput.path) else {
            throw ProcessorError.invalidMedia("超分工具没有生成输出文件")
        }
        progress(ProgressUpdate(
            fraction: 0.97,
            stage: "质量闸门",
            detail: "检查尺寸、解码、空白、透明、结构失配与重复拼块"
        ))
        do {
            let quality = try await validateImageOutput(
                stagedOutput,
                input: preparedInput,
                expectedWidth: inputSize.width * options.scale,
                expectedHeight: inputSize.height * options.scale,
                profile: .faithful,
                ffmpeg: ffmpeg
            )
            progress(ProgressUpdate(
                fraction: 0.99,
                stage: "质量闸门",
                detail: quality.summary,
                kind: .log
            ))
        } catch {
            throw error
        }
        return try commitValidatedOutput(stagedOutput: stagedOutput, preferredDestination: output)
    }

    private func processVideo(
        _ input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderSelections: EncoderSelectionCache,
        encoderFallbackHandler: EncoderFallbackHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let ffmpeg = tools.ffmpeg, let ffprobe = tools.ffprobe else {
            throw ProcessorError.missingTools(tools.missingSummary)
        }
        let probe = try await probe(input, ffprobe: ffprobe)
        guard probe.width > 0, probe.height > 0, probe.fps > 0, probe.duration > 0 else {
            throw ProcessorError.invalidMedia("分辨率、帧率或时长无效")
        }

        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory)
        let suffix: String
        switch mode {
        case .videoUpscale: suffix = "AI-\(options.scale)x"
        case .videoInterpolate: suffix = "RIFE-\(options.interpolationFactor)xFPS"
        case .videoEnhance: suffix = "AI-\(options.scale)x-RIFE-\(options.interpolationFactor)xFPS"
        case .imageUpscale: suffix = "AI"
        }
        let output = uniqueOutputURL(
            directory: outputDirectory,
            baseName: "\(input.deletingPathExtension().lastPathComponent)-\(suffix)",
            extension: "mp4"
        )
        let workRoot = outputDirectory.appendingPathComponent(".jgv-video-\(UUID().uuidString)", isDirectory: true)
        let segmentsDirectory = workRoot.appendingPathComponent("segments", isDirectory: true)
        let chunkDirectory = workRoot.appendingPathComponent("chunk", isDirectory: true)
        try FileManager.default.createDirectory(at: segmentsDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        progress(ProgressUpdate(
            fraction: 0,
            stage: "记录暂存目录",
            detail: workRoot.path,
            kind: .workingDirectory
        ))

        let plan = try makeChunkPlan(probe: probe, mode: mode, options: options, outputDirectory: outputDirectory)
        progress(ProgressUpdate(
            fraction: 0.01,
            stage: "分析视频",
            detail: String(format: "%dx%d · %.3f FPS · %.1f 秒 · %d 个分段", probe.width, probe.height, probe.fps, probe.duration, plan.chunkCount)
        ))
        progress(ProgressUpdate(
            fraction: 0.015,
            stage: "临时空间保护",
            detail: String(format: "每段最多约 %.1f GB，完成一段即清理临时图片", plan.estimatedChunkGB),
            kind: .log
        ))

        let outputScale = mode.performsUpscale ? options.scale : 1
        let encoder = try await selectEncoder(
            ffmpeg: ffmpeg,
            width: probe.width * outputScale,
            height: probe.height * outputScale,
            workRoot: workRoot,
            requestedCodec: options.videoCodec,
            quality: options.videoQuality,
            selections: encoderSelections,
            fallbackHandler: encoderFallbackHandler,
            progress: progress
        )
        let targetFPS = probe.fps * (mode.performsInterpolation ? Double(options.interpolationFactor) : 1)
        var segmentURLs: [URL] = []
        var totalOutputFrames = 0
        let interpolationContext = workRoot.appendingPathComponent("rife-leading-context.png")

        for chunkIndex in 0..<plan.chunkCount {
            try checkCancellation()
            if FileManager.default.fileExists(atPath: chunkDirectory.path) {
                try FileManager.default.removeItem(at: chunkDirectory)
            }
            let sourceFrames = chunkDirectory.appendingPathComponent("source", isDirectory: true)
            let upscaledFrames = chunkDirectory.appendingPathComponent("upscaled", isDirectory: true)
            let resizedFrames = chunkDirectory.appendingPathComponent("resized", isDirectory: true)
            let interpolatedFrames = chunkDirectory.appendingPathComponent("interpolated", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceFrames, withIntermediateDirectories: true)

            let startTime = Double(chunkIndex) * plan.chunkDuration
            let duration = min(plan.chunkDuration, max(0, probe.duration - startTime))
            let chunkBase = 0.02 + Double(chunkIndex) / Double(plan.chunkCount) * 0.9
            let chunkSpan = 0.9 / Double(plan.chunkCount)
            progress(ProgressUpdate(
                fraction: chunkBase,
                stage: "提取画面 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                detail: String(format: "%.1f–%.1f 秒", startTime, startTime + duration)
            ))

            _ = try await runner.run(
                executable: ffmpeg,
                arguments: [
                    "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
                    "-ss", formatDecimal(startTime), "-i", input.path,
                    "-t", formatDecimal(duration), "-map", "0:v:0", "-fps_mode", "passthrough",
                    "-compression_level", String(Self.intermediatePNGCompressionLevel),
                    sourceFrames.appendingPathComponent("%08d.png").path,
                ],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: ffmpegProgressForwarder(
                    start: chunkBase,
                    end: chunkBase + chunkSpan * 0.15,
                    stage: "提取画面 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    expectedDuration: duration,
                    progress: progress
                )
            )
            let sourceCount = countFrames(in: sourceFrames)
            guard sourceCount > 0 else { throw ProcessorError.noFrames }

            var processedFrames = sourceFrames
            var processedFrameCount = sourceCount
            if mode.performsUpscale {
                guard let realESRGAN = tools.realESRGAN, let realESRGANModels = tools.realESRGANModels else { throw ProcessorError.missingTools("缺少 Real-ESRGAN") }
                let inferenceScale = options.model.inferenceScale(for: options.scale)
                let requiresResize = inferenceScale != options.scale
                try FileManager.default.createDirectory(at: upscaledFrames, withIntermediateDirectories: true)
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * 0.16,
                    stage: "AI 超分 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    detail: "\(options.model.title) · \(options.scale)x"
                ))
                let engineOutput = try await runner.run(
                    executable: realESRGAN,
                    arguments: realESRGANArguments(
                        input: sourceFrames,
                        output: upscaledFrames,
                        models: realESRGANModels,
                        options: options,
                        inferenceScale: inferenceScale
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: percentForwarder(
                        start: chunkBase + chunkSpan * 0.16,
                        end: chunkBase + chunkSpan * (requiresResize ? (mode.performsInterpolation ? 0.52 : 0.70) : (mode.performsInterpolation ? 0.58 : 0.78)),
                        stage: "AI 超分 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        expectedItemCount: sourceCount,
                        progress: progress
                    )
                )
                if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                    throw ProcessorError.missingTools(issue)
                }
                let upscaledCount = countFrames(in: upscaledFrames)
                guard upscaledCount == sourceCount else {
                    throw ProcessorError.outputValidationFailed(
                        "AI 超分帧数不完整：应为 \(sourceCount)，实际为 \(upscaledCount)"
                    )
                }
                processedFrames = upscaledFrames
                processedFrameCount = upscaledCount
                try? FileManager.default.removeItem(at: sourceFrames)

                if requiresResize {
                    try checkCancellation()
                    try FileManager.default.createDirectory(at: resizedFrames, withIntermediateDirectories: true)
                    progress(ProgressUpdate(
                        fraction: chunkBase + chunkSpan * (mode.performsInterpolation ? 0.53 : 0.71),
                        stage: "生成目标倍率 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        detail: "原生 \(inferenceScale)x 推理 → 高质量 \(options.scale)x"
                    ))
                    _ = try await runner.run(
                        executable: ffmpeg,
                        arguments: [
                            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
                            "-i", upscaledFrames.appendingPathComponent("%08d.png").path,
                            "-vf", resizeFilter(from: inferenceScale, to: options.scale),
                            "-compression_level", String(Self.intermediatePNGCompressionLevel),
                            resizedFrames.appendingPathComponent("%08d.png").path,
                        ],
                        maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                        onOutput: ffmpegProgressForwarder(
                            start: chunkBase + chunkSpan * (mode.performsInterpolation ? 0.53 : 0.71),
                            end: chunkBase + chunkSpan * (mode.performsInterpolation ? 0.59 : 0.80),
                            stage: "生成目标倍率 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                            expectedFrameCount: sourceCount,
                            progress: progress
                        )
                    )
                    let resizedCount = countFrames(in: resizedFrames)
                    guard resizedCount == sourceCount else {
                        throw ProcessorError.outputValidationFailed(
                            "目标倍率帧数不完整：应为 \(sourceCount)，实际为 \(resizedCount)"
                        )
                    }
                    try? FileManager.default.removeItem(at: upscaledFrames)
                    processedFrames = resizedFrames
                    processedFrameCount = resizedCount
                }
            }

            if mode.performsInterpolation {
                guard let rife = tools.rife, let rifeModel = tools.rifeModel else { throw ProcessorError.missingTools("缺少 RIFE") }
                let sourceFrameCount = processedFrameCount
                let hasFollowingChunk = chunkIndex + 1 < plan.chunkCount
                let trailingSourceFrame = hasFollowingChunk
                    ? try frame(numbered: sourceFrameCount, in: processedFrames)
                    : nil
                let hasLeadingContext = FileManager.default.fileExists(atPath: interpolationContext.path)
                if hasLeadingContext {
                    let leadingFrame = processedFrames.appendingPathComponent("00000000.png")
                    guard !FileManager.default.fileExists(atPath: leadingFrame.path) else {
                        throw ProcessorError.outputValidationFailed(
                            "RIFE 分段上下文与现有帧编号冲突：\(leadingFrame.lastPathComponent)"
                        )
                    }
                    try stageBatchInput(from: interpolationContext, to: leadingFrame)
                    try FileManager.default.removeItem(at: interpolationContext)
                }
                if let trailingSourceFrame {
                    try stageBatchInput(from: trailingSourceFrame, to: interpolationContext)
                }
                guard let framePlan = Self.interpolationChunkFramePlan(
                    sourceFrameCount: sourceFrameCount,
                    interpolationFactor: options.interpolationFactor,
                    hasLeadingContext: hasLeadingContext,
                    hasFollowingChunk: hasFollowingChunk
                ) else {
                    throw ProcessorError.outputValidationFailed("无法建立 RIFE 分段连续性计划")
                }
                try FileManager.default.createDirectory(at: interpolatedFrames, withIntermediateDirectories: true)
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                    stage: "RIFE 补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    detail: "\(options.interpolationFactor)x 帧率"
                ))
                if hasLeadingContext || hasFollowingChunk {
                    progress(ProgressUpdate(
                        fraction: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                        stage: "RIFE 分段连续性",
                        detail: "保留相邻帧上下文，避免边界停顿或跳帧",
                        kind: .log
                    ))
                }
                _ = try await runner.run(
                    executable: rife,
                    arguments: [
                        "-i", processedFrames.path,
                        "-o", interpolatedFrames.path,
                        "-n", String(framePlan.generatedFrameCount),
                        "-m", rifeModel.path,
                        "-g", "0",
                        "-f", "%08d.png",
                    ],
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: percentForwarder(
                        start: chunkBase + chunkSpan * (mode.performsUpscale ? 0.6 : 0.22),
                        end: chunkBase + chunkSpan * 0.8,
                        stage: "RIFE 补帧 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                        progress: progress
                    )
                )
                let interpolatedCount = countFrames(in: interpolatedFrames)
                guard interpolatedCount == framePlan.generatedFrameCount else {
                    throw ProcessorError.outputValidationFailed(
                        "RIFE 补帧数量不完整：应为 \(framePlan.generatedFrameCount)，实际为 \(interpolatedCount)"
                    )
                }
                if framePlan.discardedTrailingFrameCount > 0 {
                    try removeTrailingFrames(
                        in: interpolatedFrames,
                        generatedFrameCount: framePlan.generatedFrameCount,
                        count: framePlan.discardedTrailingFrameCount
                    )
                }
                let retainedFrameCount = countFrames(in: interpolatedFrames)
                guard retainedFrameCount == framePlan.retainedFrameCount else {
                    throw ProcessorError.outputValidationFailed(
                        "RIFE 分段边界裁剪异常：应保留 \(framePlan.retainedFrameCount)，实际为 \(retainedFrameCount)"
                    )
                }
                if processedFrames != sourceFrames { try? FileManager.default.removeItem(at: processedFrames) }
                processedFrames = interpolatedFrames
                processedFrameCount = retainedFrameCount
            }

            let outputFrameCount = processedFrameCount
            guard outputFrameCount > 0 else { throw ProcessorError.noFrames }
            totalOutputFrames += outputFrameCount
            let segmentURL = segmentsDirectory.appendingPathComponent(String(format: "segment_%05d.mp4", chunkIndex))
            progress(ProgressUpdate(
                fraction: chunkBase + chunkSpan * 0.82,
                stage: "编码视频 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                detail: encoder.title
            ))
            _ = try await runner.run(
                executable: ffmpeg,
                arguments: encodeArguments(frames: processedFrames, fps: targetFPS, encoder: encoder, output: segmentURL),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: ffmpegProgressForwarder(
                    start: chunkBase + chunkSpan * 0.82,
                    end: chunkBase + chunkSpan * 0.89,
                    stage: "编码视频 · 分段 \(chunkIndex + 1)/\(plan.chunkCount)",
                    expectedFrameCount: outputFrameCount,
                    progress: progress
                )
            )
            segmentURLs.append(segmentURL)
            do {
                try FileManager.default.removeItem(at: chunkDirectory)
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * 0.9,
                    stage: "临时空间保护",
                    detail: "分段 \(chunkIndex + 1)/\(plan.chunkCount) 临时帧已释放",
                    kind: .log
                ))
            } catch {
                progress(ProgressUpdate(
                    fraction: chunkBase + chunkSpan * 0.9,
                    stage: "临时空间保护",
                    detail: "分段 \(chunkIndex + 1)/\(plan.chunkCount) 无法立即清理，将在任务结束时重试：\(error.localizedDescription)",
                    kind: .log
                ))
            }
        }

        try checkCancellation()
        let outputDuration = Double(totalOutputFrames) / targetFPS
        let needsMux = probe.hasAudio || options.preserveMetadata
        let finalTemporary = workRoot.appendingPathComponent("final.mp4")
        let audioPlan = Self.audioMuxPlan(for: probe, bitrate: options.videoQuality.audioBitrate)
        let muxStage = probe.hasAudio ? "合并原始音轨" : "保留媒体信息"
        let muxDetail: String
        if probe.hasAudio {
            let copied = audioPlan.filter(\.copiesSource).count
            let converted = audioPlan.count - copied
            switch (copied, converted) {
            case (_, 0): muxDetail = "原样保留全部 \(copied) 条兼容音轨"
            case (0, _): muxDetail = "\(converted) 条音轨按需转换为 AAC"
            default: muxDetail = "\(copied) 条兼容音轨原样保留，\(converted) 条转换为 AAC"
            }
        } else {
            muxDetail = "复制来源元数据与章节"
        }

        if segmentURLs.count == 1, let onlySegment = segmentURLs.first {
            progress(ProgressUpdate(
                fraction: needsMux ? 0.96 : 0.98,
                stage: "准备视频成品",
                detail: "单分段直接复用，跳过无损合并",
                kind: .log
            ))
            if needsMux {
                progress(ProgressUpdate(fraction: 0.965, stage: muxStage, detail: muxDetail))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: videoMuxArguments(
                        videoInputArguments: ["-i", onlySegment.path],
                        originalInput: input,
                        outputDuration: outputDuration,
                        audioPlan: audioPlan,
                        preserveMetadata: options.preserveMetadata,
                        output: finalTemporary
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: ffmpegProgressForwarder(
                        start: 0.965,
                        end: 0.98,
                        stage: muxStage,
                        expectedDuration: outputDuration,
                        progress: progress
                    )
                )
            } else {
                try FileManager.default.moveItem(at: onlySegment, to: finalTemporary)
            }
        } else {
            let manifest = segmentsDirectory.appendingPathComponent("segments.txt")
            let manifestText = segmentURLs.map { "file '\($0.lastPathComponent)'" }.joined(separator: "\n") + "\n"
            try manifestText.write(to: manifest, atomically: true, encoding: .utf8)
            if needsMux {
                let combinedStage = probe.hasAudio ? "合并分段与原始音轨" : "合并分段并保留媒体信息"
                progress(ProgressUpdate(
                    fraction: 0.93,
                    stage: combinedStage,
                    detail: "共 \(segmentURLs.count) 段 · \(muxDetail)"
                ))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: videoMuxArguments(
                        videoInputArguments: ["-f", "concat", "-safe", "0", "-i", manifest.path],
                        originalInput: input,
                        outputDuration: outputDuration,
                        audioPlan: audioPlan,
                        preserveMetadata: options.preserveMetadata,
                        output: finalTemporary
                    ),
                    currentDirectory: segmentsDirectory,
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: ffmpegProgressForwarder(
                        start: 0.93,
                        end: 0.98,
                        stage: combinedStage,
                        expectedDuration: outputDuration,
                        progress: progress
                    )
                )
            } else {
                progress(ProgressUpdate(fraction: 0.93, stage: "合并视频分段", detail: "共 \(segmentURLs.count) 段"))
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: [
                        "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
                        "-f", "concat", "-safe", "0", "-i", manifest.path,
                        "-c", "copy", finalTemporary.path,
                    ],
                    currentDirectory: segmentsDirectory,
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: ffmpegProgressForwarder(
                        start: 0.93,
                        end: 0.98,
                        stage: "合并视频分段",
                        expectedDuration: outputDuration,
                        progress: progress
                    )
                )
            }
        }
        progress(ProgressUpdate(fraction: 0.985, stage: "校验输出", detail: "检查分辨率、帧数、音画时序、黑帧和冻结"))
        try await validateVideoOutput(
            finalTemporary,
            input: input,
            inputProbe: probe,
            expectedScale: outputScale,
            expectedFPS: targetFPS,
            expectedFrameCount: totalOutputFrames,
            ffmpeg: ffmpeg,
            ffprobe: ffprobe
        )
        return try commitValidatedOutput(stagedOutput: finalTemporary, preferredDestination: output)
    }

    private func videoMuxArguments(
        videoInputArguments: [String],
        originalInput: URL,
        outputDuration: Double,
        audioPlan: [AudioMuxItem],
        preserveMetadata: Bool,
        output: URL
    ) -> [String] {
        var arguments = [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
        ] + videoInputArguments + [
            "-i", originalInput.path,
            "-map", "0:v:0", "-map", "1:a?",
            "-c:v", "copy",
            "-t", formatDecimal(outputDuration), "-movflags", "+faststart",
        ]
        for (index, item) in audioPlan.enumerated() {
            arguments += ["-c:a:\(index)", item.copiesSource ? "copy" : item.outputCodec]
            if !item.copiesSource {
                arguments += ["-b:a:\(index)", item.bitrate]
            }
        }
        if preserveMetadata {
            arguments += ["-map_metadata", "1", "-map_chapters", "1"]
        }
        arguments.append(output.path)
        return arguments
    }

    private struct ChunkPlan {
        let chunkDuration: Double
        let chunkCount: Int
        let estimatedChunkGB: Double
    }

    private func makeChunkPlan(
        probe: MediaProbe,
        mode: TaskMode,
        options: ProcessingOptions,
        outputDirectory: URL
    ) throws -> ChunkPlan {
        let basePixels = Double(probe.width) * Double(probe.height)
        let inferenceScale = options.model.inferenceScale(for: options.scale)
        let upscaleMultiplier = mode.performsUpscale ? Double(options.scale * options.scale) : 1
        let inferenceMultiplier = mode.performsUpscale ? Double(inferenceScale * inferenceScale) : 1
        let interpolationMultiplier = mode.performsInterpolation ? Double(options.interpolationFactor) : 1
        let sourceBytes = basePixels * 3 * 0.72
        let enhancedBytes = basePixels * upscaleMultiplier * 3 * 0.72
        let inferenceBytes = basePixels * inferenceMultiplier * 3 * 0.72
        var bytesPerSourceFrame = sourceBytes
        if mode.performsUpscale {
            bytesPerSourceFrame += inferenceBytes
            if inferenceScale != options.scale { bytesPerSourceFrame += enhancedBytes }
        }
        if mode.performsInterpolation { bytesPerSourceFrame += enhancedBytes * interpolationMultiplier }

        let requestedBudget = max(1, options.chunkStorageLimitGB) * 1_000_000_000
        let availableBytes = availableSpace(at: outputDirectory)
        let safeBudget = min(requestedBudget, Double(availableBytes) * 0.65)
        let minimumFrames = 8
        let minimumRequired = bytesPerSourceFrame * Double(minimumFrames)
        if minimumRequired > Double(availableBytes) * 0.8 {
            throw ProcessorError.insufficientSpace(
                requiredGB: minimumRequired / 1_000_000_000,
                availableGB: Double(availableBytes) / 1_000_000_000
            )
        }
        let framesPerChunk = Self.videoChunkFrameCount(
            storageBudgetBytes: safeBudget,
            estimatedBytesPerSourceFrame: bytesPerSourceFrame,
            minimumFrames: minimumFrames
        )
        let chunkDuration = max(0.25, Double(framesPerChunk) / probe.fps)
        let chunkCount = max(1, Int(ceil(probe.duration / chunkDuration)))
        let estimateGB = bytesPerSourceFrame * Double(framesPerChunk) / 1_000_000_000
        return ChunkPlan(chunkDuration: chunkDuration, chunkCount: chunkCount, estimatedChunkGB: estimateGB)
    }

    private struct VideoEncoder {
        enum Backend {
            case hevcVideoToolbox
            case h264VideoToolbox
            case hevcSoftware
            case h264Software
        }

        let backend: Backend
        let quality: VideoQuality

        var usesHardware: Bool {
            switch backend {
            case .hevcVideoToolbox, .h264VideoToolbox: return true
            case .hevcSoftware, .h264Software: return false
            }
        }

        var title: String {
            switch backend {
            case .hevcVideoToolbox: return "Apple VideoToolbox · HEVC · \(quality.title)"
            case .h264VideoToolbox: return "Apple VideoToolbox · H.264 · \(quality.title)"
            case .hevcSoftware: return "CPU · HEVC · \(quality.title)"
            case .h264Software: return "CPU · H.264 · \(quality.title)"
            }
        }

        var arguments: [String] {
            let hardwareQuality: String
            let h264CRF: String
            let hevcCRF: String
            switch quality {
            case .compact:
                hardwareQuality = "55"
                h264CRF = "23"
                hevcCRF = "28"
            case .balanced:
                hardwareQuality = "65"
                h264CRF = "18"
                hevcCRF = "22"
            case .high:
                hardwareQuality = "80"
                h264CRF = "14"
                hevcCRF = "17"
            }

            switch backend {
            case .hevcVideoToolbox:
                return [
                    "-c:v", "hevc_videotoolbox", "-q:v", hardwareQuality,
                    "-tag:v", "hvc1", "-allow_sw", "0", "-spatial_aq", "1",
                ]
            case .h264VideoToolbox:
                return [
                    "-c:v", "h264_videotoolbox", "-q:v", hardwareQuality,
                    "-profile:v", "high", "-allow_sw", "0", "-spatial_aq", "1",
                ]
            case .hevcSoftware:
                return ["-c:v", "libx265", "-preset", "medium", "-crf", hevcCRF, "-tag:v", "hvc1"]
            case .h264Software:
                return ["-c:v", "libx264", "-preset", "medium", "-crf", h264CRF, "-profile:v", "high"]
            }
        }
    }

    private struct EncoderSelectionKey: Hashable {
        let width: Int
        let height: Int
        let codec: String
        let quality: String
    }

    /// Scoped to one user-started operation. Reusing a successful selection
    /// avoids launching one or two throwaway FFmpeg processes for every later
    /// video with the same output size and settings, while a new operation still
    /// revalidates current hardware availability.
    private final class EncoderSelectionCache {
        var values: [EncoderSelectionKey: VideoEncoder] = [:]
    }

    private func selectEncoder(
        ffmpeg: URL,
        width: Int,
        height: Int,
        workRoot: URL,
        requestedCodec: VideoCodec,
        quality: VideoQuality,
        selections: EncoderSelectionCache,
        fallbackHandler: EncoderFallbackHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> VideoEncoder {
        let testOutput = workRoot.appendingPathComponent("encoder-test.mp4")
        let targetSize = Self.evenEncoderSize(width: width, height: height)
        let selectionKey = EncoderSelectionKey(
            width: targetSize.width,
            height: targetSize.height,
            codec: requestedCodec.rawValue,
            quality: quality.rawValue
        )
        if let selected = selections.values[selectionKey] {
            progress(ProgressUpdate(
                fraction: 0.018,
                stage: "编码器检查",
                detail: "复用已验证的 \(selected.title) · \(targetSize.description)",
                kind: .log
            ))
            return selected
        }
        let candidates: [VideoEncoder.Backend]
        switch requestedCodec {
        case .automatic:
            candidates = [.hevcVideoToolbox, .h264VideoToolbox, .h264Software]
        case .hevc:
            candidates = [.hevcVideoToolbox, .hevcSoftware]
        case .h264:
            candidates = [.h264VideoToolbox, .h264Software]
        }

        var lastError: Error?
        var failedHardwareChecks: [String] = []
        for backend in candidates {
            let candidate = VideoEncoder(backend: backend, quality: quality)
            if !candidate.usesHardware, !failedHardwareChecks.isEmpty, let fallbackHandler {
                let request = EncoderFallbackRequest(
                    requestedCodec: requestedCodec,
                    targetSize: targetSize,
                    failedHardwareChecks: failedHardwareChecks,
                    softwareEncoderTitle: candidate.title
                )
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "等待编码回退确认",
                    detail: "Apple 硬件编码未通过目标预检；是否仅本次改用 \(candidate.title)"
                ))
                guard await fallbackHandler(request) else {
                    throw ProcessorError.encoderFallbackDeclined
                }
                try checkCancellation()
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "编码器检查",
                    detail: "用户已确认仅本次改用 \(candidate.title)",
                    kind: .log
                ))
            }

            let preflightSizes = candidate.usesHardware
                ? Self.hardwareEncoderPreflightSizes(targetWidth: targetSize.width, targetHeight: targetSize.height)
                : [targetSize]
            let primarySize = preflightSizes[0]
            do {
                try await runEncoderPreflight(
                    ffmpeg: ffmpeg,
                    encoder: candidate,
                    size: primarySize,
                    output: testOutput
                )
                if candidate.usesHardware {
                    progress(ProgressUpdate(
                        fraction: 0.018,
                        stage: "编码器检查",
                        detail: "\(candidate.title) · \(primarySize.description) 目标预检通过",
                        kind: .log
                    ))
                }
                progress(ProgressUpdate(fraction: 0.018, stage: "编码器检查", detail: "已选择 \(candidate.title)", kind: .log))
                selections.values[selectionKey] = candidate
                return candidate
            } catch ProcessorError.cancelled {
                throw ProcessorError.cancelled
            } catch {
                lastError = error
                if candidate.usesHardware {
                    var failedCheck = "\(candidate.title) · \(primarySize.description)"
                    if preflightSizes.count > 1 {
                        let diagnosticSize = preflightSizes[1]
                        do {
                            try await runEncoderPreflight(
                                ffmpeg: ffmpeg,
                                encoder: candidate,
                                size: diagnosticSize,
                                output: testOutput
                            )
                            failedCheck += "（\(diagnosticSize.description) 可用，仅目标尺寸失败）"
                            progress(ProgressUpdate(
                                fraction: 0.018,
                                stage: "编码器检查",
                                detail: "\(candidate.title) · \(diagnosticSize.description) 诊断通过，仅目标尺寸不可用",
                                kind: .log
                            ))
                        } catch ProcessorError.cancelled {
                            throw ProcessorError.cancelled
                        } catch {
                            failedCheck += "（\(diagnosticSize.description) 同样不可用）"
                            progress(ProgressUpdate(
                                fraction: 0.018,
                                stage: "编码器检查",
                                detail: "\(candidate.title) · \(diagnosticSize.description) 诊断同样失败",
                                kind: .log
                            ))
                        }
                    }
                    failedHardwareChecks.append(failedCheck)
                }
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "编码器检查",
                    detail: "\(candidate.title) · \(primarySize.description) 不可用，尝试后备方案",
                    kind: .log
                ))
            }
        }
        throw lastError ?? ProcessorError.invalidMedia("没有可用的视频编码器")
    }

    private func runEncoderPreflight(
        ffmpeg: URL,
        encoder: VideoEncoder,
        size: EncoderPreflightSize,
        output: URL
    ) async throws {
        try checkCancellation()
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await runner.run(
            executable: ffmpeg,
            arguments: [
                "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "color=black:size=\(size.width)x\(size.height):rate=1",
                "-frames:v", "1",
            ] + encoder.arguments + ["-pix_fmt", "yuv420p", output.path],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
    }

    /// The first size is the only check on the normal path. A distinct 720p
    /// size follows only as a failure diagnostic, allowing the UI to distinguish
    /// an unsupported target resolution from a generally unavailable encoder.
    public static func hardwareEncoderPreflightSizes(
        targetWidth: Int,
        targetHeight: Int
    ) -> [EncoderPreflightSize] {
        let baseline = EncoderPreflightSize(width: 1280, height: 720)
        let target = evenEncoderSize(width: targetWidth, height: targetHeight)
        return target == baseline ? [target] : [target, baseline]
    }

    private static func evenEncoderSize(width: Int, height: Int) -> EncoderPreflightSize {
        EncoderPreflightSize(
            width: max(2, width / 2 * 2),
            height: max(2, height / 2 * 2)
        )
    }

    private func encodeArguments(frames: URL, fps: Double, encoder: VideoEncoder, output: URL) -> [String] {
        [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
            "-framerate", formatDecimal(fps),
            "-i", frames.appendingPathComponent("%08d.png").path,
            "-an", "-vf", "scale=trunc(iw/2)*2:trunc(ih/2)*2",
        ] + encoder.arguments + ["-pix_fmt", "yuv420p", "-movflags", "+faststart", output.path]
    }

    private func realESRGANArguments(
        input: URL,
        output: URL,
        models: URL,
        options: ProcessingOptions,
        inferenceScale: Int
    ) -> [String] {
        var arguments = [
            "-i", input.path,
            "-o", output.path,
            "-s", String(inferenceScale),
            "-n", options.model.rawValue,
            "-m", models.path,
            "-t", String(options.tileSize),
            "-g", "0",
            "-f", "png",
        ]
        if options.useTTA { arguments.append("-x") }
        return arguments
    }

    /// The upstream executable can return exit code 0 even when its model
    /// graph did not load. Treat these diagnostics as a hard failure so a
    /// fallback resize is never mistaken for valid AI output.
    public static func realESRGANDiagnosticIssue(in output: String) -> String? {
        let normalized = output.lowercased()
        let fatalMarkers = [
            "parse magic failed",
            "network graph not ready",
            "find_blob_index_by_name data failed",
            "find_blob_index_by_name output failed",
        ]
        guard fatalMarkers.contains(where: normalized.contains) else { return nil }
        return "Real-ESRGAN 模型加载失败；请重新运行环境准备或重新安装应用，确认模型文件已完整下载"
    }

    private func resizeFilter(from inferenceScale: Int, to requestedScale: Int) -> String {
        "scale=iw*\(requestedScale)/\(inferenceScale):ih*\(requestedScale)/\(inferenceScale):flags=lanczos"
    }

    private func batchImageResizeFailures(
        items: [FaithfulImageBatchItem],
        inferenceScale: Int,
        requestedScale: Int,
        ffmpeg: URL,
        progress: @escaping ProgressHandler
    ) async throws -> [Int: String] {
        var failures: [Int: String] = [:]
        let groups = Self.imageSubprocessBatchRanges(pixelCounts: items.map {
            Self.scaledPixelCount(for: $0, scale: max(inferenceScale, requestedScale))
        })
        let batchCount = groups.count
        for (groupOffset, range) in groups.enumerated() {
            try checkCancellation()
            let chunk = Array(items[range])
            let batchIndex = groupOffset + 1
            let groupStart = 0.82 + 0.06 * Double(batchIndex - 1) / Double(max(1, batchCount))
            let groupEnd = 0.82 + 0.06 * Double(batchIndex) / Double(max(1, batchCount))
            progress(ProgressUpdate(
                fraction: groupStart,
                stage: "批量生成目标倍率",
                detail: "第 \(batchIndex)/\(batchCount) 组 · 合并处理 \(chunk.count) 张 · 原生 \(inferenceScale)x → \(requestedScale)x"
            ))
            do {
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: batchImageResizeArguments(
                        items: chunk,
                        inferenceScale: inferenceScale,
                        requestedScale: requestedScale
                    ),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: logForwarder(stage: "批量生成目标倍率", progress: progress)
                )
            } catch {
                try rethrowIfCancelled(error)
                progress(ProgressUpdate(
                    fraction: max(groupStart, groupEnd - 0.001),
                    stage: "批量生成目标倍率",
                    detail: "合并处理失败，正在逐文件定位并隔离问题",
                    kind: .log
                ))
                for item in chunk {
                    try checkCancellation()
                    do {
                        _ = try await runner.run(
                            executable: ffmpeg,
                            arguments: [
                                "-hide_banner", "-loglevel", "warning", "-y",
                                "-i", item.inferenceOutput.path,
                                "-frames:v", "1", "-update", "1",
                                "-vf", resizeFilter(from: inferenceScale, to: requestedScale),
                                item.stagedOutput.path,
                            ],
                            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                            onOutput: logForwarder(stage: "生成目标倍率", progress: progress)
                        )
                    } catch {
                        try rethrowIfCancelled(error)
                        try? FileManager.default.removeItem(at: item.stagedOutput)
                        failures[item.index] = error.localizedDescription
                    }
                }
            }
        }
        return failures
    }

    private func batchImageResizeArguments(
        items: [FaithfulImageBatchItem],
        inferenceScale: Int,
        requestedScale: Int
    ) -> [String] {
        var arguments = ["-hide_banner", "-loglevel", "warning", "-y"]
        for item in items {
            arguments.append(contentsOf: ["-i", item.inferenceOutput.path])
        }
        for (offset, item) in items.enumerated() {
            arguments.append(contentsOf: [
                "-map", "\(offset):v:0",
                "-frames:v", "1",
                "-update", "1",
                "-vf", resizeFilter(from: inferenceScale, to: requestedScale),
                item.stagedOutput.path,
            ])
        }
        return arguments
    }

    private func batchImageDecodeFailures(
        items: [FaithfulImageBatchItem],
        requestedScale: Int,
        ffmpeg: URL,
        progress: @escaping ProgressHandler
    ) async throws -> [Int: String] {
        var failures: [Int: String] = [:]
        let groups = Self.imageSubprocessBatchRanges(pixelCounts: items.map {
            Self.scaledPixelCount(for: $0, scale: requestedScale)
        })
        let batchCount = groups.count
        for (groupOffset, range) in groups.enumerated() {
            try checkCancellation()
            let chunk = Array(items[range])
            let batchIndex = groupOffset + 1
            let groupStart = 0.9 + 0.02 * Double(batchIndex - 1) / Double(max(1, batchCount))
            let groupEnd = 0.9 + 0.02 * Double(batchIndex) / Double(max(1, batchCount))
            progress(ProgressUpdate(
                fraction: groupStart,
                stage: "批量解码验收",
                detail: "第 \(batchIndex)/\(batchCount) 组 · 一次完整解码 \(chunk.count) 张输出"
            ))
            do {
                _ = try await runner.run(
                    executable: ffmpeg,
                    arguments: batchImageDecodeArguments(items: chunk),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: logForwarder(stage: "批量解码验收", progress: progress)
                )
            } catch {
                try rethrowIfCancelled(error)
                if chunk.count == 1, let item = chunk.first {
                    failures[item.index] = error.localizedDescription
                    continue
                }
                progress(ProgressUpdate(
                    fraction: max(groupStart, groupEnd - 0.001),
                    stage: "批量解码验收",
                    detail: "合并验收失败，正在逐文件定位并隔离损坏输出",
                    kind: .log
                ))
                for item in chunk {
                    try checkCancellation()
                    do {
                        try await validateImageDecodability(item.stagedOutput, ffmpeg: ffmpeg)
                    } catch {
                        try rethrowIfCancelled(error)
                        failures[item.index] = error.localizedDescription
                    }
                }
            }
        }
        return failures
    }

    private static func scaledPixelCount(for item: FaithfulImageBatchItem, scale: Int) -> Int64 {
        let width = Int64(max(1, item.inputWidth))
        let height = Int64(max(1, item.inputHeight))
        let scale = Int64(max(1, scale))
        let (basePixels, baseOverflow) = width.multipliedReportingOverflow(by: height)
        let (scaleSquared, scaleOverflow) = scale.multipliedReportingOverflow(by: scale)
        guard !baseOverflow, !scaleOverflow else { return Int64.max }
        let (scaledPixels, scaledOverflow) = basePixels.multipliedReportingOverflow(by: scaleSquared)
        return scaledOverflow ? Int64.max : scaledPixels
    }

    private func batchImageDecodeArguments(items: [FaithfulImageBatchItem]) -> [String] {
        var arguments = ["-hide_banner", "-loglevel", "error"]
        for item in items {
            arguments.append(contentsOf: ["-i", item.stagedOutput.path])
        }
        for offset in items.indices {
            arguments.append(contentsOf: [
                "-map", "\(offset):v:0",
                "-frames:v:\(offset)", "1",
            ])
        }
        arguments.append(contentsOf: ["-f", "null", "-"])
        return arguments
    }

    private func validateImageOutputMetadata(
        _ output: URL,
        expectedWidth: Int,
        expectedHeight: Int
    ) throws {
        guard fileSize(of: output) > 0 else {
            throw ProcessorError.outputValidationFailed("图片文件为空")
        }
        let size = try ImageQualityAuditor.orientedPixelSize(at: output)
        guard size.width == expectedWidth, size.height == expectedHeight else {
            throw ProcessorError.outputValidationFailed(
                "图片尺寸应为 \(expectedWidth)x\(expectedHeight)，实际为 \(size.width)x\(size.height)"
            )
        }
    }

    private func validateImageDecodability(_ output: URL, ffmpeg: URL) async throws {
        _ = try await runner.run(
            executable: ffmpeg,
            arguments: [
                "-hide_banner", "-loglevel", "error",
                "-i", output.path, "-frames:v", "1", "-f", "null", "-",
            ],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
    }

    private func validateImageOutput(
        _ output: URL,
        input: URL,
        expectedWidth: Int,
        expectedHeight: Int,
        profile: ImageQualityProfile,
        ffmpeg: URL
    ) async throws -> ImageQualityMetrics {
        try validateImageOutputMetadata(
            output,
            expectedWidth: expectedWidth,
            expectedHeight: expectedHeight
        )
        try await validateImageDecodability(output, ffmpeg: ffmpeg)
        return try await Task.detached(priority: .utility) {
            try ImageQualityAuditor.audit(input: input, output: output, profile: profile)
        }.value
    }

    private func validateVideoOutput(
        _ output: URL,
        input: URL,
        inputProbe: MediaProbe,
        expectedScale: Int,
        expectedFPS: Double,
        expectedFrameCount: Int,
        ffmpeg: URL,
        ffprobe: URL
    ) async throws {
        let result = try await probe(output, ffprobe: ffprobe)
        let expectedWidth = max(2, inputProbe.width * expectedScale / 2 * 2)
        let expectedHeight = max(2, inputProbe.height * expectedScale / 2 * 2)
        guard result.width == expectedWidth, result.height == expectedHeight else {
            throw ProcessorError.outputValidationFailed(
                "视频尺寸应为 \(expectedWidth)x\(expectedHeight)，实际为 \(result.width)x\(result.height)"
            )
        }
        let fpsTolerance = max(0.01, expectedFPS * 0.001)
        guard abs(result.fps - expectedFPS) <= fpsTolerance else {
            throw ProcessorError.outputValidationFailed(
                String(format: "视频帧率应为 %.3f，实际为 %.3f", expectedFPS, result.fps)
            )
        }
        let durationTolerance = max(0.5, 2 / max(1, expectedFPS))
        guard abs(result.duration - inputProbe.duration) <= durationTolerance else {
            throw ProcessorError.outputValidationFailed(
                String(format: "视频时长应约为 %.3f 秒，实际为 %.3f 秒", inputProbe.duration, result.duration)
            )
        }
        if result.audioStreamCount != inputProbe.audioStreamCount {
            throw ProcessorError.outputValidationFailed(
                "输入含 \(inputProbe.audioStreamCount) 条音轨，输出只有 \(result.audioStreamCount) 条"
            )
        }
        if let codecIssue = Self.audioCodecIssue(input: inputProbe, output: result) {
            throw ProcessorError.outputValidationFailed(codecIssue)
        }
        if result.frameCountIsReported && abs(result.frameCount - expectedFrameCount) > 1 {
            throw ProcessorError.outputValidationFailed(
                "视频应包含约 \(expectedFrameCount) 帧，实际编码 \(result.frameCount) 帧"
            )
        }
        if let timelineIssue = Self.audioTimelineIssue(input: inputProbe, output: result) {
            throw ProcessorError.outputValidationFailed(timelineIssue)
        }
        guard result.frameCount > 0, fileSize(of: output) > 0 else {
            throw ProcessorError.outputValidationFailed("视频没有有效画面或文件为空")
        }
        let duration = min(inputProbe.duration, result.duration)
        let windows = Self.temporalSampleStarts(duration: duration).map { start in
            TemporalSampleWindow(start: start, duration: min(3, max(0, duration - start)))
        }.filter { $0.duration > 0 }
        let outputAnalysis = try await analyzeTemporalWindows(
            in: output,
            windows: windows,
            includesLumaSamples: true,
            ffmpeg: ffmpeg
        )
        if Self.hasAlternatingBlackPattern(outputAnalysis.lumaSamples) {
            throw ProcessorError.outputValidationFailed("检测到交替黑帧，已阻止保存异常视频")
        }
        try await validateTemporalContinuity(
            input: input,
            windows: windows,
            outputFreezeDurations: outputAnalysis.freezeDurations,
            ffmpeg: ffmpeg
        )
    }

    private struct TemporalSampleWindow {
        let start: Double
        let duration: Double
    }

    private struct TemporalWindowAnalysis {
        let lumaSamples: [Double]
        let freezeDurations: [Double]
    }

    public static func hasAlternatingBlackPattern(_ lumaSamples: [Double]) -> Bool {
        guard lumaSamples.count >= 6 else { return false }
        let even = lumaSamples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
        let odd = lumaSamples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? nil : $0.element }
        guard !even.isEmpty, !odd.isEmpty else { return false }

        func ratio(_ values: [Double], matching predicate: (Double) -> Bool) -> Double {
            Double(values.filter(predicate).count) / Double(values.count)
        }

        let evenBlack = ratio(even) { $0 <= 18.5 }
        let oddBlack = ratio(odd) { $0 <= 18.5 }
        let evenVisible = ratio(even) { $0 >= 24 }
        let oddVisible = ratio(odd) { $0 >= 24 }
        return (evenBlack >= 0.8 && oddVisible >= 0.8) || (oddBlack >= 0.8 && evenVisible >= 0.8)
    }

    public static func audioTimelineIssue(input: MediaProbe, output: MediaProbe) -> String? {
        guard input.audioStreamCount == output.audioStreamCount else {
            return "输入含 \(input.audioStreamCount) 条音轨，输出只有 \(output.audioStreamCount) 条"
        }
        for index in 0..<input.audioStreamCount {
            let inputDuration = input.audioStreamDurations.indices.contains(index)
                ? input.audioStreamDurations[index] : 0
            let outputDuration = output.audioStreamDurations.indices.contains(index)
                ? output.audioStreamDurations[index] : 0
            if inputDuration > 0, outputDuration > 0 {
                let expectedDuration = min(inputDuration, output.duration)
                let tolerance = max(0.35, expectedDuration * 0.01)
                if abs(outputDuration - expectedDuration) > tolerance {
                    return String(
                        format: "第 %d 条音轨时长漂移：应约 %.3f 秒，实际 %.3f 秒",
                        index + 1, expectedDuration, outputDuration
                    )
                }
            }

            let inputStart = input.audioStreamStartTimes.indices.contains(index)
                ? input.audioStreamStartTimes[index] : input.videoStartTime
            let outputStart = output.audioStreamStartTimes.indices.contains(index)
                ? output.audioStreamStartTimes[index] : output.videoStartTime
            let inputOffset = inputStart - input.videoStartTime
            let outputOffset = outputStart - output.videoStartTime
            if abs(outputOffset - inputOffset) > 0.25 {
                return String(
                    format: "第 %d 条音轨起点漂移：输入偏移 %.3f 秒，输出偏移 %.3f 秒",
                    index + 1, inputOffset, outputOffset
                )
            }
        }
        return nil
    }

    public struct AudioMuxItem: Sendable, Equatable {
        public let sourceCodec: String
        public let outputCodec: String
        public let copiesSource: Bool
        public let bitrate: String

        public init(sourceCodec: String, outputCodec: String, copiesSource: Bool, bitrate: String) {
            self.sourceCodec = sourceCodec
            self.outputCodec = outputCodec
            self.copiesSource = copiesSource
            self.bitrate = bitrate
        }
    }

    /// Conservative QuickTime/MP4 allowlist. Codecs outside this set are
    /// transcoded independently so one incompatible track does not force a
    /// lossy re-encode of every other track.
    public static func audioMuxPlan(for input: MediaProbe, bitrate: String) -> [AudioMuxItem] {
        let copyableCodecs: Set<String> = ["aac", "alac", "ac3", "eac3", "mp3"]
        return (0..<input.audioStreamCount).map { index in
            let source = input.audioStreamCodecs.indices.contains(index)
                ? input.audioStreamCodecs[index].lowercased()
                : ""
            let copiesSource = copyableCodecs.contains(source)
            return AudioMuxItem(
                sourceCodec: source,
                outputCodec: copiesSource ? source : "aac",
                copiesSource: copiesSource,
                bitrate: bitrate
            )
        }
    }

    public static func audioCodecIssue(input: MediaProbe, output: MediaProbe) -> String? {
        let expected = audioMuxPlan(for: input, bitrate: "").map(\.outputCodec)
        guard expected.count == output.audioStreamCount else {
            return "音轨数量不一致，无法验证编码格式"
        }
        for (index, expectedCodec) in expected.enumerated() {
            let actualCodec = output.audioStreamCodecs.indices.contains(index)
                ? output.audioStreamCodecs[index].lowercased()
                : ""
            if actualCodec != expectedCodec {
                return "第 \(index + 1) 条音轨编码应为 \(expectedCodec)，实际为 \(actualCodec.isEmpty ? "未知" : actualCodec)"
            }
        }
        return nil
    }

    public static func temporalSampleStarts(duration: Double, window: Double = 3) -> [Double] {
        guard duration > 0, window > 0 else { return [] }
        let maximumStart = max(0, duration - window)
        if maximumStart == 0 { return [0] }
        let fractions: [Double] = duration <= 12 ? [0, 1] : [0, 0.25, 0.5, 0.75, 1]
        var result: [Double] = []
        for fraction in fractions {
            let value = maximumStart * fraction
            if result.last.map({ abs($0 - value) > 0.01 }) ?? true { result.append(value) }
        }
        return result
    }

    public static func longestFreezeDuration(in detectorOutput: String, analyzedDuration: Double) -> Double {
        longestFreezeDurations(in: detectorOutput, analyzedDurations: [analyzedDuration]).first ?? 0
    }

    /// Parses independently named `freezedetect@jgvN` filters from one FFmpeg
    /// process. A single unlabeled stream remains supported for diagnostics and
    /// backwards-compatible self-tests.
    public static func longestFreezeDurations(
        in detectorOutput: String,
        analyzedDurations: [Double]
    ) -> [Double] {
        guard !analyzedDurations.isEmpty else { return [] }
        var longest = Array(repeating: 0.0, count: analyzedDurations.count)
        var openFreezeStarts = Array<Double?>(repeating: nil, count: analyzedDurations.count)
        for lineSlice in detectorOutput.split(whereSeparator: \Character.isNewline) {
            let line = String(lineSlice)
            let index = freezeWindowIndex(in: line) ?? (analyzedDurations.count == 1 ? 0 : nil)
            guard let index, analyzedDurations.indices.contains(index) else { continue }
            if let value = freezeValue(in: line, marker: "lavfi.freezedetect.freeze_start:") {
                openFreezeStarts[index] = value
            }
            if let value = freezeValue(in: line, marker: "lavfi.freezedetect.freeze_duration:") {
                longest[index] = max(longest[index], value)
            }
            if line.contains("lavfi.freezedetect.freeze_end:") { openFreezeStarts[index] = nil }
        }
        for index in analyzedDurations.indices {
            if let openFreezeStart = openFreezeStarts[index] {
                longest[index] = max(longest[index], max(0, analyzedDurations[index] - openFreezeStart))
            }
        }
        return longest
    }

    private static func freezeWindowIndex(in line: String) -> Int? {
        guard let range = line.range(of: "[freezedetect@jgv") else { return nil }
        let digits = line[range.upperBound...].prefix(while: { $0.isNumber })
        return digits.isEmpty ? nil : Int(digits)
    }

    private static func freezeValue(in line: String, marker: String) -> Double? {
        guard let range = line.range(of: marker) else { return nil }
        let tail = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = tail.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return nil }
        return Double(token)
    }

    private func validateTemporalContinuity(
        input: URL,
        windows: [TemporalSampleWindow],
        outputFreezeDurations: [Double],
        ffmpeg: URL
    ) async throws {
        let suspiciousIndices = windows.indices.filter {
            outputFreezeDurations.indices.contains($0) && outputFreezeDurations[$0] >= 1.25
        }
        guard !suspiciousIndices.isEmpty else { return }
        try checkCancellation()
        let suspiciousWindows = suspiciousIndices.map { windows[$0] }
        let inputAnalysis = try await analyzeTemporalWindows(
            in: input,
            windows: suspiciousWindows,
            includesLumaSamples: false,
            ffmpeg: ffmpeg
        )
        for (position, outputIndex) in suspiciousIndices.enumerated() {
            let outputFreeze = outputFreezeDurations[outputIndex]
            let inputFreeze = inputAnalysis.freezeDurations.indices.contains(position)
                ? inputAnalysis.freezeDurations[position] : 0
            if outputFreeze > inputFreeze + 0.75 {
                throw ProcessorError.outputValidationFailed(String(
                    format: "在 %.1f 秒附近检测到新增长冻结：输出 %.2f 秒，原片 %.2f 秒",
                    windows[outputIndex].start, outputFreeze, inputFreeze
                ))
            }
        }
    }

    private func analyzeTemporalWindows(
        in video: URL,
        windows: [TemporalSampleWindow],
        includesLumaSamples: Bool,
        ffmpeg: URL
    ) async throws -> TemporalWindowAnalysis {
        guard !windows.isEmpty else { return TemporalWindowAnalysis(lumaSamples: [], freezeDurations: []) }
        var arguments = ["-hide_banner", "-loglevel", "info", "-nostats"]
        for window in windows {
            arguments += [
                "-ss", formatDecimal(window.start),
                "-t", formatDecimal(window.duration),
                "-i", video.path,
            ]
        }

        var filters: [String] = []
        var outputLabels: [String] = []
        for index in windows.indices {
            let freezeInput: String
            if index == 0, includesLumaSamples {
                filters.append("[0:v]split=2[jgv_luma_input][jgv_freeze_input]")
                filters.append("[jgv_luma_input]select=lt(n\\,16),signalstats,metadata=print:file=-[jgv_luma]")
                outputLabels.append("jgv_luma")
                freezeInput = "jgv_freeze_input"
            } else {
                freezeInput = "\(index):v"
            }
            let outputLabel = "jgv_freeze_\(index)"
            filters.append(
                "[\(freezeInput)]scale=320:-2:force_original_aspect_ratio=decrease," +
                "freezedetect@jgv\(index)=n=-50dB:d=1[\(outputLabel)]"
            )
            outputLabels.append(outputLabel)
        }
        arguments += ["-filter_complex", filters.joined(separator: ";")]
        for outputLabel in outputLabels { arguments += ["-map", "[\(outputLabel)]"] }
        arguments += ["-an", "-f", "null", "-"]

        let text = try await runner.run(
            executable: ffmpeg,
            arguments: arguments,
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
        let lumaPrefix = "lavfi.signalstats.YAVG="
        let lumaSamples = text.split(whereSeparator: \Character.isNewline).compactMap { line -> Double? in
            guard line.hasPrefix(lumaPrefix) else { return nil }
            return Double(line.dropFirst(lumaPrefix.count))
        }
        return TemporalWindowAnalysis(
            lumaSamples: lumaSamples,
            freezeDurations: Self.longestFreezeDurations(
                in: text,
                analyzedDurations: windows.map(\.duration)
            )
        )
    }

    private func probe(_ input: URL, ffprobe: URL) async throws -> MediaProbe {
        let output = try await runner.run(
            executable: ffprobe,
            arguments: ["-v", "error", "-show_streams", "-show_format", "-of", "json", input.path]
        )
        guard let data = output.data(using: .utf8),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let streams = json["streams"] as? [[String: Any]],
              let video = streams.first(where: { ($0["codec_type"] as? String) == "video" }) else {
            throw ProcessorError.invalidMedia(input.lastPathComponent)
        }
        let format = json["format"] as? [String: Any]
        let width = numberInt(video["width"])
        let height = numberInt(video["height"])
        let fps = Self.parseRate((video["avg_frame_rate"] as? String) ?? (video["r_frame_rate"] as? String) ?? "0/1")
        let duration = numberDouble(video["duration"]) ?? numberDouble(format?["duration"]) ?? 0
        let reportedFrames = numberInt(video["nb_frames"])
        let estimatedFrames = max(1, Int((duration * fps).rounded()))
        let frameCount = reportedFrames > 0 ? reportedFrames : estimatedFrames
        let audioStreams = streams.filter { ($0["codec_type"] as? String) == "audio" }
        let audioStreamCount = audioStreams.count
        let formatDuration = numberDouble(format?["duration"]) ?? duration
        let videoStartTime = numberDouble(video["start_time"]) ?? 0
        let audioDurations = audioStreams.map { stream in
            if let duration = numberDouble(stream["duration"]) { return duration }
            if let tags = stream["tags"] as? [String: Any],
               let taggedDuration = tags["DURATION"] as? String,
               let duration = Self.parseClockDuration(taggedDuration) {
                return duration
            }
            return formatDuration
        }
        let audioStartTimes = audioStreams.map { numberDouble($0["start_time"]) ?? videoStartTime }
        let audioCodecs = audioStreams.map { ($0["codec_name"] as? String) ?? "" }
        return MediaProbe(
            width: width,
            height: height,
            fps: fps,
            duration: duration,
            frameCount: frameCount,
            audioStreamCount: audioStreamCount,
            frameCountIsReported: reportedFrames > 0,
            videoStartTime: videoStartTime,
            audioStreamDurations: audioDurations,
            audioStreamStartTimes: audioStartTimes,
            audioStreamCodecs: audioCodecs
        )
    }

    public static func parseRate(_ value: String) -> Double {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 2, let numerator = Double(parts[0]), let denominator = Double(parts[1]), denominator != 0 {
            return numerator / denominator
        }
        return Double(value) ?? 0
    }

    public static func parseClockDuration(_ value: String) -> Double? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let hours = Double(parts[0]),
              let minutes = Double(parts[1]),
              let seconds = Double(parts[2]),
              hours >= 0, minutes >= 0, minutes < 60, seconds >= 0, seconds < 60 else {
            return nil
        }
        return hours * 3_600 + minutes * 60 + seconds
    }

    private func numberInt(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) ?? 0 }
        return 0
    }

    private func numberDouble(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    private func prepareOutputDirectory(for input: URL, override: URL?) throws -> URL {
        let directory = Self.outputDirectory(for: input, override: override)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func outputDirectory(for input: URL, override: URL?) -> URL {
        (override ?? input.deletingLastPathComponent()
            .appendingPathComponent("JiGuang Vision Output", isDirectory: true)).standardizedFileURL
    }

    private func stageBatchInput(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.linkItem(at: source, to: destination)
        } catch {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    public func suggestedOutputURL(for input: URL, mode: TaskMode, options: ProcessingOptions) -> URL {
        let directory = options.outputDirectory ?? input.deletingLastPathComponent().appendingPathComponent("JiGuang Vision Output", isDirectory: true)
        let base: String
        switch mode {
        case .imageUpscale where options.usesGenerativeImageEngine(for: mode):
            base = "\(input.deletingPathExtension().lastPathComponent)-GenAI-4x"
        case .imageUpscale, .videoUpscale: base = "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x"
        case .videoInterpolate: base = "\(input.deletingPathExtension().lastPathComponent)-RIFE-\(options.interpolationFactor)xFPS"
        case .videoEnhance: base = "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x-RIFE-\(options.interpolationFactor)xFPS"
        }
        return directory.appendingPathComponent(base).appendingPathExtension(mode.expectsImages ? "png" : "mp4")
    }

    private func uniqueOutputURL(directory: URL, baseName: String, extension ext: String) -> URL {
        var candidate = directory.appendingPathComponent(baseName).appendingPathExtension(ext)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(index)").appendingPathExtension(ext)
            index += 1
        }
        return candidate
    }

    private func countFrames(in directory: URL) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        return names.reduce(into: 0) { count, name in
            if name.hasSuffix(".png") { count += 1 }
        }
    }

    private func frame(numbered index: Int, in directory: URL) throws -> URL {
        let frame = directory.appendingPathComponent(String(format: "%08d.png", index))
        guard FileManager.default.fileExists(atPath: frame.path) else {
            throw ProcessorError.outputValidationFailed(
                "RIFE 分段缺少边界源帧：\(frame.lastPathComponent)"
            )
        }
        return frame
    }

    private func removeTrailingFrames(
        in directory: URL,
        generatedFrameCount: Int,
        count: Int
    ) throws {
        guard count > 0 else { return }
        guard generatedFrameCount > count else {
            throw ProcessorError.outputValidationFailed(
                "RIFE 分段边界没有足够帧可裁剪：现有 \(generatedFrameCount)，需要移除 \(count)"
            )
        }
        for index in (generatedFrameCount - count + 1)...generatedFrameCount {
            try FileManager.default.removeItem(at: frame(numbered: index, in: directory))
        }
    }

    private func fileSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private func availableSpace(at directory: URL) -> Int64 {
        if let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? Int64.max / 4
    }

    private func formatDecimal(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    private func percentForwarder(
        start: Double,
        end: Double,
        stage: String,
        expectedItemCount: Int? = nil,
        progress: @escaping ProgressHandler
    ) -> @Sendable (String) -> Void {
        let coalescer = LockedPercentProgressCoalescer(expectedItemCount: expectedItemCount)
        return { text in
            let lines = text.split(whereSeparator: \Character.isNewline)
            var foundPercent = false
            for lineSlice in lines {
                let line = String(lineSlice)
                if line.contains("dlopen failed dlopen(libvulkan.1.dylib") { continue }
                if let reportedPercent = Self.lastPercent(in: line) {
                    foundPercent = true
                    guard let update = coalescer.consume(reportedPercent: reportedPercent) else { continue }
                    let fraction = start + (end - start) * update.percent / 100
                    let detail: String
                    if let expected = update.expected {
                        detail = String(
                            format: "%.1f%% · 已处理 %d/%d 帧",
                            update.percent,
                            min(update.completed, expected),
                            expected
                        )
                    } else {
                        detail = line
                    }
                    progress(ProgressUpdate(fraction: fraction, stage: stage, detail: detail))
                } else if !line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    progress(ProgressUpdate(fraction: start, stage: stage, detail: line, kind: .log))
                }
            }
            if !foundPercent && lines.isEmpty && !text.isEmpty {
                progress(ProgressUpdate(fraction: start, stage: stage, detail: text, kind: .log))
            }
        }
    }

    private func logForwarder(stage: String, progress: @escaping ProgressHandler) -> @Sendable (String) -> Void {
        { text in
            for line in text.split(whereSeparator: \Character.isNewline) where !line.isEmpty {
                progress(ProgressUpdate(fraction: 0, stage: stage, detail: String(line), kind: .log))
            }
        }
    }

    private func ffmpegProgressForwarder(
        start: Double,
        end: Double,
        stage: String,
        expectedDuration: Double? = nil,
        expectedFrameCount: Int? = nil,
        progress: @escaping ProgressHandler
    ) -> @Sendable (String) -> Void {
        let parser = FFmpegProgressParser(
            expectedDuration: expectedDuration,
            expectedFrameCount: expectedFrameCount
        )
        return { text in
            for event in parser.consume(text) {
                switch event {
                case .progress(let sample):
                    let fraction = start + (end - start) * sample.fraction
                    let percent = sample.fraction * 100
                    let detail: String
                    if let expectedFrameCount, let frame = sample.frame {
                        detail = String(
                            format: "已处理 %d/%d 帧 · %.0f%%",
                            min(frame, expectedFrameCount),
                            expectedFrameCount,
                            percent
                        )
                    } else if let expectedDuration, let elapsed = sample.elapsedSeconds {
                        detail = String(
                            format: "已处理 %.1f/%.1f 秒 · %.0f%%",
                            min(elapsed, expectedDuration),
                            expectedDuration,
                            percent
                        )
                    } else {
                        detail = String(format: "%.0f%%", percent)
                    }
                    progress(ProgressUpdate(fraction: fraction, stage: stage, detail: detail))
                case .log(let line):
                    progress(ProgressUpdate(fraction: start, stage: stage, detail: line, kind: .log))
                }
            }
        }
    }

    private static func lastPercent(in text: String) -> Double? {
        guard let range = text.range(of: #"([0-9]+(?:\.[0-9]+)?)%"#, options: .regularExpression) else { return nil }
        return Double(text[range].dropLast())
    }

    private func resetCancellation() {
        cancellationLock.lock()
        cancellationRequested = false
        cancellationLock.unlock()
    }

    /// The quality audit can be the slowest step after the staged file is
    /// complete. Re-check at the commit boundary so a cancellation observed
    /// during that audit never publishes the staged result as a success.
    private func commitValidatedOutput(stagedOutput: URL, preferredDestination: URL) throws -> URL {
        try checkCancellation()
        return try AtomicOutputCommitter.commit(
            stagedOutput: stagedOutput,
            preferredDestination: preferredDestination,
            beforeCommit: { try self.checkCancellation() }
        )
    }

    private func checkCancellation() throws {
        cancellationLock.lock()
        let cancelled = cancellationRequested
        cancellationLock.unlock()
        if cancelled || Task.isCancelled { throw ProcessorError.cancelled }
    }

    private func rethrowIfCancelled(_ error: Error) throws {
        if error is CancellationError {
            throw CancellationError()
        }
        if let processorError = error as? ProcessorError,
           case .cancelled = processorError {
            throw processorError
        }
    }
}
