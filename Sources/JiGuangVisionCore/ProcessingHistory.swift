import Foundation

public struct ProcessingHistoryEntry: Codable, Equatable, Sendable, Identifiable {
    public struct Dimensions: Codable, Equatable, Sendable, CustomStringConvertible {
        public let width: Int
        public let height: Int
        public var description: String { "\(width)×\(height)" }
    }

    public let id: UUID
    public let input: URL
    public let output: URL
    public let completedAt: Date
    public let elapsedSeconds: TimeInterval
    public let grouped: Bool
    public let mode: TaskMode
    public let options: ProcessingOptions
    public let presetName: String?
    public private(set) var inputSize: Dimensions?
    public private(set) var outputSize: Dimensions?

    package init(input: URL, output: URL, elapsed: TimeInterval, grouped: Bool, session: PendingProcessingSession) {
        id = UUID()
        self.input = input
        self.output = output
        completedAt = Date()
        elapsedSeconds = elapsed
        self.grouped = grouped
        let recipe = session.presetLocks.recipe(for: input, mode: session.mode, options: session.options)
        mode = recipe.mode
        presetName = session.presetLocks[input]?.name
        var snapshot = recipe.options.scopedToQueueInputs([input])
        snapshot.resolvedCurrentModel = nil
        snapshot.resumeVideoSegments = false
        snapshot.outputNaming.folderRoots = []
        options = snapshot
    }

    /// Do not redirect a new batch to a past destination. File-specific
    /// edits only come back when their original source is actually queued.
    public func reusing(on current: ProcessingOptions, inputs: [URL]) -> ProcessingOptions {
        var result = options
        result.outputDirectory = current.outputDirectory
        result.outputNaming.folderRoots = current.outputNaming.folderRoots
        result.imageProtectionSelections = current.imageProtectionSelections
        result.videoRangeSelections = current.videoRangeSelections
        if inputs.contains(where: { $0.standardizedFileURL == input.standardizedFileURL }) {
            if mode.expectsImages {
                result.imageProtectionSelections.removeAll { $0.input.standardizedFileURL == input.standardizedFileURL }
                result.imageProtectionSelections += options.imageProtectionSelections
            } else {
                result.videoRangeSelections.removeAll { $0.input.standardizedFileURL == input.standardizedFileURL }
                result.videoRangeSelections += options.videoRangeSelections
                result.videoRangeSelections = Array(result.videoRangeSelections.suffix(ProcessingOptions.maximumVideoRangeSelections))
            }
        }
        return result
    }

    func measured(ffprobe: URL?) async -> Self {
        var copy = self
        copy.inputSize = await dimensions(of: input, ffprobe: ffprobe)
        copy.outputSize = await dimensions(of: output, ffprobe: ffprobe)
        return copy
    }

    private func dimensions(of file: URL, ffprobe: URL?) async -> Dimensions? {
        if mode.expectsImages, let size = ComparisonImagePipeline.pixelSize(at: file) {
            return Dimensions(width: size.width, height: size.height)
        }
        guard let ffprobe, !Task.isCancelled else { return nil }
        let runner = ProcessRunner()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            runner.cancel()
        }
        defer { timeout.cancel() }
        guard let size = await VideoUpscaleEstimate.workload(for: file, ffprobe: ffprobe, runner: runner) else { return nil }
        return Dimensions(width: size.width, height: size.height)
    }
}

public actor ProcessingHistoryStore {
    public static let limit = 50
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() throws -> [ProcessingHistoryEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try Data(contentsOf: fileURL)
        let entries = try JSONDecoder().decode([ProcessingHistoryEntry].self, from: data)
        guard entries.allSatisfy({ $0.input.isFileURL && $0.output.isFileURL && $0.elapsedSeconds >= 0 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Array(entries.prefix(Self.limit))
    }

    package func append(_ item: ProcessingHistoryEntry) throws {
        var entries = try load()
        entries.insert(item, at: 0)
        let data = try JSONEncoder().encode(Array(entries.prefix(Self.limit)))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try DurableFileSystem.writeAtomically(data, to: fileURL, permissions: 0o600, temporaryPrefix: ".jgv-history-")
    }

    public func clear() throws {
        if FileManager.default.fileExists(atPath: fileURL.path) { try FileManager.default.removeItem(at: fileURL) }
    }
}

/// A single background consumer keeps measurement, file I/O and history
/// failures outside the critical output commit and recovery paths.
public final class QueueHistoryWriter: Sendable {
    private let continuation: AsyncStream<ProcessingHistoryEntry>.Continuation
    private let task: Task<String?, Never>

    public init(store: ProcessingHistoryStore, ffprobe: URL?) {
        let pair = AsyncStream<ProcessingHistoryEntry>.makeStream(bufferingPolicy: .bufferingNewest(ProcessingHistoryStore.limit))
        continuation = pair.continuation
        task = Task.detached(priority: .utility) {
            var issue: String?
            for await item in pair.stream {
                do {
                    let measured = await item.measured(ffprobe: ffprobe)
                    try await store.append(measured)
                } catch {
                    issue = "未能保存最近任务历史，处理结果仍然有效。\(error.localizedDescription)"
                }
            }
            return issue
        }
    }

    public func submit(_ entry: ProcessingHistoryEntry) { continuation.yield(entry) }

    public func finish() async -> String? {
        continuation.finish()
        return await task.value
    }

    deinit { continuation.finish() }
}
