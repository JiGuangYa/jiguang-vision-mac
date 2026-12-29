import CoreGraphics
import Foundation
import ImageIO

// Single images and batches: faithful Core ML / ncnn upscaling and the generative engine.
extension MediaProcessor {
    /// Real-ESRGAN ignores ICC profiles. Rotated, wide-gamut and non-native
    /// inputs are rewritten by ImageIO as an upright PNG in the selected
    /// working colour space.
    /// FFmpeg must not do this conversion: it demuxes only the first 512×512
    /// tile of a grid HEIC, which silently replaced the whole photo.
    public static func requiresNormalizedImageInput(
        _ input: URL, orientation: Int, colorSpace: ImageColorSpace = .sRGB
    ) -> Bool {
        if orientation != 1 || !SupportedMedia.nativeUpscaleExtensions.contains(input.pathExtension.lowercased()) {
            return true
        }
        let info = ImageMetadata.colorInfo(at: input)
        return info.nonSRGB || (colorSpace == .source && info.space.name != CGColorSpace.sRGB)
    }

    /// Both faithful backends can consume a directory, so images that share
    /// an output volume reuse one model. Preparation and validation
    /// stay per-file: malformed inputs and missing/bad outputs are isolated in
    /// the same report rather than aborting valid neighbors.
    func processFaithfulImageBatch(
        inputs: [URL],
        options: ProcessingOptions,
        tools: ToolchainStatus,
        outputDirectory: URL,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        assert(options.imageOutputSizing == .scale, "合并推理只支持按倍率输出")
        guard let ffmpeg = tools.ffmpeg, tools.upscaleReady(for: options) else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        var inspected: [Result<ImageMetadata.Input, Error>] = []
        inspected.reserveCapacity(inputs.count)
        // A folder that cannot be written (locked card, read-only share) is a
        // per-file failure on the single-image path. Keep it one here too, so
        // one bad output folder cannot pause the batch and block every later
        // folder on each resume.
        do {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            for input in inputs {
                try checkCancellation()
                inspected.append(Result { try ImageMetadata.Input(at: input, options: options) })
            }
            let preflightInputs = inspected.compactMap { try? $0.get() }.filter { features in
                let size = features.orientedSize
                guard size.width > 0, size.height > 0 else { return false }
                let plan = ImageTargetPlan.plan(sourceWidth: size.width, sourceHeight: size.height, sizing: options.imageOutputSizing, scale: options.scale)
                return !plan.outputLimitExceeded
            }
            if !preflightInputs.isEmpty {
                try preflightFaithfulImageSpace(inputs: preflightInputs, options: options, outputDirectory: outputDirectory)
            }
        } catch {
            try rethrowIfCancelled(error)
            return failedFaithfulImageBatch(inputs: inputs, error: error, progress: progress)
        }
        let inferenceScale = options.currentModel.inferenceScale(for: options.scale)
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-batch-\(UUID().uuidString)", isDirectory: true)
        let preparedDirectory = workRoot.appendingPathComponent("prepared", isDirectory: true)
        let isolatedDirectory = workRoot.appendingPathComponent("isolated", isDirectory: true)
        let inferenceDirectory = workRoot.appendingPathComponent("inference", isDirectory: true)
        let finalDirectory = workRoot.appendingPathComponent("final", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: inputs.first,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        // Registered before any folder exists, so a partial setup is removed.
        defer { try? FileManager.default.removeItem(at: workRoot) }
        do {
            try FileManager.default.createDirectory(at: preparedDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: isolatedDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: inferenceDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: finalDirectory, withIntermediateDirectories: true)
        } catch {
            try rethrowIfCancelled(error)
            return failedFaithfulImageBatch(inputs: inputs, error: error, progress: progress)
        }

        var items: [FaithfulImageBatchItem] = []
        // The normalized inference PNG may be eight-bit. Keep each frozen
        // original keyed by its input index even if preparation skips a file.
        var fidelitySources: [Int: URL] = [:]
        var outputsByIndex = Array<URL?>(repeating: nil, count: inputs.count)
        var failuresByIndex = Array<String?>(repeating: nil, count: inputs.count)

        for (index, input) in inputs.enumerated() {
            try checkCancellation()
            let fraction = 0.1 * Double(index + 1) / Double(inputs.count)
            do {
                guard SupportedMedia.accepts(input, for: .imageUpscale) else {
                    throw ProcessorError.unsupportedInput(input)
                }
                let sourceInput = try frozenFidelitySource(input, in: workRoot, options: options)
                if options.requiresPhotoFidelityProcessing(for: input) { fidelitySources[index] = sourceInput }
                let header = try inspected[index].get()
                let features = try header.isCameraRAW && sourceInput != input
                    ? ImageMetadata.Input(at: input, options: options, rawSnapshot: sourceInput)
                    : header
                let orientedSize = features.orientedSize
                guard orientedSize.width > 0, orientedSize.height > 0 else {
                    throw ProcessorError.invalidMedia("无法读取图片尺寸：\(input.lastPathComponent)")
                }
                if options.requiresPhotoFidelityProcessing(for: input) {
                    try PhotoFidelityProcessor.validateScaledSize(width: orientedSize.width, height: orientedSize.height, scale: options.scale)
                }
                let plan = ImageTargetPlan.plan(sourceWidth: orientedSize.width, sourceHeight: orientedSize.height,
                                                sizing: options.imageOutputSizing, scale: options.scale)
                guard !plan.outputLimitExceeded else {
                    throw ProcessorError.invalidMedia("目标图片尺寸超出限制（\(ImageTargetPlan.outputLimitText)）")
                }
                if let issue = options.imageCompression.dimensionIssue(
                    for: options.imageOutputFormat, width: plan.finalWidth, height: plan.finalHeight
                ) { throw ProcessorError.invalidOptions(issue) }
                let identifier = String(format: "%08d", index)
                let isolated = FaithfulEngineFailureMemory.shared.contains(input)
                let itemDirectory = isolated ? isolatedDirectory : preparedDirectory
                let orientation = features.orientation
                let preparedInput: URL
                if features.isCameraRAW {
                    preparedInput = itemDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                    try prepareCameraRAW(from: sourceInput, to: preparedInput, features: features, fraction: fraction, progress: progress)
                } else if features.requiresNormalization {
                    progress(ProgressUpdate(
                        fraction: fraction,
                        stage: "准备批量图片 · \(index + 1)/\(inputs.count)",
                        detail: orientation != 1
                            ? "应用 EXIF 方向 \(orientation)：\(input.lastPathComponent)"
                            : "转换图片格式：\(input.lastPathComponent)",
                        input: input
                    ))
                    preparedInput = itemDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                    try await QueueExecutionPolicy.detached {
                        try ImageQualityAuditor.writeOrientationNormalizedPNG(from: sourceInput, to: preparedInput, colorSpace: features.workingColorSpace)
                    }.value
                } else {
                    preparedInput = itemDirectory.appendingPathComponent(identifier)
                        .appendingPathExtension(input.pathExtension.lowercased())
                    if options.requiresPhotoFidelityProcessing(for: input) {
                        // AI and interpolation must read the same frozen pixels.
                        try FileManager.default.copyItem(at: sourceInput, to: preparedInput)
                    } else {
                        try stageBatchInput(from: input, to: preparedInput)
                    }
                }
                let preferredOutput = outputDirectory.appendingPathComponent(outputBaseName(for: input, mode: .imageUpscale, options: options, width: orientedSize.width * options.scale, height: orientedSize.height * options.scale))
                    .appendingPathExtension(options.imageOutputFormat.fileExtension)
                let inferenceOutput = inferenceDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                let stagedOutput = inferenceScale == options.scale
                    ? inferenceOutput
                    : finalDirectory.appendingPathComponent(identifier).appendingPathExtension("png")
                items.append(FaithfulImageBatchItem(
                    index: index,
                    input: input,
                    isolated: isolated,
                    preparedInput: preparedInput,
                    features: features,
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

        func markInferenceFailed(_ item: FaithfulImageBatchItem, _ error: Error) {
            failuresByIndex[item.index] = error.localizedDescription
            progress(ProgressUpdate(
                fraction: 0.8,
                stage: "文件处理失败",
                detail: "\(item.input.lastPathComponent)：\(error.localizedDescription)",
                kind: .failedFile,
                input: item.input
            ))
        }

        func rethrowIfBatchAbort(_ error: Error) throws {
            if error is CancellationError || (error as? ProcessorError)?.requiresBatchAbort == true {
                throw error
            }
            try checkCancellation()
        }

        if !items.isEmpty {
            try checkCancellation()
            let groupedItems = items.filter { !$0.isolated }
            var singleItems = items.filter(\.isolated)
            if let first = groupedItems.first {
                let uniform = groupedItems.allSatisfy {
                    $0.inputWidth == first.inputWidth && $0.inputHeight == first.inputHeight
                }
                progress(ProgressUpdate(
                    fraction: 0.1,
                    stage: "AI 批量图片超分",
                    detail: "一次加载 \(options.currentModel.title) · \(groupedItems.count) 张 · \(options.scale)x"
                ))
                do {
                    let cameraInputs = groupedItems.compactMap { $0.features.isCameraRAW ? $0.preparedInput.standardizedFileURL.path : nil }
                    _ = try await CameraRAW.$modelInputs.withValue(Set(cameraInputs)) {
                        try await runFaithfulUpscale(
                            tools: tools,
                            input: preparedDirectory,
                            output: inferenceDirectory,
                            outputIsDirectory: true,
                            options: options,
                            inferenceScale: inferenceScale,
                            start: 0.1,
                            end: 0.78,
                            stage: "AI 批量图片超分",
                            expectedItemCount: groupedItems.count,
                            inputMegapixels: uniform ? first.features.megapixels : nil,
                            longestEdge: groupedItems.map { $0.features.longestEdge }.max(),
                            measureWholeBatch: true,
                            progress: progress
                        )
                    }
                } catch {
                    try rethrowIfBatchAbort(error)
                    // Core ML reports decode, prediction and write errors directly.
                    // Retry each picture individually unless the model itself failed to load.
                    let coreML = tools.coreMLModelURL(for: options, inferenceScale: inferenceScale) != nil
                    let shouldIsolate: Bool
                    switch error {
                    case ProcessorError.missingTools: shouldIsolate = false
                    case ProcessorError.processFailed: shouldIsolate = true
                    default: shouldIsolate = coreML
                    }
                    if shouldIsolate {
                        progress(ProgressUpdate(
                            fraction: 0.1,
                            stage: "AI 批量图片超分",
                            detail: coreML ? "合并推理失败，正在逐文件定位并隔离问题"
                                : "合并推理进程异常退出，正在逐文件定位并隔离问题",
                            kind: .log
                        ))
                        singleItems = (groupedItems + singleItems).sorted { $0.index < $1.index }
                    } else {
                        // Model or launch failures affect every file alike.
                        groupedItems.forEach { markInferenceFailed($0, error) }
                    }
                }
            }
            if !singleItems.isEmpty {
                // A failed directory run removes the inference folder. Only
                // pending single-file attempts depend on recreating it.
                do {
                    try FileManager.default.createDirectory(at: inferenceDirectory, withIntermediateDirectories: true)
                } catch {
                    try rethrowIfBatchAbort(error)
                    singleItems.forEach { markInferenceFailed($0, error) }
                    singleItems.removeAll()
                }
                for (offset, item) in singleItems.enumerated() {
                    try checkCancellation()
                    let stage = "AI 逐张图片超分 · \(offset + 1)/\(singleItems.count)"
                    do {
                        _ = try await CameraRAW.withModelInput(item.preparedInput, fromCamera: item.features.isCameraRAW) {
                            try await runFaithfulUpscale(
                                tools: tools,
                                input: item.preparedInput,
                                output: item.inferenceOutput,
                                options: options,
                                inferenceScale: inferenceScale,
                                start: 0.1 + 0.68 * Double(offset) / Double(singleItems.count),
                                end: 0.1 + 0.68 * Double(offset + 1) / Double(singleItems.count),
                                stage: stage,
                                inputMegapixels: item.features.megapixels,
                                longestEdge: item.features.longestEdge,
                                progress: progress
                            )
                        }
                    } catch {
                        try rethrowIfBatchAbort(error)
                        if case ProcessorError.processFailed = error {
                            FaithfulEngineFailureMemory.shared.record(item.input)
                        }
                        markInferenceFailed(item, error)
                    }
                }
            }
            items.removeAll { failuresByIndex[$0.index] != nil }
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
            // An explicit resize target must never hide a wrong-sized
            // engine result. The old relative FFmpeg scale exposed this.
            if inferenceScale != options.scale {
                do {
                    try validateImageOutputMetadata(item.inferenceOutput,
                        expectedWidth: item.inputWidth * inferenceScale, expectedHeight: item.inputHeight * inferenceScale)
                } catch {
                    markInferenceFailed(item, error)
                    continue
                }
            }
            inferenceReadyItems.append(item)
        }

        if inferenceScale != options.scale, !inferenceReadyItems.isEmpty {
            let resizeFailures = try await batchImageResizeFailures(
                items: inferenceReadyItems,
                inferenceScale: inferenceScale,
                requestedScale: options.scale,
                options: options,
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

        var qualityItems: [FaithfulImageBatchItem] = []
        for item in inferenceReadyItems where failuresByIndex[item.index] == nil {
            try checkCancellation()
            do {
                try await applyPhotoFidelity(
                    input: item.preparedInput, frozenInput: fidelitySources[item.index], selectionInput: item.input,
                    stagedOutput: item.stagedOutput,
                    options: options, colorSpace: item.features.workingColorSpace, fraction: 0.89, progress: progress
                )
                try validateImageOutputMetadata(
                    item.stagedOutput,
                    expectedWidth: item.inputWidth * options.scale,
                    expectedHeight: item.inputHeight * options.scale
                )
                qualityItems.append(item)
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

        if !qualityItems.isEmpty {
            progress(ProgressUpdate(
                fraction: 0.9, stage: "批量解码验收",
                detail: "逐文件检查 \(qualityItems.count) 张输出的完整性"
            ))
            let processorConcurrency = min(
                qualityItems.count,
                Self.imageQualityAuditConcurrency(
                    activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
                )
            )
            let auditWaves = Self.imageQualityAuditExecutionWaves(
                pixelCounts: qualityItems.map {
                    Self.scaledPixelCount(
                        width: $0.inputWidth,
                        height: $0.inputHeight,
                        scale: options.scale
                    )
                },
                maximumConcurrentTasks: QueueExecutionPolicy.current.concurrency(processorConcurrency)
            )
            let concurrency = auditWaves.map(\.count).max() ?? 1
            progress(ProgressUpdate(
                fraction: 0.92,
                stage: "并行结构质量闸门",
                detail: "最多 \(concurrency) 路 / 96 MP · \(auditWaves.count) 波 · 共 \(qualityItems.count) 张 · 保持原顺序提交"
            ))

            var nextToCommit = 0
            var pending: [Int: FaithfulImageAuditOutcome] = [:]
            for wave in auditWaves {
                try checkCancellation()
                QueueExecutionPolicy.observe?(.auditWave, wave.count)
                try await withThrowingTaskGroup(of: FaithfulImageAuditOutcome.self) { group in
                    for position in wave {
                        let item = qualityItems[position]
                        group.addTask(priority: .utility) { [self] in
                            do {
                                try checkCancellation()
                                let validated = try StagedPNG.validate(item.stagedOutput, checkCancellation: checkCancellation)
                                let metrics = try ImageQualityAuditor.auditDecoded(
                                    input: item.preparedInput,
                                    output: item.stagedOutput,
                                    profile: .faithful
                                )
                                try Task.checkCancellation()
                                return FaithfulImageAuditOutcome(
                                    position: position,
                                    metrics: metrics,
                                    failure: nil,
                                    needsDecoderFallback: !validated
                                )
                            } catch {
                                try rethrowIfCancelled(error)
                                return FaithfulImageAuditOutcome(
                                    position: position,
                                    metrics: nil,
                                    failure: error.localizedDescription
                                )
                            }
                        }
                    }

                    while let outcome = try await group.next() {
                        try checkCancellation()
                        pending[outcome.position] = outcome

                        while let ready = pending.removeValue(forKey: nextToCommit) {
                            try checkCancellation()
                            let item = qualityItems[nextToCommit]
                            let base = 0.92 + 0.08 * Double(nextToCommit) / Double(qualityItems.count)
                            let end = 0.92 + 0.08 * Double(nextToCommit + 1) / Double(qualityItems.count)

                            if let quality = ready.metrics {
                                do {
                                    // One ProcessRunner owns one child. Keep rare
                                    // unsupported layouts on the ordered path.
                                    if ready.needsDecoderFallback {
                                        try await validateWithFFmpeg(item.stagedOutput, ffmpeg: ffmpeg)
                                    }
                                    progress(ProgressUpdate(
                                        fraction: max(base, end - 0.005),
                                        stage: "结构质量闸门 · \(nextToCommit + 1)/\(qualityItems.count)",
                                        detail: quality.summary,
                                        kind: .log,
                                        input: item.input
                                    ))
                                    let encoded = try await encodeImageOutput(
                                        item.stagedOutput, in: workRoot, options: options,
                                        expectedWidth: item.inputWidth * options.scale,
                                        expectedHeight: item.inputHeight * options.scale,
                                        input: item.input, ffmpeg: ffmpeg, features: item.features,
                                        finalizedPNG: inferenceScale != options.scale && item.features.finalizeDuringResize(options: options),
                                        progress: progress
                                    )
                                    let output = try commitValidatedOutput(
                                        stagedOutput: encoded.url,
                                        preferredDestination: item.preferredOutput.deletingPathExtension()
                                            .appendingPathExtension(encoded.format.fileExtension),
                                        input: item.input,
                                        recoveryCheckpointHandler: recoveryCheckpointHandler
                                    )
                                    applyPreservedFileDates(output: output, input: item.input, options: options, progress: progress)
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
                                    try rethrowIfRecoveryCheckpointFailed(error)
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
        }

        let completions = inputs.enumerated().compactMap { index, input in
            outputsByIndex[index].map { BatchProcessingCompletion(input: input, output: $0) }
        }
        let failures = inputs.enumerated().compactMap { index, input -> BatchProcessingFailure? in
            failuresByIndex[index].map { BatchProcessingFailure(input: input, message: $0) }
        }
        return BatchProcessingReport(completions: completions, failures: failures)
    }

    /// Reports every input of a directory group as failed with the same
    /// setup error, in input order, exactly like per-file failures.
    private func failedFaithfulImageBatch(
        inputs: [URL],
        error: Error,
        progress: @escaping ProgressHandler
    ) -> BatchProcessingReport {
        let message = error.localizedDescription
        for (index, input) in inputs.enumerated() {
            progress(ProgressUpdate(
                fraction: Double(index + 1) / Double(inputs.count),
                stage: "文件处理失败",
                detail: "\(input.lastPathComponent)：\(message)",
                kind: .failedFile,
                input: input
            ))
        }
        return BatchProcessingReport(
            completions: [],
            failures: inputs.map { BatchProcessingFailure(input: $0, message: message) }
        )
    }

    func processGenerativeImage(
        _ input: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let modelDirectory = tools.generativeModels else {
            throw ProcessorError.missingTools("缺少 VOSR 生成式模型包")
        }
        let processingDate = Date()
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory, options: options)
        var output = outputDirectory.appendingPathComponent(outputBaseName(for: input, mode: .imageUpscale, options: options, width: nil, height: nil, date: processingDate))
            .appendingPathExtension(options.imageOutputFormat.fileExtension)
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: input,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        let stagedOutput = workRoot.appendingPathComponent("generated.png")
        let raw = try CameraRAW.isCandidate(input) ? ImageMetadata.Input(at: input, options: options) : nil
        let prepared: URL
        if let raw {
            guard GenerativeImageProcessor.workingCanvas(sourceWidth: raw.orientedSize.width,
                                                         sourceHeight: raw.orientedSize.height) != nil else {
                throw ProcessorError.invalidMedia("生成式工作画布过大，请先裁切图片或选择忠实超分。")
            }
            prepared = workRoot.appendingPathComponent("oriented-input.png")
            try prepareCameraRAW(from: input, to: prepared, features: raw, fraction: 0, progress: progress)
        } else {
            prepared = input
        }
        do {
            try await generativeProcessor.process(
                input: prepared,
                output: stagedOutput,
                modelDirectory: modelDirectory,
                seed: options.generativeSeed,
                colorAlignment: options.generativeColorAlignment,
                imageColorSpace: options.imageColorSpace,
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
            let quality = try await QueueExecutionPolicy.detached(priority: .utility) {
                try ImageQualityAuditor.audit(input: prepared, output: stagedOutput, profile: .generative)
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
        let sourceSize = try ImageQualityAuditor.orientedPixelSize(at: prepared)
        output = outputDirectory.appendingPathComponent(outputBaseName(for: input, mode: .imageUpscale, options: options, width: sourceSize.width * 4, height: sourceSize.height * 4, date: processingDate))
            .appendingPathExtension(options.imageOutputFormat.fileExtension)
        let encoded = try await encodeImageOutput(
            stagedOutput, in: workRoot, options: options,
            expectedWidth: sourceSize.width * 4, expectedHeight: sourceSize.height * 4,
            input: input, ffmpeg: tools.ffmpeg, features: raw, progress: progress
        )
        let committedOutput = try commitValidatedOutput(
            stagedOutput: encoded.url,
            preferredDestination: output.deletingPathExtension().appendingPathExtension(encoded.format.fileExtension),
            input: input,
            recoveryCheckpointHandler: recoveryCheckpointHandler
        )
        applyPreservedFileDates(output: committedOutput, input: input, options: options, progress: progress)
        progress(ProgressUpdate(
            fraction: 1,
            stage: "已完成",
            detail: committedOutput.path,
            kind: .completedFile,
            input: input
        ))
        return committedOutput
    }

    func processImage(
        _ input: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        guard let ffmpeg = tools.ffmpeg, tools.upscaleReady(for: options) else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        let started = PhotoPerformance.now
        defer { PhotoPerformance.record("total", since: started) }
        let processingDate = Date()
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory, options: options)
        let inspected = try ImageMetadata.Input(at: input, options: options)
        let photo = options.photoAdjustments
        if photo.crop.isActive, photo.crop.region(width: inspected.orientedSize.width, height: inspected.orientedSize.height) == nil {
            throw ProcessorError.invalidMedia("原图太小，无法保留所选画幅，请改用自由裁切。")
        }
        try preflightFaithfulImageSpace(inputs: [inspected], options: options, outputDirectory: outputDirectory)
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try checkpointWorkingDirectory(
            workRoot,
            input: input,
            handler: recoveryCheckpointHandler,
            progress: progress
        )
        try FileManager.default.createDirectory(at: workRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workRoot) }
        let stagedOutput = workRoot.appendingPathComponent("output.png")

        let sourceInput = try frozenFidelitySource(input, in: workRoot, options: options)
        let features = try inspected.isCameraRAW && sourceInput != input
            ? ImageMetadata.Input(at: input, options: options, rawSnapshot: sourceInput)
            : (photo.isActive ? ImageMetadata.Input(at: sourceInput, options: options) : inspected)
        let inputSize = features.orientedSize
        guard inputSize.width > 0, inputSize.height > 0 else {
            throw ProcessorError.invalidMedia("无法读取图片尺寸：\(input.lastPathComponent)")
        }
        let plan = photo.plan(width: inputSize.width, height: inputSize.height, options: options)
        guard !plan.outputLimitExceeded else {
            throw ProcessorError.invalidMedia("目标图片尺寸超出限制（\(ImageTargetPlan.outputLimitText)）")
        }
        if let issue = photo.sizeIssue(width: inputSize.width, height: inputSize.height, plan: plan) {
            throw ProcessorError.invalidMedia(issue)
        }
        if !photo.isActive && options.requiresPhotoFidelityProcessing(for: input) {
            try PhotoFidelityProcessor.validateSize(width: plan.finalWidth, height: plan.finalHeight)
        }
        let normalizedInput: URL
        let orientation = features.orientation
        if photo.isActive {
            progress(ProgressUpdate(fraction: 0.04, stage: "准备照片", detail: "\(photo.summary) · 输出 \(plan.pixelSizeText)",
                                    kind: .log, input: input))
            normalizedInput = workRoot.appendingPathComponent("photo-\(UUID().uuidString).png")
            let work = QueueExecutionPolicy.detached {
                try autoreleasepool {
                    try photo.prepare(snapshot: sourceInput, output: normalizedInput, features: features, options: options,
                                      expected: plan, checkCancellation: { try self.checkCancellation() })
                }
            }
            try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        } else if features.isCameraRAW {
            normalizedInput = workRoot.appendingPathComponent("oriented-input.png")
            try prepareCameraRAW(from: sourceInput, to: normalizedInput, features: features, fraction: 0.04, progress: progress)
        } else if features.requiresNormalization && !CameraRAW.isPrepared(sourceInput) {
            progress(orientation != 1
                ? ProgressUpdate(fraction: 0.04, stage: "规范图片方向", detail: "应用 EXIF 方向 \(orientation)，避免竖拍图片旋转")
                : ProgressUpdate(fraction: 0.05, stage: "转换图片格式", detail: input.lastPathComponent))
            normalizedInput = workRoot.appendingPathComponent("oriented-input.png")
            try await QueueExecutionPolicy.detached {
                try ImageQualityAuditor.writeOrientationNormalizedPNG(from: sourceInput, to: normalizedInput, colorSpace: features.workingColorSpace)
            }.value
        } else if options.requiresPhotoFidelityProcessing(for: input) {
            normalizedInput = workRoot.appendingPathComponent("frozen-input").appendingPathExtension(input.pathExtension)
            try FileManager.default.copyItem(at: sourceInput, to: normalizedInput)
        } else {
            normalizedInput = input
        }
        if let issue = options.imageCompression.dimensionIssue(
            for: options.imageOutputFormat, width: plan.finalWidth, height: plan.finalHeight
        ) { throw ProcessorError.invalidOptions(issue) }
        let output = outputDirectory.appendingPathComponent(outputBaseName(for: input, mode: .imageUpscale, options: options, width: plan.finalWidth, height: plan.finalHeight, date: processingDate))
            .appendingPathExtension(options.imageOutputFormat.fileExtension)
        let preparedInput: URL
        if plan.sourceCrop != nil && !photo.isActive {
            try checkCancellation()
            preparedInput = workRoot.appendingPathComponent("cropped-input.png")
            let cropOutput = preparedInput
            try await QueueExecutionPolicy.detached {
                try plan.writeCroppedPNG(from: normalizedInput, to: cropOutput)
            }.value
        } else {
            preparedInput = normalizedInput
        }
        if plan.exceedsModel {
            progress(ProgressUpdate(fraction: 0.08, stage: "输出尺寸",
                detail: "目标超过 4×，AI 放大 4× 后继续用 Lanczos 放大", kind: .log))
        }
        let width = plan.sourceCrop?.width ?? inputSize.width
        let height = plan.sourceCrop?.height ?? inputSize.height
        let inputMegapixels = Double(width) * Double(height) / 1_000_000
        if let model = Self.directPhotoModel(for: input, options: options, tools: tools) {
            let result = try await CameraRAW.withModelInput(preparedInput, fromCamera: features.isCameraRAW) {
                try await encodeCoreMLPhoto(
                    input: input, prepared: preparedInput, model: model, workRoot: workRoot,
                    options: options, features: features, plan: plan, ffmpeg: ffmpeg, progress: progress
                )
            }
            return try publishImage(result, input: input, output: output, options: options,
                                    recoveryCheckpointHandler: recoveryCheckpointHandler, progress: progress)
        }
        var finalizedPNG = false
        if options.imageOutputSizing != .scale {
            let resizeInput: URL
            if let requestedScale = plan.requestedScale {
                let inferenceScale = options.currentModel.inferenceScale(for: requestedScale)
                let inferenceOutput = workRoot.appendingPathComponent("native-\(inferenceScale)x.png")
                progress(ProgressUpdate(fraction: 0.1, stage: "AI 图片超分",
                    detail: "\(options.currentModel.title) · 推理倍率 \(inferenceScale)x", kind: .log))
                _ = try await CameraRAW.withModelInput(preparedInput, fromCamera: features.isCameraRAW) {
                    try await runFaithfulUpscale(tools: tools, input: preparedInput, output: inferenceOutput,
                        options: options, inferenceScale: inferenceScale,
                        start: 0.1, end: 0.9, stage: "AI 图片超分",
                        inputMegapixels: inputMegapixels, longestEdge: max(width, height), progress: progress)
                }
                resizeInput = inferenceOutput
            } else {
                progress(ProgressUpdate(fraction: 0.1, stage: "输出尺寸",
                    detail: "原图已覆盖目标尺寸，未使用 AI 放大", kind: .log))
                resizeInput = preparedInput
            }
            try checkCancellation()
            let actualSize = try ImageQualityAuditor.orientedPixelSize(at: resizeInput)
            if plan.requestedScale != nil && actualSize.width == plan.finalWidth && actualSize.height == plan.finalHeight {
                try FileManager.default.moveItem(at: resizeInput, to: stagedOutput)
            } else {
                finalizedPNG = try await resizeDisplayImage(
                    resizeInput, to: stagedOutput, plan: plan, features: features,
                    options: options, ffmpeg: ffmpeg, progress: progress
                )
            }
        } else {
            progress(ProgressUpdate(fraction: 0.1, stage: options.imageAIStrength == 0 ? "原图插值" : "AI 图片超分", detail: "\(options.currentModel.title) · \(options.scale)x"))
            let inferenceScale = options.currentModel.inferenceScale(for: options.scale)
            let inferenceOutput = inferenceScale == options.scale
                ? stagedOutput
                : workRoot.appendingPathComponent("native-\(inferenceScale)x.png")
            if options.imageAIStrength == 0 {
                let interpolation = QueueExecutionPolicy.detached {
                    try PhotoFidelityProcessor.writeInterpolatedPNG(
                        from: options.imageOutputFormat == .tiff && !photo.isActive ? sourceInput : preparedInput,
                        to: stagedOutput, scale: options.scale,
                        bitsPerComponent: options.imageOutputFormat == .tiff ? 16 : 8,
                        colorSpace: features.workingColorSpace,
                        checkCancellation: { try self.checkCancellation() })
                }
                try await withTaskCancellationHandler { try await interpolation.value } onCancel: { interpolation.cancel() }
            } else {
                let finishPNG = options.imageOutputFormat == .png && inferenceScale == options.scale
                    && !options.requiresPhotoFidelityProcessing(for: input)
                finalizedPNG = try await CameraRAW.withModelInput(preparedInput, fromCamera: features.isCameraRAW) {
                    try await runFaithfulUpscale(
                        tools: tools,
                        input: preparedInput,
                        output: inferenceOutput,
                        options: options,
                        inferenceScale: inferenceScale,
                        start: 0.1,
                        end: inferenceScale == options.scale ? (options.requiresPhotoFidelityProcessing(for: input) ? 0.93 : 0.96) : 0.9,
                        stage: "AI 图片超分",
                        inputMegapixels: inputMegapixels, longestEdge: max(width, height),
                        finalPNG: finishPNG ? features : nil, progress: progress
                    )
                }

                if inferenceScale != options.scale {
                    try checkCancellation()
                    progress(ProgressUpdate(
                        fraction: 0.91,
                        stage: "生成目标倍率",
                        detail: "原生 \(inferenceScale)x 推理 → 高质量 \(options.scale)x"
                    ))
                    finalizedPNG = try await resizeDisplayImage(
                        inferenceOutput, to: stagedOutput, plan: plan, features: features,
                        options: options, ffmpeg: ffmpeg, progress: progress
                    )
                }
            }
        }
        try checkCancellation()
        guard FileManager.default.fileExists(atPath: stagedOutput.path) else {
            throw ProcessorError.invalidMedia("超分工具没有生成输出文件")
        }
        try await applyPhotoFidelity(input: preparedInput, frozenInput: sourceInput, selectionInput: input,
                                     stagedOutput: stagedOutput, options: options, colorSpace: features.workingColorSpace, progress: progress)
        progress(ProgressUpdate(
            fraction: 0.97,
            stage: "质量闸门",
            detail: "检查尺寸、解码、空白、透明、结构失配与重复拼块"
        ))
        let auditOutput: URL
        if options.imageOutputFormat == .tiff {
            // Keep the 16-bit staged pixels for encoding, while auditing a
            // lossless 8-bit view so the existing structural metrics do
            // not interpret TIFF sample bytes as a different channel order.
            auditOutput = workRoot.appendingPathComponent("quality-audit.png")
            try await QueueExecutionPolicy.detached {
                try ImageMetadata.resizePNG(
                    from: stagedOutput, to: auditOutput,
                    width: plan.finalWidth, height: plan.finalHeight,
                    colorSpace: features.workingColorSpace, bitsPerComponent: 8
                )
            }.value
        } else {
            auditOutput = stagedOutput
        }
        let auditStart = PhotoPerformance.now
        let quality = try await validateImageOutput(
            auditOutput,
            input: preparedInput,
            expectedWidth: plan.finalWidth,
            expectedHeight: plan.finalHeight,
            profile: .faithful,
            ffmpeg: ffmpeg
        )
        progress(ProgressUpdate(
            fraction: 0.99,
            stage: "质量闸门",
            detail: quality.summary,
            kind: .log
        ))
        PhotoPerformance.record("audit", since: auditStart)
        let encoded = try await encodeImageOutput(
            stagedOutput, in: workRoot, options: options,
            expectedWidth: plan.finalWidth, expectedHeight: plan.finalHeight,
            input: input, ffmpeg: ffmpeg, features: features, finalizedPNG: finalizedPNG, progress: progress
        )
        return try publishImage(encoded, input: input, output: output, options: options,
                                recoveryCheckpointHandler: recoveryCheckpointHandler, progress: progress)
    }

    private func publishImage(
        _ encoded: EncodedImageOutput, input: URL, output: URL, options: ProcessingOptions,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?, progress: @escaping ProgressHandler
    ) throws -> URL {
        let committedOutput = try commitValidatedOutput(
            stagedOutput: encoded.url,
            preferredDestination: output.deletingPathExtension().appendingPathExtension(encoded.format.fileExtension),
            input: input,
            recoveryCheckpointHandler: recoveryCheckpointHandler
        )
        applyPreservedFileDates(output: committedOutput, input: input, options: options, progress: progress)
        progress(ProgressUpdate(
            fraction: 1,
            stage: "已完成",
            detail: committedOutput.path,
            kind: .completedFile,
            input: input
        ))
        return committedOutput
    }

    /// FFmpeg scales ordinary 8-bit sRGB pictures. Wide-gamut and 16-bit ones
    /// stay in their working space, which its scaler would not keep.
    private func resizeDisplayImage(
        _ input: URL, to output: URL, plan: ImageTargetPlan, features: ImageMetadata.Input,
        options: ProcessingOptions, ffmpeg: URL, progress: @escaping ProgressHandler
    ) async throws -> Bool {
        try checkCancellation()
        let lanczos = options.imageOutputFormat != .tiff && features.workingColorSpace.name == CGColorSpace.sRGB
        let job = FaithfulImageResize(
            source: input, output: output, width: plan.finalWidth, height: plan.finalHeight, features: features,
            options: options, useLanczos: lanczos,
            finalizePNG: plan.requestedScale != nil && features.finalizeDuringResize(options: options)
        )
        if lanczos {
            _ = try await runner.run(
                executable: ffmpeg, arguments: FaithfulImageResize.arguments(for: [job]),
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: logForwarder(stage: "生成目标尺寸", progress: progress)
            )
        }
        try checkCancellation()
        try await job.finish()
        try checkCancellation()
        return job.finalizePNG
    }

    package func resizeDisplayImage(
        _ input: URL, to output: URL, plan: ImageTargetPlan, ffmpeg: URL,
        progress: @escaping ProgressHandler
    ) async throws {
        try checkCancellation()
        _ = try await runner.run(executable: ffmpeg, arguments: [
            "-hide_banner", "-loglevel", "warning", "-y", "-i", input.path,
            "-frames:v", "1", "-update", "1", "-vf",
            "scale=\(plan.finalWidth):\(plan.finalHeight):flags=lanczos", output.path,
        ], maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
        onOutput: logForwarder(stage: "生成目标尺寸", progress: progress))
    }

    package func encodeImageOutput(
        _ stagedPNG: URL,
        in workDirectory: URL,
        options: ProcessingOptions,
        expectedWidth: Int,
        expectedHeight: Int,
        input: URL,
        ffmpeg: URL?,
        features cached: ImageMetadata.Input? = nil,
        finalizedPNG: Bool = false,
        progress: ProgressHandler
    ) async throws -> EncodedImageOutput {
        try checkCancellation()
        if let issue = options.imageCompression.validationIssue(for: options.imageOutputFormat) {
            throw ProcessorError.invalidOptions(issue)
        }
        let features = cached ?? (try? ImageMetadata.Input(at: input, options: options))
        if options.preserveMetadata && !options.preserveLocation, features?.hasLocationData == true {
            progress(ProgressUpdate(fraction: 0.994, stage: "拍摄信息", detail: "原图包含位置，但未写入位置字段；可开启“包含位置”。", kind: .log, input: input))
        }
        if finalizedPNG {
            return EncodedImageOutput(url: stagedPNG, format: .png, fellBackToPNGForTransparency: false,
                                      sourceHasTransparentPixels: nil)
        }
        let selected = features?.workingColorSpace ?? ImageMetadata.workingColorSpace(at: input, preference: options.imageColorSpace)
        let outputSpace = options.imageColorSpace == .sRGB || selected.name != CGColorSpace.sRGB ? selected : nil
        try checkImageEncodingSpace(in: workDirectory, width: expectedWidth, height: expectedHeight,
                                    options: options, retagJPEGXL: selected.name != CGColorSpace.sRGB)
        if options.imageOutputFormat == .jpegXL && options.preserveMetadata {
            progress(ProgressUpdate(fraction: 0.994, stage: "拍摄信息", detail: "JPEG XL 格式暂不写入拍摄信息，需要保留时请改选 HEIC、JPEG 或 TIFF。", kind: .log, input: input))
        }

        let encoding = QueueExecutionPolicy.detached { [self] in
            let encodeStart = PhotoPerformance.now
            // VOSR keeps its source RGB space. Convert narrow non-sRGB images
            // before the lossy encoder attaches an sRGB tag.
            var encodingInput = stagedPNG
            defer { if encodingInput != stagedPNG { try? FileManager.default.removeItem(at: encodingInput) } }
            if options.imageOutputFormat.isLossy, options.imageEngine == .generative, outputSpace == nil,
               ImageQualityAuditor.hasNonSRGBColorProfile(at: stagedPNG) {
                encodingInput = workDirectory.appendingPathComponent("srgb-\(UUID().uuidString).png")
                try ImageQualityAuditor.writeOrientationNormalizedPNG(from: stagedPNG, to: encodingInput)
            }
            try checkCancellation()
            let result: EncodedImageOutput
            switch options.imageOutputFormat {
            case .webp, .jpegXL:
                // A still encoder can block inside a single large frame and
                // never return to FFmpeg's SIGTERM handler in time. Its work
                // is disposable. Keep the shorter grace period local to this
                // child and retain GUI pause, cancellation and exit waiting.
                let child = MediaProcessor(runner: ProcessRunner(cancellationEscalationDelay: 0.25),
                                           generativeProcessor: generativeProcessor)
                let id = UUID()
                guard registerChildProcessor(child, identifier: id) else { throw ProcessorError.cancelled }
                defer { unregisterChildProcessor(identifier: id) }
                result = try await child.encodeFFmpegImage(
                    encodingInput, into: workDirectory, options: options, ffmpeg: ffmpeg, colorSpace: selected,
                    capture: features?.capture, width: expectedWidth, height: expectedHeight
                )
            default:
                result = try ImageOutputEncoder.encode(
                    stagedPNG: encodingInput, into: workDirectory,
                    format: options.imageOutputFormat, quality: options.imageOutputQuality,
                    capture: features?.capture, preserveLocation: options.preserveLocation, colorSpace: outputSpace,
                    compression: options.imageCompression
                )
            }
            // A JPEG transparency fallback can publish the normalized PNG itself.
            if result.url == encodingInput { encodingInput = stagedPNG }
            var valid = false
            defer {
                if !valid, result.url != stagedPNG { try? FileManager.default.removeItem(at: result.url) }
            }
            PhotoPerformance.record("encode", since: encodeStart)
            try checkCancellation()
            // External codecs have already passed this same ImageIO gate
            // and a strict FFmpeg decode while their child was registered.
            if options.imageOutputFormat != .png && !options.imageOutputFormat.usesFFmpeg {
                let validateStart = PhotoPerformance.now
                try ImageOutputEncoder.validateEncoded(
                    result.url, expectedWidth: expectedWidth, expectedHeight: expectedHeight,
                    expectsAlpha: result.sourceHasTransparentPixels == true
                )
                PhotoPerformance.record("validate", since: validateStart)
            }
            valid = true
            return result
        }
        // CLI interruption cancels the parent Task. Forward that signal to
        // ProcessRunner as well as supporting the GUI's processor.cancel().
        let encoded = try await withTaskCancellationHandler {
            try await encoding.value
        } onCancel: {
            encoding.cancel()
        }
        try checkCancellation()
        if encoded.fellBackToPNGForTransparency {
            progress(ProgressUpdate(fraction: 0.995, stage: "图片编码",
                detail: "含透明像素，JPEG 已改存 PNG", kind: .log, input: input))
        }
        return encoded
    }

    func validateImageOutput(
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
        return try await QueueExecutionPolicy.detached(priority: .utility) {
            try ImageQualityAuditor.auditDecoded(input: input, output: output, profile: profile)
        }.value
    }
}
