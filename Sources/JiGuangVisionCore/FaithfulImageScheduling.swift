import Foundation

/// Resolves every existing ancestor before reattaching a not-yet-created
/// output suffix. Foundation leaves a symlink unresolved when the final path
/// does not exist, which is the normal first-run state for an output folder.
/// Recovery cleanup uses the same rule to recognize work directories that
/// grouped image jobs created under the resolved folder.
func canonicalDirectoryURL(_ directory: URL) -> URL {
    var ancestor = directory.standardizedFileURL
    var missingComponents: [String] = []
    let manager = FileManager.default

    while !manager.fileExists(atPath: ancestor.path) {
        let parent = ancestor.deletingLastPathComponent()
        guard parent.path != ancestor.path else { break }
        missingComponents.append(ancestor.lastPathComponent)
        ancestor = parent
    }

    var canonical = ancestor.resolvingSymlinksInPath().standardizedFileURL
    for component in missingComponents.reversed() {
        canonical.appendPathComponent(component, isDirectory: true)
    }
    return canonical.standardizedFileURL
}

/// A contiguous faithful-upscale subprocess unit. Jobs retain their original
/// input range so reports and terminal progress can always be reassembled in
/// submission order.
public struct FaithfulImageSchedulingJob: Sendable, Equatable {
    public let inputRange: Range<Int>
    public let outputDirectory: URL
    public let estimatedOutputPixels: Int64

    public init(
        inputRange: Range<Int>,
        outputDirectory: URL,
        estimatedOutputPixels: Int64
    ) {
        self.inputRange = inputRange
        self.outputDirectory = canonicalDirectoryURL(outputDirectory)
        self.estimatedOutputPixels = max(1, estimatedOutputPixels)
    }
}

/// Inputs whose single-file inference made Real-ESRGAN exit with an error
/// in this process. A retry infers them on their own, so one file that crashes
/// the engine cannot fail its whole directory group again. Keyed by path, size
/// and modification date, so an edited file gets another grouped attempt.
final class FaithfulEngineFailureMemory: @unchecked Sendable {
    static let shared = FaithfulEngineFailureMemory()

    private let lock = NSLock()
    private var keys = Set<String>()

    func record(_ input: URL) {
        guard let key = Self.key(for: input) else { return }
        lock.lock()
        keys.insert(key)
        lock.unlock()
    }

    func contains(_ input: URL) -> Bool {
        guard let key = Self.key(for: input) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return keys.contains(key)
    }

    private static func key(for input: URL) -> String? {
        guard let values = try? input.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize,
              let modified = values.contentModificationDate else { return nil }
        return "\(input.standardizedFileURL.path)\u{0}\(size)\u{0}\(modified.timeIntervalSinceReferenceDate)"
    }
}

struct FaithfulImageJobOutcome: Sendable {
    let index: Int
    let report: BatchProcessingReport
}

struct FaithfulImageBatchItem: Sendable {
    let index: Int
    let input: URL
    /// Known to make the engine fail; inferred on its own, never in the
    /// directory run.
    let isolated: Bool
    let preparedInput: URL
    let inputWidth: Int
    let inputHeight: Int
    let preferredOutput: URL
    let inferenceOutput: URL
    let stagedOutput: URL
}

struct FaithfulImageAuditOutcome: Sendable {
    let position: Int
    let metrics: ImageQualityMetrics?
    let failure: String?
}

final class OrderedFaithfulProgressSink: @unchecked Sendable {
    private let lock = NSLock()
    private let progress: MediaProcessor.ProgressHandler
    private var lastFraction = 0.0

    init(progress: @escaping MediaProcessor.ProgressHandler) {
        self.progress = progress
    }

    /// Lifecycle events are forwarded at the exact commit/failure boundary.
    /// Delaying a completed-file event to preserve cross-directory display
    /// order would leave a crash window where the output exists but the
    /// recovery journal does not know it was committed. Final reports remain
    /// input ordered through the indexed result array below.
    func submit(_ update: ProgressUpdate) {
        lock.lock()
        emitLocked(update)
        lock.unlock()
    }

