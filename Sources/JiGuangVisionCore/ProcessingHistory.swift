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

    package init(input: URL, output: URL, elapsed: TimeInterval, grouped: Bool, session: PendingProcessingSession,
                 executed: QueueRecipe? = nil) {
        id = UUID()
        self.input = input
        self.output = output
        completedAt = Date()
        elapsedSeconds = elapsed
        self.grouped = grouped
        let recipe = executed ?? session.presetLocks.recipe(for: input, mode: session.mode, options: session.options)
        mode = recipe.mode
        presetName = session.presetLocks[input]?.name
        var snapshot = recipe.options.scopedToQueueInputs([input])
        snapshot.resolvedCurrentModel = nil
        snapshot.resumeVideoSegments = false
        snapshot.outputDirectory = nil
        snapshot.outputNaming.folderRoots = []
        if mode.expectsImages { snapshot.videoRangeSelections = [] }
        else {
            snapshot.imageProtectionSelections = []
            if let position = session.nextVideoRange(for: input) {
                snapshot.setVideoRange(position.range, for: input)
            }
        }
        options = snapshot
    }

    var isValid: Bool {
        input.isFileURL && output.isFileURL && elapsedSeconds.isFinite && elapsedSeconds >= 0
            && [inputSize, outputSize].compactMap { $0 }.allSatisfy { $0.width > 0 && $0.height > 0 }
            && options.imageProtectionSelections.allSatisfy { $0.input.standardizedFileURL == input.standardizedFileURL }
            && options.videoRangeSelections.allSatisfy { $0.input.standardizedFileURL == input.standardizedFileURL }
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
                result.imageProtectionSelections += options.imageProtectionSelections.filter {
                    $0.input.standardizedFileURL == input.standardizedFileURL
                }
            } else {
                result.videoRangeSelections.removeAll { $0.input.standardizedFileURL == input.standardizedFileURL }
                result.setVideoRange(options.videoRange(for: input), for: input)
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
        guard !Task.isCancelled, (try? ProcessingSessionStore.readableRegularFileExists(at: file)) == true else { return nil }
        if mode.expectsImages, let size = ComparisonImagePipeline.pixelSize(at: file) {
            return Dimensions(width: size.width, height: size.height)
        }
        guard let ffprobe, !Task.isCancelled else { return nil }
        let runner = ProcessRunner()
        // Dimension probing needs neither a valid frame count nor duration.
        // V:0 excludes cover art. Use displayed dimensions for rotated clips.
        return await withTaskGroup(of: Dimensions?.self) { group in
            group.addTask {
                guard let text = try? await runner.run(executable: ffprobe, arguments: [
                    "-v", "error", "-protocol_whitelist", "file,pipe", "-select_streams", "V:0",
                    "-show_entries", "stream=width,height:stream_side_data=rotation", "-of", "json", file.path
                ], maximumCapturedOutputBytes: 64 * 1024, separatesStandardError: true),
                      let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let stream = (json["streams"] as? [[String: Any]])?.first,
                      let w = stream["width"] as? Int, w > 0, let h = stream["height"] as? Int, h > 0
                else { return nil }
                let sideData = stream["side_data_list"] as? [[String: Any]] ?? []
                let rotation = sideData.compactMap { $0["rotation"] as? Int }.first ?? 0
                return abs(rotation % 180) == 90 ? Dimensions(width: h, height: w) : Dimensions(width: w, height: h)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                return nil
            }
            let result = await group.next()
            group.cancelAll()
            return result ?? nil
        }
    }
}

public actor ProcessingHistoryStore {
    public static let limit = 50
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    public func load() throws -> [ProcessingHistoryEntry] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let data = try QueueLocalFile.read(fileURL, limit: Self.maximumBytes)
        let entries = try JSONDecoder().decode([ProcessingHistoryEntry].self, from: data)
        guard entries.allSatisfy(\.isValid), Set(entries.map(\.id)).count == entries.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return Array(entries.prefix(Self.limit))
    }

    package func append(_ item: ProcessingHistoryEntry) throws {
        var entries = try load()
        guard !entries.contains(where: { $0.id == item.id }) else { return }
        entries.insert(item, at: 0)
        try write(entries)
    }

    /// Replaying the same completion from a baseline and journal, or after
    /// another crash, must not duplicate or reorder a recorded result.
    public func recover(_ pending: [ProcessingHistoryEntry], ffprobe: URL?) async throws {
        let existing = Set(try load().map(\.id))
        var recovered: [ProcessingHistoryEntry] = []
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        for item in pending.suffix(Self.limit).reversed() where item.isValid && !existing.contains(item.id) {
            recovered.append(await item.measured(ffprobe: .now < deadline ? ffprobe : nil))
        }
        guard !recovered.isEmpty else { return }
        var entries = try load()
        var ids = Set(entries.map(\.id))
        entries += recovered.filter { ids.insert($0.id).inserted }
        try write(entries.sorted { $0.completedAt > $1.completedAt })
    }

    private static let maximumBytes = 16 * 1024 * 1024

    private func write(_ entries: [ProcessingHistoryEntry]) throws {
        let data = try JSONEncoder().encode(Array(entries.prefix(Self.limit)))
        guard data.count <= Self.maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try DurableFileSystem.writeAtomically(data, to: fileURL, permissions: 0o600, temporaryPrefix: ".jgv-history-")
    }

    public func clear(recoveryStore: ProcessingSessionStore? = nil) throws {
        try recoveryStore?.clearPendingHistory()
        // Never recursively remove a directory substituted for the file.
        if unlink(fileURL.path) != 0, errno != ENOENT { throw DurableFileSystem.posixError(errno) }
    }
}

/// A single background consumer keeps measurement, file I/O and history
/// failures outside the critical output commit and recovery paths.
public final class QueueHistoryWriter: Sendable {
    private let continuation: AsyncStream<ProcessingHistoryEntry>.Continuation
    private let task: Task<String?, Never>
    private let deadline = FinishDeadline()

    private final class FinishDeadline: @unchecked Sendable {
        private let lock = NSLock()
        private var until: ContinuousClock.Instant?
        func start() { lock.withLock { if until == nil { until = .now.advanced(by: .seconds(3)) } } }
        var allowsProbe: Bool { lock.withLock { until.map { .now < $0 } ?? true } }
    }

    public init(store: ProcessingHistoryStore, ffprobe: URL?) {
        let pair = AsyncStream<ProcessingHistoryEntry>.makeStream(bufferingPolicy: .bufferingNewest(ProcessingHistoryStore.limit))
        continuation = pair.continuation
        task = Task.detached(priority: .utility) { [deadline] in
            var issue: String?
            for await item in pair.stream {
                do {
                    let measured = await item.measured(ffprobe: deadline.allowsProbe ? ffprobe : nil)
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
        deadline.start()
        continuation.finish()
        return await task.value
    }

    deinit { continuation.finish() }
}
