import Foundation

/// A durable description of work that had started but did not reach a normal
/// terminal state. The app updates it after every committed output so a crash
/// never turns already-finished files back into unknown work.
public struct PendingProcessingSession: Codable, Sendable, Equatable {
    public let identifier: UUID
    public let startedAt: Date
    public let mode: TaskMode
    public let options: ProcessingOptions
    public private(set) var remainingInputs: [URL]
    public private(set) var completedOutputs: [URL]
    public private(set) var workDirectories: [URL]

    public init(
        identifier: UUID = UUID(),
        startedAt: Date = Date(),
        mode: TaskMode,
        options: ProcessingOptions,
        remainingInputs: [URL],
        completedOutputs: [URL] = [],
        workDirectories: [URL] = []
    ) {
        self.identifier = identifier
        self.startedAt = startedAt
        self.mode = mode
        self.options = options
        self.remainingInputs = remainingInputs
        self.completedOutputs = completedOutputs
        self.workDirectories = workDirectories
    }

    public mutating func registerWorkDirectory(_ directory: URL) {
        let normalized = directory.standardizedFileURL
        if !workDirectories.contains(where: { $0.standardizedFileURL == normalized }) {
            workDirectories.append(normalized)
        }
    }

    public mutating func markCompleted(input: URL, output: URL) {
        let normalizedInput = input.standardizedFileURL
        remainingInputs.removeAll { $0.standardizedFileURL == normalizedInput }
        let normalizedOutput = output.standardizedFileURL
        if !completedOutputs.contains(where: { $0.standardizedFileURL == normalizedOutput }) {
            completedOutputs.append(normalizedOutput)
        }
    }
}

public final class ProcessingSessionStore: @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL = ProcessingSessionStore.defaultFileURL()) {
        self.fileURL = fileURL
    }

    public func load() throws -> PendingProcessingSession? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return try JSONDecoder().decode(
            PendingProcessingSession.self,
            from: Data(contentsOf: fileURL)
        )
    }

    public func save(_ session: PendingProcessingSession) throws {
        lock.lock()
        defer { lock.unlock() }
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(session).write(to: fileURL, options: [.atomic])
    }

    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Removes only the exact hidden work directories recorded by this
    /// session, and only when they are children of one of its output folders.
    /// This prevents a corrupt recovery file from widening deletion scope.
    public func cleanupWorkDirectories(for session: PendingProcessingSession) {
        let allowedParents = Set(session.remainingInputs.map {
            (session.options.outputDirectory ?? $0.deletingLastPathComponent()
                .appendingPathComponent("JiGuang Vision Output", isDirectory: true)).standardizedFileURL.path
        } + session.completedOutputs.map { $0.deletingLastPathComponent().standardizedFileURL.path })

        for directory in session.workDirectories {
            let normalized = directory.standardizedFileURL
            let name = normalized.lastPathComponent
            let isKnownKind = name.hasPrefix(".jgv-image-") || name.hasPrefix(".jgv-video-") ||
                name.hasPrefix(".slv-image-") || name.hasPrefix(".slv-video-")
            guard isKnownKind,
                  allowedParents.contains(normalized.deletingLastPathComponent().path) else { continue }
            try? FileManager.default.removeItem(at: normalized)
        }
    }

    public static func defaultFileURL() -> URL {
        let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let newURL = applicationSupport
            .appendingPathComponent("JiGuang Vision Mac", isDirectory: true)
            .appendingPathComponent("recovery", isDirectory: true)
            .appendingPathComponent("pending-session.json")
        if FileManager.default.fileExists(atPath: newURL.path) { return newURL }
        let legacyURL = applicationSupport
            .appendingPathComponent("SnowLeopard Vision Mac", isDirectory: true)
            .appendingPathComponent("recovery", isDirectory: true)
            .appendingPathComponent("pending-session.json")
        return FileManager.default.fileExists(atPath: legacyURL.path) ? legacyURL : newURL
    }
}

/// Commits a fully validated file using a same-volume rename. The staged file
/// stays hidden until complete, and an output created concurrently is never
/// overwritten or deleted; a numbered destination is selected instead.
public enum AtomicOutputCommitter {
    public static func commit(stagedOutput: URL, preferredDestination: URL) throws -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: stagedOutput.path) else {
            throw ProcessorError.invalidMedia("暂存输出不存在，无法提交")
        }

        let handle = try FileHandle(forUpdating: stagedOutput)
        try handle.synchronize()
        try handle.close()

        let directory = preferredDestination.deletingLastPathComponent()
        let baseName = preferredDestination.deletingPathExtension().lastPathComponent
        let extensionName = preferredDestination.pathExtension
        for attempt in 1...100_000 {
            let destination = attempt == 1
                ? preferredDestination
                : directory.appendingPathComponent("\(baseName)-\(attempt)")
                    .appendingPathExtension(extensionName)
            do {
                try manager.moveItem(at: stagedOutput, to: destination)
                return destination
            } catch {
                if manager.fileExists(atPath: destination.path) { continue }
                throw error
            }
        }
        throw ProcessorError.invalidMedia("输出目录中的同名文件过多，无法选择安全文件名")
    }
}