    private func emitLocked(_ update: ProgressUpdate) {
        let fraction = max(lastFraction, update.fraction)
        lastFraction = fraction
        progress(ProgressUpdate(
            fraction: fraction,
            stage: update.stage,
            detail: update.detail,
            kind: update.kind,
            input: update.input,
            aiCostSample: update.aiCostSample
        ))
    }
}

extension MediaProcessor {
    /// A 96 MP cap bounds decoded output pressure across every concurrently
    /// active Real-ESRGAN process, rather than applying the limit separately to
    /// each process. One oversized image is admitted alone to guarantee
    /// forward progress.
    public static let maximumConcurrentFaithfulImagePixels: Int64 = 96_000_000

    /// The inputs of the first wave `processFaithfulImageGroups` would run for
    /// this list. A wave has at most one job per slot and a job at most 32
    /// pictures, so looking further ahead cannot change it.
    func nextFaithfulWave(of inputs: [URL], options: ProcessingOptions) -> [URL] {
        let taskLimit = faithfulInferenceTaskLimit
        let candidates = Array(inputs.prefix(taskLimit * 32))
        let jobs = Self.faithfulImageSchedulingJobs(
            inputs: candidates,
            outputDirectories: candidates.map { options.outputNaming.outputDirectory(for: $0, override: options.outputDirectory) },
            scale: max(options.currentModel.inferenceScale(for: options.scale), options.scale)
        )
        let wave = Self.faithfulImageExecutionWaves(jobs: jobs, maximumConcurrentTasks: taskLimit).first ?? []
        return Array(candidates.prefix(wave.last?.inputRange.upperBound ?? 1))
    }

    var faithfulInferenceTaskLimit: Int {
        faithfulInferenceConcurrencyOverride ?? Self.faithfulImageInferenceConcurrency(
            activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory
        )
    }

