import Foundation

/// Retain only the failure category while streaming, even if the engine's
/// diagnostic tail later discards the original allocation error.
private final class RealESRGANMemoryFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var detected = false

    func consume(_ text: String) {
        guard MediaProcessor.isRealESRGANMemoryFailure(text) else { return }
        lock.lock()
        detected = true
        lock.unlock()
    }

    var wasDetected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return detected
    }
}

extension MediaProcessor {
    package static func isRealESRGANMemoryFailure(_ text: String) -> Bool {
        let normalized = text.lowercased()
        return ["vkallocatememory failed", "out of memory", "outofmem", "cannot allocate memory",
                "memory allocation failed", "out_of_device_memory", "out_of_host_memory"]
            .contains(where: normalized.contains)
    }

    /// All outputs here belong exclusively to one inference attempt. A failed
    /// directory run is discarded as a group before retrying; validation and
    /// ordered atomic commits happen only after this method succeeds.
    package func runRealESRGAN(
        executable: URL,
        input: URL,
        output: URL,
        outputIsDirectory: Bool = false,
        models: URL,
        options: ProcessingOptions,
        inferenceScale: Int,
        start: Double,
        end: Double,
        stage: String,
        expectedItemCount: Int? = nil,
        costKey: AIUpscaleCostKey? = nil,
        inputMegapixels: Double? = nil,
        longestEdge: Int? = nil,
        measureWholeBatch: Bool = false,
        physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory,
        progress: @escaping ProgressHandler
    ) async throws {
        let profile = EnginePerformanceProfile(
            physicalMemory: physicalMemory, activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount
        )
        let tiles = profile.realESRGANTileSizes(
            requested: options.tileSize, model: options.currentModel,
            inferenceScale: inferenceScale, longestEdge: longestEdge
        )
        var succeeded = false
        defer {
            if !succeeded { try? FileManager.default.removeItem(at: output) }
        }
        for (index, tile) in tiles.enumerated() {
            try checkCancellation()
            if index > 0 {
                if FileManager.default.fileExists(atPath: output.path) {
                    try FileManager.default.removeItem(at: output)
                }
                if outputIsDirectory {
                    try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                }
            }
            var attemptOptions = options
            attemptOptions.tileSize = tile
            let memoryFailure = RealESRGANMemoryFailure()
            let forward = realESRGANProgressForwarder(
                start: start, end: end, stage: stage, expectedItemCount: expectedItemCount,
                costKey: measureWholeBatch ? nil : costKey, inputMegapixels: inputMegapixels, progress: progress
            )
            do {
                let started = ProcessInfo.processInfo.systemUptime
                let engineOutput = try await runner.run(
                    executable: executable,
                    arguments: realESRGANArguments(input: input, output: output, models: models,
                        options: attemptOptions, inferenceScale: inferenceScale,
                        outputIsDirectory: outputIsDirectory, profile: profile),
                    maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                    onOutput: { text in
                        memoryFailure.consume(text)
                        forward(text)
                    }
                )
                try checkCancellation()
                if let issue = Self.realESRGANDiagnosticIssue(in: engineOutput) {
                    throw ProcessorError.missingTools(issue)
                }
                // Some upstream allocation failures still return status zero.
                if memoryFailure.wasDetected {
                    throw ProcessorError.processFailed(command: executable.lastPathComponent, code: 0,
                        output: "Real-ESRGAN memory allocation failed")
                }
                // The streaming reporter measures intervals between saves.
                // A single file never has a second save. For small photo
                // batches parallel PNG saves may also finish almost together.
                // Time only the successful attempt, including startup and I/O.
                let count = expectedItemCount ?? 1
                if (count == 1 || measureWholeBatch), count > 0,
                   let costKey, let inputMegapixels, inputMegapixels > 0 {
                    let elapsed = ProcessInfo.processInfo.systemUptime - started
                    if elapsed > 0 {
                        progress(ProgressUpdate(
                            fraction: end, stage: stage, detail: "100.0%",
                            aiCostSample: AIUpscaleCostSample(
                                key: costKey, secondsPerInputMegapixel: elapsed / (inputMegapixels * Double(count))
                            )
                        ))
                    }
                }
                succeeded = true
                return
            } catch {
                try rethrowIfCancelled(error)
                guard case ProcessorError.processFailed = error,
                      memoryFailure.wasDetected, index + 1 < tiles.count else { throw error }
                progress(ProgressUpdate(fraction: start, stage: stage,
                    detail: "显存不足，分块由 \(tile) 改为 \(tiles[index + 1]) 重试", kind: .log))
            }
        }
    }
}
