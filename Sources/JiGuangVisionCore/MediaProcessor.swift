import CoreGraphics
import Foundation
import ImageIO

public final class MediaProcessor: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (ProgressUpdate) -> Void
    public typealias EncoderFallbackHandler = @Sendable (EncoderFallbackRequest) async -> Bool
    public typealias RecoveryCheckpointHandler = @Sendable (ProcessingSessionChange) throws -> Void

    /// Temporary video frames favor fast, lossless PNG encoding. Level 1 keeps
    /// decoded pixels identical while avoiding the much heavier default zlib
    /// work; final user-facing PNGs retain their existing compression policy.
    public static let intermediatePNGCompressionLevel = 1

    /// The storage budget remains the primary chunk limit. This ceiling keeps
    /// directory sizes bounded while avoiding needless model/process restarts
    /// for low-resolution and interpolation-only videos.
    public static let maximumVideoChunkFrames = 600

    /// Seconds decoded before a chunk's window opens. MPEG-TS has no keyframe
    /// index, so a seek lands on an arbitrary packet and the decoder drops
    /// frames until the next keyframe; starting early lets that keyframe
    /// arrive before the window. Indexed containers already seek to a
    /// keyframe, so this adds decoding only where keyframes are dense.
    static let videoChunkSeekPreroll: Double = 3
    /// Temporal denoisers need a little more history than the ordinary seek
    /// guard. This is used only when a cleaning filter is enabled.
    static let videoCleanupSeekPreroll: Double = 5

    let runner: ProcessRunner
    let generativeProcessor: GenerativeImageProcessor
    /// Replaces the memory/CPU-derived limit for faithful inference groups.
    /// Only `jgv-selftest` sets it, to exercise the two-way path on any Mac.
    let faithfulInferenceConcurrencyOverride: Int?
    /// Replaces the volume's free-space query. Only `jgv-selftest` sets it,
    /// to exercise the low-space paths without filling a disk.
    let availableSpaceOverride: (@Sendable (URL) -> Int64)?
    let cancellationLock = NSLock()
    var cancellationRequested = false
    let pauseLock = NSCondition()
    var pauseRequested = false
    let childProcessorsLock = NSLock()
    var activeChildProcessors: [UUID: MediaProcessor] = [:]

    public convenience init(
        runner: ProcessRunner = ProcessRunner(),
        generativeProcessor: GenerativeImageProcessor = GenerativeImageProcessor()
    ) {
        self.init(
            runner: runner,
            generativeProcessor: generativeProcessor,
            faithfulInferenceConcurrencyOverride: nil
        )
    }

    package init(
        runner: ProcessRunner,
        generativeProcessor: GenerativeImageProcessor,
        faithfulInferenceConcurrencyOverride: Int?,
        availableSpaceOverride: (@Sendable (URL) -> Int64)? = nil
    ) {
        self.runner = runner
        self.generativeProcessor = generativeProcessor
        self.faithfulInferenceConcurrencyOverride = faithfulInferenceConcurrencyOverride.map { max(1, $0) }
        self.availableSpaceOverride = availableSpaceOverride
    }

    public func cancel() {
        markCancellationRequested()
        resume()
        runner.cancel()
        snapshotChildProcessors().forEach { $0.cancel() }
    }

    /// Cancels the active external tool and does not return until that child
    /// has actually exited. App termination uses this stronger boundary so a
    /// delayed SIGKILL cannot be lost when the parent process disappears.
    public func cancelAndWait() async {
        markCancellationRequested()
        resume()
        await runner.cancelAndWait()
        let children = snapshotChildProcessors()
        await withTaskGroup(of: Void.self) { group in
            for child in children {
                group.addTask { await child.cancelAndWait() }
            }
        }
    }

    /// Pauses external tools immediately and makes in-process engines stop at
    /// their next frame or tile boundary. Child processors are paused too.
    @discardableResult
    public func pause() -> Bool {
        pauseLock.lock()
        pauseRequested = true
        pauseLock.unlock()
        let didPause = runner.pause()
        snapshotChildProcessors().forEach { _ = $0.pause() }
        return didPause || !snapshotChildProcessors().isEmpty
    }

    public func resume() {
        pauseLock.lock()
        pauseRequested = false
        pauseLock.broadcast()
        pauseLock.unlock()
        _ = runner.resume()
        snapshotChildProcessors().forEach { $0.resume() }
    }

    public var isPaused: Bool {
        pauseLock.lock()
        defer { pauseLock.unlock() }
        return pauseRequested
    }

    func markCancellationRequested() {
        cancellationLock.lock()
        cancellationRequested = true
        cancellationLock.unlock()
    }

    func snapshotChildProcessors() -> [MediaProcessor] {
        childProcessorsLock.lock()
        let children = Array(activeChildProcessors.values)
        childProcessorsLock.unlock()
        return children
    }

    func registerChildProcessor(_ processor: MediaProcessor, identifier: UUID) -> Bool {
        cancellationLock.lock()
        let cancelled = cancellationRequested
        cancellationLock.unlock()
        guard !cancelled, !Task.isCancelled else {
            processor.cancel()
            return false
        }
        childProcessorsLock.lock()
        activeChildProcessors[identifier] = processor
        childProcessorsLock.unlock()

        // Close the registration race with cancel(): if cancellation arrived
        // after the first check, the child is now visible and is also stopped
        // directly here.
        cancellationLock.lock()
        let cancelledAfterRegistration = cancellationRequested
        cancellationLock.unlock()
        if cancelledAfterRegistration || Task.isCancelled {
            processor.cancel()
            unregisterChildProcessor(identifier: identifier)
            return false
        }
        pauseLock.lock()
        let pausedAfterRegistration = pauseRequested
        pauseLock.unlock()
        if pausedAfterRegistration { _ = processor.pause() }
        return true
    }

    func unregisterChildProcessor(identifier: UUID) {
        childProcessorsLock.lock()
        activeChildProcessors.removeValue(forKey: identifier)
        childProcessorsLock.unlock()
    }

    public func process(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        encoderFallbackHandler: EncoderFallbackHandler? = nil,
        recoveryCheckpointHandler: RecoveryCheckpointHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> [URL] {
        resetCancellation()
        let tools = try validatedTools(for: mode, options: options)
        guard !inputs.isEmpty else { return [] }

        var completions: [BatchProcessingCompletion] = []
        let encoderSelections = EncoderSelectionCache()
        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let mappedProgress = mappedProgressHandler(
                index: index,
                count: inputs.count,
                input: input,
                progress: progress
            )
            try await processInput(
                input, completions: &completions, videoQueue: nil,
                mode: mode,
                options: options,
                tools: tools,
                encoderSelections: encoderSelections,
                encoderFallbackHandler: encoderFallbackHandler,
                recoveryCheckpointHandler: recoveryCheckpointHandler,
                progress: mappedProgress
            )
        }
        return completions.map(\.output)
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
        recoveryCheckpointHandler: RecoveryCheckpointHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        resetCancellation()
        let tools = try validatedTools(for: mode, options: options)
        guard !inputs.isEmpty else { return BatchProcessingReport(completions: [], failures: []) }

        if usesFaithfulGroups(mode: mode, options: options), inputs.count > 1 {
            return try await processFaithfulImageGroups(
                inputs: inputs,
                options: options,
                tools: tools,
                recoveryCheckpointHandler: recoveryCheckpointHandler,
                progress: progress
            )
        }
        return try await processBatchIndividually(
            inputs: inputs,
            mode: mode,
            options: options,
            tools: tools,
            encoderFallbackHandler: encoderFallbackHandler,
            recoveryCheckpointHandler: recoveryCheckpointHandler,
            progress: progress
        )
    }

    /// Processes a queue that may be edited while it runs. Work is taken one
    /// step at a time: a video or a single picture, or for grouped pictures
    /// exactly the wave of subprocesses `processBatch` would start next, so
    /// model loads and memory limits are the same and everything behind that
    /// wave can still be moved, removed or added.
    public func processQueue(
        _ queue: RunningQueue,
        mode: TaskMode,
        options: ProcessingOptions,
        policy: QueueExecutionPolicy = .standard,
        preflight: QueuePreflight? = nil,
        encoderFallbackHandler: EncoderFallbackHandler? = nil,
        recoveryCheckpointHandler: RecoveryCheckpointHandler? = nil,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        try queue.beginDraining()
        resetCancellation()
        defer { queue.seal() }
        let checkpoint: RecoveryCheckpointHandler = recoveryCheckpointHandler ?? { try queue.record($0) }
        return try await policy.run {
            try await self.drainQueue(queue, mode: mode, options: options, preflight: preflight,
                                      encoderFallbackHandler: encoderFallbackHandler,
                                      recoveryCheckpointHandler: checkpoint, progress: progress)
        }
    }

    private func drainQueue(
        _ queue: RunningQueue, mode: TaskMode, options: ProcessingOptions, preflight: QueuePreflight?,
        encoderFallbackHandler: EncoderFallbackHandler?, recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        let initial = queue.planningSnapshot
        var prepared = preflight ?? QueuePreflight()
        var revision = initial.revision
        var finishedInputs = 0
        if revision != prepared.revision { prepared = QueuePreflight() }
        try checkCancellation()
        try prepareQueueRecipes(&prepared, inputs: initial.waiting, locks: initial.locks, mode: mode, options: options)
        let encoderSelections = EncoderSelectionCache()
        var completions: [BatchProcessingCompletion] = []
        var failures: [BatchProcessingFailure] = []
        while true {
            try checkCancellation()
            let snapshot = queue.planningSnapshot
            guard let first = snapshot.waiting.first else {
                if queue.claim([], revision: snapshot.revision) != nil { break }
                continue
            }
            let recipe = snapshot.locks.recipe(for: first, mode: mode, options: options)
            if snapshot.revision != revision {
                // Edits can reintroduce an earlier recipe after the model or
                // its files changed. Don't reuse a stale tool/model snapshot.
                prepared = QueuePreflight()
                revision = snapshot.revision
            }
            let validated: QueuePreflight.Entry
            do {
                validated = try prepareQueueRecipe(recipe, in: &prepared)
            } catch {
                if queue.planningSnapshot.revision != snapshot.revision { continue }
                throw error
            }
            let grouped = usesFaithfulGroups(mode: recipe.mode, options: recipe.options)
            let limit = QueueExecutionPolicy.current.concurrency(grouped ? faithfulInferenceTaskLimit * 32 : 1)
            let candidates = recipe.prefix(of: snapshot.waiting, limit: limit, locks: snapshot.locks,
                                           mode: mode, options: options)
            guard !candidates.isEmpty else { throw ProcessorError.invalidOptions("队列参数无效，请检查处理设置") }
            var planningOptions = recipe.options
            planningOptions.resolvedCurrentModel = validated.model
            let planned = candidates.count > 1 ? nextFaithfulWave(of: candidates, options: planningOptions) : candidates
            guard let inputs = queue.claim(planned, revision: snapshot.revision, recipe: recipe) else { continue }
            // A running edit may introduce a recipe or file after preflight.
            try recipe.validate(inputs: inputs)
            let mode = recipe.mode
            let options = planningOptions.scopedToQueueInputs(inputs)
            let tools = validated.tools
            try checkCancellation()

            // One bar for the whole queue, whose length may change meanwhile.
            let finished = finishedInputs
            let queueProgress: ProgressHandler = { update in
                if update.finishesInput, let input = update.input { queue.finish(input) }
                let total = Double(finished + inputs.count + queue.unstartedInputs.count)
                progress(ProgressUpdate(
                    fraction: min(1, (Double(finished) + update.fraction * Double(inputs.count)) / total),
                    stage: update.stage, detail: update.detail, kind: update.kind,
                    input: update.input, aiCostSample: update.aiCostSample,
                    videoRange: update.videoRange, videoSegments: update.videoSegments
                ))
            }
            let report = if inputs.count > 1 {
                try await processFaithfulImageGroups(
                    inputs: inputs, options: options, tools: tools,
                    recoveryCheckpointHandler: recoveryCheckpointHandler, progress: queueProgress
                )
            } else {
                try await processBatchIndividually(
                    inputs: inputs, mode: mode, options: options, tools: tools,
                    encoderFallbackHandler: encoderFallbackHandler, encoderSelections: encoderSelections,
                    videoQueue: mode.expectsImages ? nil : queue,
                    recoveryCheckpointHandler: recoveryCheckpointHandler, progress: queueProgress
                )
            }
            inputs.forEach(queue.finish)
            finishedInputs += inputs.count
            completions += report.completions
            failures += report.failures
        }
        return BatchProcessingReport(completions: completions, failures: failures)
    }

    /// Preflight all distinct effective recipes before the GUI takes over
    /// recovery state. Never require an unused global model to be installed.
    public struct QueuePreflight: Sendable {
        fileprivate struct Entry: Sendable {
            let recipe: QueueRecipe
            let model: CurrentUpscaleModel?
            let tools: ToolchainStatus
        }
        fileprivate var entries: [Entry] = []
        fileprivate var revision: UInt64 = 0
    }

    public func preflightQueue(inputs: [URL], locks: QueuePresetLocks, mode: TaskMode,
                               options: ProcessingOptions, revision: UInt64 = 0) throws -> QueuePreflight {
        var result = QueuePreflight()
        result.revision = revision
        try prepareQueueRecipes(&result, inputs: inputs, locks: locks, mode: mode, options: options)
        return result
    }

    private func prepareQueueRecipes(_ cache: inout QueuePreflight, inputs: [URL], locks: QueuePresetLocks,
                                     mode: TaskMode, options: ProcessingOptions) throws {
        for recipe in try locks.recipes(for: inputs, mode: mode, options: options) {
            _ = try prepareQueueRecipe(recipe, in: &cache)
        }
    }

    private func prepareQueueRecipe(_ recipe: QueueRecipe, in cache: inout QueuePreflight) throws -> QueuePreflight.Entry {
        if let entry = cache.entries.first(where: { $0.recipe == recipe }) { return entry }
        // File-specific selections are validated against their own inputs,
        // above. Revalidating another recipe's boxes here could reject a
        // valid display-fit job. Tool discovery is independent of them.
        var copy = recipe.options.scopedToQueueInputs([])
        if recipe.mode.performsUpscale, !copy.usesGenerativeImageEngine(for: recipe.mode) {
            copy.resolvedCurrentModel = try copy.resolvedModelForTask()
        }
        let tools = try validatedTools(for: recipe.mode, options: copy)
        let entry = QueuePreflight.Entry(recipe: recipe, model: copy.resolvedCurrentModel, tools: tools)
        cache.entries.append(entry)
        return entry
    }

    func usesFaithfulGroups(mode: TaskMode, options: ProcessingOptions) -> Bool {
        mode == .imageUpscale && options.imageEngine == .faithful
            && options.imageOutputSizing == .scale && options.imageAIStrength > 0
            && !options.photoAdjustments.isActive
    }

    func processBatchIndividually(
        inputs: [URL],
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderFallbackHandler: EncoderFallbackHandler?,
        encoderSelections: EncoderSelectionCache = EncoderSelectionCache(),
        videoQueue: RunningQueue? = nil,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        var completions: [BatchProcessingCompletion] = []
        var failures: [BatchProcessingFailure] = []
        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let mappedProgress = mappedProgressHandler(
                index: index,
                count: inputs.count,
                input: input,
                progress: progress
            )
            do {
                try await processInput(
                    input, completions: &completions, videoQueue: videoQueue,
                    mode: mode,
                    options: options,
                    tools: tools,
                    encoderSelections: encoderSelections,
                    encoderFallbackHandler: encoderFallbackHandler,
                    recoveryCheckpointHandler: recoveryCheckpointHandler,
                    progress: mappedProgress
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ProcessorError {
                if error.requiresBatchAbort { throw error }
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
        return BatchProcessingReport(completions: completions, failures: failures)
    }

    func validatedTools(for mode: TaskMode, options: ProcessingOptions) throws -> ToolchainStatus {
        if let issue = options.validationIssue(for: mode) {
            throw ProcessorError.invalidOptions(issue)
        }
        let tools = ToolLocator.discover()
        guard tools.isReady(for: mode, options: options) else {
            throw ProcessorError.missingTools(tools.missingSummary(for: mode, options: options))
        }
        if mode.performsUpscale, !options.usesGenerativeImageEngine(for: mode),
           tools.coreMLModelURL(for: options, inferenceScale: options.model.inferenceScale(for: options.scale)) == nil {
            guard let modelDirectory = tools.modelDirectory(for: options) else {
                if let customName = options.customModelName, !customName.isEmpty {
                    throw ProcessorError.missingTools("缺少自定义模型：\(customName)，请重新导入后再开始")
                }
                throw ProcessorError.missingTools("缺少 Real-ESRGAN 模型目录")
            }
            let selected: CurrentUpscaleModel
            if let customName = options.customModelName, !customName.isEmpty {
                do { _ = try CustomModelStore().validateIntegrity(named: customName) }
                catch let error as CustomModelError { throw ProcessorError.missingTools(error.localizedDescription) }
                selected = options.currentModel
            } else {
                selected = options.currentModel
            }
            guard selected.isCustom || options.model.isAvailable(in: modelDirectory) else {
                throw ProcessorError.missingTools("缺少超分模型：\(selected.title)")
            }
            if selected.isCustom {
                let filesOK = selected.requiredModelFilenames.allSatisfy { FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path) }
                guard filesOK else { throw ProcessorError.missingTools("自定义模型“\(selected.title)”文件不完整，请重新导入") }
            }
        }
        return tools
    }

    func mappedProgressHandler(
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
                input: update.input ?? input,
                aiCostSample: update.aiCostSample,
                videoRange: update.videoRange,
                videoSegments: update.videoSegments
            ))
        }
    }

    func processInput(
        _ input: URL,
        completions: inout [BatchProcessingCompletion],
        videoQueue: RunningQueue?,
        mode: TaskMode,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        encoderSelections: EncoderSelectionCache,
        encoderFallbackHandler: EncoderFallbackHandler?,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws {
        guard SupportedMedia.accepts(input, for: mode) else {
            throw ProcessorError.unsupportedInput(input)
        }
        guard mode == .imageUpscale else {
            try await processVideoRanges(input, completions: &completions, videoQueue: videoQueue,
                mode: mode, options: options, tools: tools, encoderSelections: encoderSelections,
                encoderFallbackHandler: encoderFallbackHandler, recoveryCheckpointHandler: recoveryCheckpointHandler, progress: progress)
            return
        }
        func singleImage() async throws -> URL {
            if let animation = try AnimatedImage.read(input) {
                return try await processAnimatedImage(
                    input,
                    animation: animation,
                    options: options,
                    tools: tools,
                    recoveryCheckpointHandler: recoveryCheckpointHandler,
                    progress: progress
                )
            }
            if options.usesGenerativeImageEngine(for: mode) {
                return try await processGenerativeImage(
                    input,
                    options: options,
                    tools: tools,
                    recoveryCheckpointHandler: recoveryCheckpointHandler,
                    progress: progress
                )
            }
            return try await processImage(
                input,
                options: options,
                tools: tools,
                recoveryCheckpointHandler: recoveryCheckpointHandler,
                progress: progress
            )
        }
        let output = try await singleImage()
        completions.append(BatchProcessingCompletion(input: input, output: output))
    }

    func prepareOutputDirectory(for input: URL, override: URL?, options: ProcessingOptions? = nil) throws -> URL {
        let directory = options.map { outputDirectory(for: input, options: $0) } ?? Self.outputDirectory(for: input, override: override)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static func outputDirectory(for input: URL, override: URL?) -> URL {
        (override ?? input.deletingLastPathComponent()
            .appendingPathComponent("JiGuang Vision Output", isDirectory: true)).standardizedFileURL
    }

    func stageBatchInput(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.linkItem(at: source, to: destination)
        } catch {
            try FileManager.default.copyItem(at: source, to: destination)
        }
    }

    public func suggestedOutputURL(for input: URL, mode: TaskMode, options: ProcessingOptions) -> URL {
        suggestedOutputURL(for: input, mode: mode, options: options, width: nil, height: nil, fps: nil)
    }

    public func suggestedOutputURL(
        for input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        width: Int?,
        height: Int?,
        fps: Double?
    ) -> URL {
        let directory = options.outputNaming.outputDirectory(for: input, override: options.outputDirectory)
        let base = outputBaseName(for: input, mode: mode, options: options, width: width, height: height, fps: fps)
        let ext: String
        if mode.expectsImages {
            ext = options.imageOutputFormat.fileExtension
        } else {
            // A synchronous preview cannot probe all subtitle tracks. Explicit
            // MKV is exact, while auto keeps the legacy MP4 preview until the
            // input analysis selects a container.
            if options.videoContainerSettings.container == .mkv {
                ext = "mkv"
            } else if options.videoContainerSettings.container == .mov
                        || ((options.videoCodec == .prores422 || options.videoCodec == .prores422HQ)
                            && options.videoContainerSettings.container == .auto) {
                ext = "mov"
            } else {
                ext = "mp4"
            }
        }
        return directory.appendingPathComponent(base).appendingPathExtension(ext)
    }

    func uniqueOutputURL(directory: URL, baseName: String, extension ext: String) -> URL {
        var candidate = directory.appendingPathComponent(baseName).appendingPathExtension(ext)
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)-\(index)").appendingPathExtension(ext)
            index += 1
        }
        return candidate
    }

    func fileSize(of url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    func availableSpace(at directory: URL) -> Int64 {
        if let availableSpaceOverride { return availableSpaceOverride(directory) }
        if let values = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? Int64.max / 4
    }

    func formatDecimal(_ value: Double) -> String {
        Self.decimalArgument(value)
    }

    static func decimalArgument(_ value: Double) -> String {
        String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    func resetCancellation() {
        cancellationLock.lock()
        cancellationRequested = false
        cancellationLock.unlock()
    }

    /// The quality audit can be the slowest step after the staged file is
    /// complete. Re-check at the commit boundary so a cancellation observed
    /// during that audit never publishes the staged result as a success. A
    /// recovery checkpoint is executed by `AtomicOutputCommitter` after the
    /// exact collision-resolved rename and before success returns, enclosing
    /// work-directory cleanup, or a later input can begin.
    func commitValidatedOutput(
        stagedOutput: URL,
        preferredDestination: URL,
        input: URL,
        beforeRename: (URL) throws -> Void = { _ in },
        recoveryCheckpointHandler: RecoveryCheckpointHandler?
    ) throws -> URL {
        try checkCancellation()
        return try AtomicOutputCommitter.commit(
            stagedOutput: stagedOutput,
            preferredDestination: preferredDestination,
            beforeCommit: { try self.checkCancellation() },
            beforeRename: beforeRename,
            afterCommit: { output in
                try self.persistRecoveryCheckpoint(
                    .completed(input: input, output: output),
                    handler: recoveryCheckpointHandler
                )
            }
        )
    }

    /// Record cleanup intent before creating the directory. A crash after the
    /// durable checkpoint but before `mkdir` is harmless because recovery
    /// treats a confirmed-missing directory as already clean; the opposite
    /// order could leave a large unowned cache after a crash.
    func checkpointWorkingDirectory(
        _ directory: URL,
        input: URL?,
        handler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) throws {
        try persistRecoveryCheckpoint(.workDirectory(directory), handler: handler)
        progress(ProgressUpdate(
            fraction: 0,
            stage: "记录暂存目录",
            detail: directory.path,
            kind: .workingDirectory,
            input: input
        ))
    }

    func persistRecoveryCheckpoint(
        _ change: ProcessingSessionChange,
        handler: RecoveryCheckpointHandler?
    ) throws {
        guard let handler else { return }
        do {
            try handler(change)
        } catch let error as ProcessorError {
            if case .recoveryCheckpointFailed = error { throw error }
            throw ProcessorError.recoveryCheckpointFailed(
                change: change,
                detail: error.localizedDescription
            )
        } catch {
            throw ProcessorError.recoveryCheckpointFailed(
                change: change,
                detail: error.localizedDescription
            )
        }
    }

    func checkCancellation() throws {
        pauseLock.lock()
        while pauseRequested {
            _ = pauseLock.wait(until: Date().addingTimeInterval(0.1))
            if Task.isCancelled {
                pauseLock.unlock()
                throw CancellationError()
            }
        }
        pauseLock.unlock()
        cancellationLock.lock()
        let cancelled = cancellationRequested
        cancellationLock.unlock()
        if cancelled || Task.isCancelled { throw ProcessorError.cancelled }
    }

    func rethrowIfCancelled(_ error: Error) throws {
        if error is CancellationError {
            throw CancellationError()
        }
        if let processorError = error as? ProcessorError,
           case .cancelled = processorError {
            throw processorError
        }
    }

    func rethrowIfRecoveryCheckpointFailed(_ error: Error) throws {
        guard let processorError = error as? ProcessorError,
              case .recoveryCheckpointFailed = processorError else { return }
        throw processorError
    }
}