    /// Runs faithful image subprocesses in deterministic, resource-bounded
    /// waves. Distinct output directories may overlap only on machines with
    /// enough unified memory; one directory always has a single writer.
    func processFaithfulImageGroups(
        inputs: [URL],
        options: ProcessingOptions,
        tools: ToolchainStatus,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        let inferenceScale = options.currentModel.inferenceScale(for: options.scale)
        let outputDirectories = inputs.map { options.outputNaming.outputDirectory(for: $0, override: options.outputDirectory) }
        let jobs = Self.faithfulImageSchedulingJobs(
            inputs: inputs,
            outputDirectories: outputDirectories,
            scale: max(inferenceScale, options.scale)
        )
        let taskLimit = faithfulInferenceTaskLimit
        let waves = Self.faithfulImageExecutionWaves(
            jobs: jobs,
            maximumConcurrentTasks: taskLimit
        )
        let progressSink = OrderedFaithfulProgressSink(progress: progress)
        var reports = Array<BatchProcessingReport?>(repeating: nil, count: jobs.count)
        var jobOffset = 0

        progressSink.submit(ProgressUpdate(
            fraction: 0,
            stage: "忠实图片有界调度",
            detail: "最多 \(taskLimit) 路 · 总输出像素预算 96 MP · \(jobs.count) 个稳定任务",
            kind: .log,
            input: inputs.first
        ))

        for (waveOffset, wave) in waves.enumerated() {
            try checkCancellation()
            let waveStartIndex = jobOffset
            let wavePixels = wave.reduce(Int64(0)) { total, job in
                let cost = max(1, job.estimatedOutputPixels)
                return total > Int64.max - cost ? Int64.max : total + cost
            }
            let waveBudgetDetail = wavePixels <= Self.maximumConcurrentFaithfulImagePixels
                ? "峰值 \(wavePixels / 1_000_000)/96 MP"
                : "超大单图 \(wavePixels / 1_000_000) MP 独占运行"
            progressSink.submit(ProgressUpdate(
                fraction: Double(wave.first?.inputRange.lowerBound ?? 0) / Double(inputs.count),
                stage: "忠实图片有界调度",
                detail: "第 \(waveOffset + 1)/\(waves.count) 波 · \(wave.count) 个进程 · \(waveBudgetDetail)",
                kind: .log,
                input: wave.first?.inputRange.first.map { inputs[$0] }
            ))

            try await withThrowingTaskGroup(of: FaithfulImageJobOutcome.self) { group in
                var waveChildren: [MediaProcessor] = []
                for (waveIndex, job) in wave.enumerated() {
                    let resultIndex = waveStartIndex + waveIndex
                    let child = MediaProcessor(
                        runner: runner.makeIndependentRunner(),
                        generativeProcessor: GenerativeImageProcessor(),
                        faithfulInferenceConcurrencyOverride: nil,
                        availableSpaceOverride: availableSpaceOverride
                    )
                    let childIdentifier = UUID()
                    guard registerChildProcessor(child, identifier: childIdentifier) else {
                        throw ProcessorError.cancelled
                    }
                    waveChildren.append(child)
                    group.addTask { [self] in
                        defer { unregisterChildProcessor(identifier: childIdentifier) }
                        let groupInputs = Array(inputs[job.inputRange])
                        guard let firstInput = groupInputs.first else {
                            return FaithfulImageJobOutcome(
                                index: resultIndex,
                                report: BatchProcessingReport(completions: [], failures: [])
                            )
                        }
                        let base = Double(job.inputRange.lowerBound) / Double(inputs.count)
                        let span = Double(job.inputRange.count) / Double(inputs.count)
                        let groupedProgress: ProgressHandler = { update in
                            progressSink.submit(ProgressUpdate(
                                fraction: base + update.fraction * span,
                                stage: update.stage,
                                detail: update.detail,
                                kind: update.kind,
                                input: update.input ?? firstInput,
                                aiCostSample: update.aiCostSample
                            ))
                        }
                        groupedProgress(ProgressUpdate(
                            fraction: 0,
                            stage: "批量图片分组 \(resultIndex + 1)/\(jobs.count)",
                            detail: "同一输出目录复用一次模型 · \(groupInputs.count) 张 · 独占写入 · 预算 \(job.estimatedOutputPixels / 1_000_000) MP",
                            kind: .log,
                            input: firstInput
                        ))
                        let report: BatchProcessingReport
                        if groupInputs.count > 1 {
                            report = try await child.processFaithfulImageBatch(
                                inputs: groupInputs,
                                options: options,
                                tools: tools,
                                outputDirectory: job.outputDirectory,
                                recoveryCheckpointHandler: recoveryCheckpointHandler,
                                progress: groupedProgress
                            )
                        } else {
                            report = try await child.processBatchIndividually(
                                inputs: groupInputs,
                                mode: .imageUpscale,
                                options: options,
                                tools: tools,
                                encoderFallbackHandler: nil,
                                recoveryCheckpointHandler: recoveryCheckpointHandler,
                                progress: groupedProgress
                            )
                        }
                        return FaithfulImageJobOutcome(index: resultIndex, report: report)
                    }
                }

                // `for try await` would rethrow the first error and silently
                // drop every later one. A sibling that fails its recovery
                // checkpoint has already published its output, so its change
                // must still reach the app, or a resume would process that
                // input again and write a numbered duplicate.
                var firstFailure: Error?
                while !group.isEmpty {
                    do {
                        guard let outcome = try await group.next() else { break }
                        reports[outcome.index] = outcome.report
                    } catch {
                        if firstFailure == nil {
                            firstFailure = error
                            // Task cancellation does not reach the siblings'
                            // detached CPU work; their own flags do.
                            group.cancelAll()
                            waveChildren.forEach { $0.cancel() }
                        } else if let published = Self.publishedChangeUpdate(from: error) {
                            progressSink.submit(published)
                        }
                    }
                }
                if let firstFailure { throw firstFailure }
            }
            jobOffset += wave.count
        }

        return BatchProcessingReport(
            completions: reports.compactMap { $0 }.flatMap(\.completions),
            failures: reports.compactMap { $0 }.flatMap(\.failures)
        )
    }

    /// A recovery-checkpoint failure carries a change that already happened:
    /// a published output or a recorded work directory. Turned into the
    /// progress event the app folds into its session, it survives even when
    /// another error is the one that ends the batch.
    static func publishedChangeUpdate(from error: Error) -> ProgressUpdate? {
        guard let processorError = error as? ProcessorError,
              case .recoveryCheckpointFailed(let change, _) = processorError else { return nil }
        switch change {
        case .completed(let input, let output):
            return ProgressUpdate(fraction: 0, stage: "已完成", detail: output.path, kind: .completedFile, input: input)
        case .workDirectory(let directory):
            return ProgressUpdate(fraction: 0, stage: "记录暂存目录", detail: directory.path, kind: .workingDirectory)
        case .appendedInputs, .reorderedInputs, .removedInput:
            return nil
        }
    }

    /// ImageIO may internally parallelize decoding, so quality audits use at
    /// most half of the active CPUs and never more than four workers.
    public static func imageQualityAuditConcurrency(activeProcessorCount: Int) -> Int {
        min(4, max(1, activeProcessorCount / 2))
    }

    /// Stable audit waves cap both CPU work and aggregate decoded output
    /// pixels. A single image larger than the budget is admitted alone so
    /// unusually large valid inputs still make forward progress.
    public static func imageQualityAuditExecutionWaves(
        pixelCounts: [Int64],
        maximumConcurrentTasks: Int,
        maximumPixels: Int64 = maximumConcurrentFaithfulImagePixels
    ) -> [[Int]] {
        guard !pixelCounts.isEmpty else { return [] }
        let taskLimit = max(1, maximumConcurrentTasks)
        let pixelLimit = max(1, maximumPixels)
        var waves: [[Int]] = []
        var next = 0

        while next < pixelCounts.count {
            var wave: [Int] = []
            var pixels: Int64 = 0
            while next < pixelCounts.count, wave.count < taskLimit {
                let cost = max(1, pixelCounts[next])
                let overflows = pixels > Int64.max - cost
                let exceedsBudget = !wave.isEmpty && (overflows || pixels + cost > pixelLimit)
                if exceedsBudget { break }
                wave.append(next)
                pixels = overflows ? Int64.max : pixels + cost
                next += 1
            }
            if wave.isEmpty {
                wave.append(next)
                next += 1
            }
            waves.append(wave)
        }
        return waves
    }

    /// Returns stable contiguous groups whose inputs resolve to the same output
    /// directory. Revisited directories form later jobs and the wave scheduler
    /// prevents those writers from overlapping.
    public static func faithfulImageBatchRanges(
        inputs: [URL],
        outputDirectory override: URL?
    ) -> [Range<Int>] {
        let directories = inputs.map { outputDirectory(for: $0, override: override) }
        return faithfulImageBatchRanges(inputs: inputs, outputDirectories: directories)
    }

    public static func faithfulImageBatchRanges(
        inputs: [URL],
        outputDirectories: [URL]
    ) -> [Range<Int>] {
        guard !inputs.isEmpty, outputDirectories.count == inputs.count else { return [] }
        var ranges: [Range<Int>] = []
        var start = 0
        var previousDirectory = outputDirectories[0].standardizedFileURL.path
        for index in inputs.indices.dropFirst() {
            let directory = outputDirectories[index].standardizedFileURL.path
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
        maximumPixels: Int64 = maximumConcurrentFaithfulImagePixels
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

    /// Every Real-ESRGAN invocation targets GPU 0 and owns a separate model
    /// graph. A 16 GB unified-memory Mac therefore remains single-process. Two
    /// processes are allowed only when both CPU capacity and at least 32 GiB of
    /// physical memory are available; the pixel budget remains the stronger
    /// bound for large images.
    public static func faithfulImageInferenceConcurrency(
        activeProcessorCount: Int,
        physicalMemoryBytes: UInt64
    ) -> Int {
        let thirtyTwoGiB = UInt64(32) * 1_024 * 1_024 * 1_024
        guard activeProcessorCount >= 8, physicalMemoryBytes >= thirtyTwoGiB else { return 1 }
        return 2
    }

    /// Stable FIFO waves enforce task count, aggregate output pixels, and one
    /// active writer per output directory. The directory constraint preserves
    /// deterministic collision numbering even for selections ordered A/B/A.
    public static func faithfulImageExecutionWaves(
        jobs: [FaithfulImageSchedulingJob],
        maximumConcurrentTasks: Int,
        maximumPixels: Int64 = maximumConcurrentFaithfulImagePixels
    ) -> [[FaithfulImageSchedulingJob]] {
        guard !jobs.isEmpty else { return [] }
        let taskLimit = max(1, maximumConcurrentTasks)
        let pixelLimit = max(1, maximumPixels)
        var waves: [[FaithfulImageSchedulingJob]] = []
        var next = 0

        while next < jobs.count {
            var wave: [FaithfulImageSchedulingJob] = []
            var directories = Set<String>()
            var pixels: Int64 = 0

            while next < jobs.count, wave.count < taskLimit {
                let job = jobs[next]
                let directory = faithfulImageOutputDirectoryKey(job.outputDirectory)
                let cost = max(1, job.estimatedOutputPixels)
                let overflows = pixels > Int64.max - cost
                let exceedsPixels = !wave.isEmpty && (overflows || pixels + cost > pixelLimit)
                let conflictsWithWriter = directories.contains(directory)
                if exceedsPixels || conflictsWithWriter { break }

                wave.append(job)
                directories.insert(directory)
                pixels = overflows ? Int64.max : pixels + cost
                next += 1
            }

            // The first job may exceed the budget, but it must run alone so a
            // very large valid image cannot permanently stall the queue.
            if wave.isEmpty {
                wave.append(jobs[next])
                next += 1
            }
            waves.append(wave)
        }
        return waves
    }

    static func faithfulImageSchedulingJobs(
        inputs: [URL],
        outputDirectory override: URL?,
        scale: Int
    ) -> [FaithfulImageSchedulingJob] {
        let directories = inputs.map { outputDirectory(for: $0, override: override) }
        return faithfulImageSchedulingJobs(inputs: inputs, outputDirectories: directories, scale: scale)
    }

    static func faithfulImageSchedulingJobs(
        inputs: [URL],
        outputDirectories: [URL],
        scale: Int
    ) -> [FaithfulImageSchedulingJob] {
        let scale = max(1, scale)
        var jobs: [FaithfulImageSchedulingJob] = []
        for directoryRange in faithfulImageBatchRanges(inputs: inputs, outputDirectories: outputDirectories) {
            let pixelCounts = directoryRange.map { index -> Int64 in
                guard let size = try? ImageQualityAuditor.orientedPixelSize(at: inputs[index]) else {
                    return 1
                }
                return scaledPixelCount(width: size.width, height: size.height, scale: scale)
            }
            guard let first = directoryRange.first else { continue }
            let directory = outputDirectories[first]
            // An animation groups its frames itself, so it must be a job of its
            // own. A weight above the limit keeps every neighbour out.
            let isAnimation = directoryRange.map { AnimatedImage.isAnimation(inputs[$0]) }
            let weights = zip(pixelCounts, isAnimation).map { $1 ? maximumConcurrentFaithfulImagePixels + 1 : $0 }
            // Each job loads the model once, but every inference output stays
            // on disk until its group commits. An unbounded group (a whole
            // batch with an explicit output folder) needed hundreds of GB of
            // temporary PNGs for large photos, and a crash or cancel late in
            // it committed nothing. Split each folder into stable groups of at
            // most 32 images and 96 MP of inference pixels; one oversized
            // image still forms its own group. Groups for the same folder run
            // one after another, so input order and single-writer hold.
            for group in imageSubprocessBatchRanges(pixelCounts: weights) {
                let range = (directoryRange.lowerBound + group.lowerBound)..<(directoryRange.lowerBound + group.upperBound)
                // A child may later hand its whole group to FFmpeg. Budget the
                // worst possible active group, not only the largest input, so
                // two children cannot each consume a separate 96 MP allowance
                // at the same time.
                let activePixels = isAnimation[group.lowerBound]
                    ? Array(repeating: pixelCounts[group.lowerBound], count: animationFramesPerGroup)
                    : Array(pixelCounts[group])
                jobs.append(FaithfulImageSchedulingJob(
                    inputRange: range,
                    outputDirectory: directory,
                    estimatedOutputPixels: faithfulImageConcurrentPixelCost(pixelCounts: activePixels)
                ))
            }
        }
        return jobs
    }

    /// Conservative peak pixel cost for one directory job. Internal FFmpeg
    /// work is split at 96 MP, so a multi-image job costs the smaller of its
    /// aggregate pixels and that cap. An individual oversized image must retain
    /// its real cost so the wave scheduler runs it alone.
    public static func faithfulImageConcurrentPixelCost(pixelCounts: [Int64]) -> Int64 {
        guard !pixelCounts.isEmpty else { return 1 }
        var total: Int64 = 0
        var largest: Int64 = 1
        for rawCount in pixelCounts {
            let count = max(1, rawCount)
            largest = max(largest, count)
            total = total > Int64.max - count ? Int64.max : total + count
        }
        if largest > maximumConcurrentFaithfulImagePixels { return largest }
        return min(total, maximumConcurrentFaithfulImagePixels)
    }

    /// Free space a faithful directory group must find before it writes
    /// anything, beyond the files it needs.
    static let faithfulImageSpaceHeadroomBytes: Int64 = 256 * 1_024 * 1_024

    /// Work files and committed outputs share the output volume. Check it
    /// before registering or creating a work directory, even for a single file.
    func preflightFaithfulImageSpace(
        inputs: [URL], options: ProcessingOptions, outputDirectory: URL
    ) throws {
        let requiredBytes = Self.faithfulImageGroupRequiredBytes(inputs: inputs, options: options)
        if requiredBytes == Int64.max {
            throw ProcessorError.invalidMedia("目标图片尺寸超出限制（\(ImageTargetPlan.outputLimitText)）")
        }
        let availableBytes = availableSpace(at: outputDirectory)
        guard requiredBytes <= availableBytes else {
            throw ProcessorError.insufficientSpace(
                requiredGB: Double(requiredBytes) / 1_000_000_000,
                availableGB: Double(availableBytes) / 1_000_000_000
            )
        }
    }

    /// Charge source copies at file size and generated images at 4 bytes
    /// per pixel, with headroom once per group. Use the same crop, model
    /// tier and final dimensions as the single-image pipeline.
    private static func faithfulImageGroupRequiredBytes(
        inputs: [URL], options: ProcessingOptions
    ) -> Int64 {
        var total = faithfulImageSpaceHeadroomBytes
        func addBytes(_ bytes: Int64) {
            let (sum, addOverflow) = total.addingReportingOverflow(bytes)
            total = addOverflow ? Int64.max : sum
        }
        func imageBytes(width: Int, height: Int, scale: Int = 1) -> Int64 {
            let pixels = scaledPixelCount(width: width, height: height, scale: scale)
            let (bytes, overflow) = pixels.multipliedReportingOverflow(by: 4)
            return overflow ? Int64.max : bytes
        }
        for input in inputs {
            // Preparation reports unreadable metadata per file, as before.
            guard let size = try? ImageQualityAuditor.orientedPixelSize(at: input),
                  size.width > 0, size.height > 0 else { continue }
            // Both the requested and native scales are at most 4×.
            guard size.width <= Int.max / 4, size.height <= Int.max / 4 else { return Int64.max }
            let plan = ImageTargetPlan.plan(sourceWidth: size.width, sourceHeight: size.height,
                                            sizing: options.imageOutputSizing, scale: options.scale)
            guard !plan.outputLimitExceeded else { return Int64.max }
            let width = plan.sourceCrop?.width ?? size.width
            let height = plan.sourceCrop?.height ?? size.height
            let fidelity = options.requiresPhotoFidelityProcessing(for: input)
            let normalizes = (fidelity || plan.sourceCrop != nil)
                && requiresNormalizedImageInput(input, orientation: ImageQualityAuditor.orientation(at: input), colorSpace: options.imageColorSpace)
            if fidelity {
                // Fidelity always freezes the source, then either normalizes
                // it to PNG or prepares a second byte-for-byte copy.
                let pngBytes = imageBytes(width: size.width, height: size.height)
                let fileSize = try? input.resourceValues(forKeys: [.fileSizeKey]).fileSize
                let frozenBytes = fileSize.map(Int64.init) ?? pngBytes
                addBytes(frozenBytes)
                addBytes(normalizes ? pngBytes : frozenBytes)
            } else {
                // Normalization leaves a full-size PNG alongside the crop.
                if normalizes { addBytes(imageBytes(width: size.width, height: size.height)) }
                addBytes(imageBytes(width: width, height: height))
            }
            let finalBytes = imageBytes(width: plan.finalWidth, height: plan.finalHeight)
            var needsSeparateStagedOutput = true
            if options.imageAIStrength > 0, let requestedScale = plan.requestedScale {
                let inferenceScale = options.currentModel.inferenceScale(for: requestedScale)
                addBytes(imageBytes(width: width, height: height, scale: inferenceScale))
                needsSeparateStagedOutput = width * inferenceScale != plan.finalWidth || height * inferenceScale != plan.finalHeight
            }
            if needsSeparateStagedOutput { addBytes(finalBytes) } // Resized or interpolated PNG.
            if fidelity && options.imageAIStrength > 0 { addBytes(finalBytes) } // Fusion before replacement.
            addBytes(finalBytes) // Committed output.
        }
        return total
    }

    /// Writer isolation is intentionally conservative: resolving symlinks and
    /// folding case serializes aliases on normal case-insensitive APFS. On a
    /// case-sensitive volume it may serialize two distinct case-only paths,
    /// which costs concurrency but cannot compromise output correctness.
    public static func faithfulImageOutputDirectoryKey(_ directory: URL) -> String {
        canonicalDirectoryURL(directory).path
            .precomposedStringWithCanonicalMapping
            .lowercased()
    }

    static func scaledPixelCount(width: Int, height: Int, scale: Int) -> Int64 {
        let width = Int64(max(1, width))
        let height = Int64(max(1, height))
        let scale = Int64(max(1, scale))
        let (basePixels, baseOverflow) = width.multipliedReportingOverflow(by: height)
        let (scaleSquared, scaleOverflow) = scale.multipliedReportingOverflow(by: scale)
        guard !baseOverflow, !scaleOverflow else { return Int64.max }
        let (pixels, overflow) = basePixels.multipliedReportingOverflow(by: scaleSquared)
        return overflow ? Int64.max : pixels
    }

    func resizeFilter(from inferenceScale: Int, to requestedScale: Int) -> String {
        "scale=iw*\(requestedScale)/\(inferenceScale):ih*\(requestedScale)/\(inferenceScale):flags=lanczos"
    }

    func batchImageResizeFailures(
        items: [FaithfulImageBatchItem],
        inferenceScale: Int,
        requestedScale: Int,
        colorSpacePreference: ImageColorSpace,
        bitsPerComponent: Int = 8,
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
            progress(ProgressUpdate(
                fraction: groupStart,
                stage: "批量生成目标倍率",
                detail: "第 \(batchIndex)/\(batchCount) 组 · 合并处理 \(chunk.count) 张 · 原生 \(inferenceScale)x → \(requestedScale)x"
            ))
            let useLegacyScaler = bitsPerComponent == 8 && chunk.allSatisfy {
                let source = ImageMetadata.workingColorSpace(at: $0.input, preference: colorSpacePreference).name
                let srgb = ImageMetadata.workingColorSpace(at: $0.input, preference: .sRGB).name
                return source == srgb
            }
            if useLegacyScaler {
                do {
                    _ = try await runner.run(
                        executable: ffmpeg,
                        arguments: batchImageResizeArguments(items: chunk, inferenceScale: inferenceScale, requestedScale: requestedScale),
                        maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                        onOutput: logForwarder(stage: "批量生成目标倍率", progress: progress)
                    )
                    continue
                } catch {
                    try rethrowIfCancelled(error)
                    progress(ProgressUpdate(fraction: groupStart, stage: "批量生成目标倍率", detail: "合并处理失败，正在逐文件定位并隔离问题", kind: .log))
                }
            }
            for item in chunk {
                try checkCancellation()
                do {
                    if useLegacyScaler {
                        _ = try await runner.run(
                            executable: ffmpeg,
                            arguments: ["-hide_banner", "-loglevel", "warning", "-y", "-i", item.inferenceOutput.path,
                                        "-frames:v", "1", "-update", "1", "-vf",
                                        resizeFilter(from: inferenceScale, to: requestedScale), item.stagedOutput.path],
                            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                            onOutput: logForwarder(stage: "生成目标倍率", progress: progress)
                        )
                        continue
                    }
                    let colorSpace = ImageMetadata.workingColorSpace(
                        at: item.input, preference: colorSpacePreference
                    )
                    try await Task.detached(priority: .userInitiated) {
                        try ImageMetadata.resizePNG(
                            from: item.inferenceOutput, to: item.stagedOutput,
                            width: item.inputWidth * requestedScale,
                            height: item.inputHeight * requestedScale,
                            colorSpace: colorSpace, bitsPerComponent: bitsPerComponent
                        )
                    }.value
                } catch {
                    try rethrowIfCancelled(error)
                    try? FileManager.default.removeItem(at: item.stagedOutput)
                    failures[item.index] = error.localizedDescription
                }
            }
        }
        return failures
    }

    private func batchImageResizeArguments(items: [FaithfulImageBatchItem], inferenceScale: Int, requestedScale: Int) -> [String] {
        var arguments = ["-hide_banner", "-loglevel", "warning", "-y"]
        for item in items { arguments.append(contentsOf: ["-i", item.inferenceOutput.path]) }
        for (offset, item) in items.enumerated() {
            arguments.append(contentsOf: ["-map", "\(offset):v:0", "-frames:v", "1", "-update", "1",
                                          "-vf", resizeFilter(from: inferenceScale, to: requestedScale), item.stagedOutput.path])
        }
        return arguments
    }

    func batchImageDecodeFailures(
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
        scaledPixelCount(width: item.inputWidth, height: item.inputHeight, scale: scale)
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

    func validateImageOutputMetadata(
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

    func validateImageDecodability(_ output: URL, ffmpeg: URL) async throws {
        _ = try await runner.run(
            executable: ffmpeg,
            arguments: [
                "-hide_banner", "-loglevel", "error",
                "-i", output.path, "-frames:v", "1", "-f", "null", "-",
            ],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
    }
}
