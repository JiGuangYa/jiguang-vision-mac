import Foundation

/// A durable description of work that had started but did not reach a normal
/// terminal state. The app updates it after every committed output so a crash
/// never turns already-finished files back into unknown work.
public struct PendingProcessingSession: Codable, Sendable, Equatable {
    public let identifier: UUID
    public let startedAt: Date
    public let mode: TaskMode
    public let options: ProcessingOptions
    private var pendingInputs: [URL]
    private var completedInputPaths: Set<String>
    public private(set) var completedOutputs: [URL]
    private var completedOutputPaths: Set<String>
    public private(set) var workDirectories: [URL]
    private var workDirectoryPaths: Set<String>

    public var remainingInputs: [URL] {
        guard !completedInputPaths.isEmpty else { return pendingInputs }
        return pendingInputs.filter { !completedInputPaths.contains($0.standardizedFileURL.path) }
    }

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
        pendingInputs = remainingInputs
        completedInputPaths = []
        self.completedOutputs = completedOutputs
        completedOutputPaths = Set(completedOutputs.map { $0.standardizedFileURL.path })
        self.workDirectories = workDirectories
        workDirectoryPaths = Set(workDirectories.map { $0.standardizedFileURL.path })
    }

    public mutating func registerWorkDirectory(_ directory: URL) {
        let normalized = directory.standardizedFileURL
        if workDirectoryPaths.insert(normalized.path).inserted {
            workDirectories.append(normalized)
        }
    }

    public mutating func markCompleted(input: URL, output: URL) {
        completedInputPaths.insert(input.standardizedFileURL.path)
        let normalizedOutput = output.standardizedFileURL
        if completedOutputPaths.insert(normalizedOutput.path).inserted {
            completedOutputs.append(normalizedOutput)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case identifier
        case startedAt
        case mode
        case options
        case remainingInputs
        case completedOutputs
        case workDirectories
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try container.decode(UUID.self, forKey: .identifier)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        mode = try container.decode(TaskMode.self, forKey: .mode)
        options = try container.decode(ProcessingOptions.self, forKey: .options)
        pendingInputs = try container.decode([URL].self, forKey: .remainingInputs)
        completedInputPaths = []
        completedOutputs = try container.decode([URL].self, forKey: .completedOutputs)
        completedOutputPaths = Set(completedOutputs.map { $0.standardizedFileURL.path })
        workDirectories = try container.decode([URL].self, forKey: .workDirectories)
        workDirectoryPaths = Set(workDirectories.map { $0.standardizedFileURL.path })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(identifier, forKey: .identifier)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(mode, forKey: .mode)
        try container.encode(options, forKey: .options)
        try container.encode(remainingInputs, forKey: .remainingInputs)
        try container.encode(completedOutputs, forKey: .completedOutputs)
        try container.encode(workDirectories, forKey: .workDirectories)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identifier == rhs.identifier
            && lhs.startedAt == rhs.startedAt
            && lhs.mode == rhs.mode
            && lhs.options == rhs.options
            && lhs.remainingInputs == rhs.remainingInputs
            && lhs.completedOutputs == rhs.completedOutputs
            && lhs.workDirectories == rhs.workDirectories
    }
}

public enum ProcessingSessionChange: Sendable, Equatable {
    case completed(input: URL, output: URL)
    case workDirectory(URL)
}

private struct ProcessingSessionJournalEntry: Codable {
    enum Kind: String, Codable {
        case completed
        case workDirectory
    }

    let sessionIdentifier: UUID
    let kind: Kind
    let input: URL?
    let output: URL?
    let directory: URL?

    init(sessionIdentifier: UUID, change: ProcessingSessionChange) {
        self.sessionIdentifier = sessionIdentifier
        switch change {
        case .completed(let input, let output):
            kind = .completed
            self.input = input.standardizedFileURL
            self.output = output.standardizedFileURL
            directory = nil
        case .workDirectory(let directory):
            kind = .workDirectory
            input = nil
            output = nil
            self.directory = directory.standardizedFileURL
        }
    }

    func apply(to session: inout PendingProcessingSession) {
        guard session.identifier == sessionIdentifier else { return }
        switch kind {
        case .completed:
            guard let input, let output else { return }
            session.markCompleted(input: input, output: output)
        case .workDirectory:
            guard let directory else { return }
            session.registerWorkDirectory(directory)
        }
    }
}

public enum ProcessingSessionLoadOutcome: Sendable, Equatable {
    case noSession
    case session(PendingProcessingSession)
    case corruptFilesArchived(URL)
    case corruptFilesMissing
    case corruptFilesCouldNotBeArchived(decodingError: String, archiveError: String)
    case readFailed(String)
}

public final class ProcessingSessionStore: @unchecked Sendable {
    public let fileURL: URL
    public let journalFileURL: URL
    private let lock = NSLock()

    public init(fileURL: URL = ProcessingSessionStore.defaultFileURL()) {
        self.fileURL = fileURL
        journalFileURL = fileURL.appendingPathExtension("journal")
    }

    public func load() throws -> PendingProcessingSession? {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        var session = try JSONDecoder().decode(
            PendingProcessingSession.self,
            from: Data(contentsOf: fileURL)
        )
        guard FileManager.default.fileExists(atPath: journalFileURL.path) else { return session }
        let decoder = JSONDecoder()
        let journalData = try Data(contentsOf: journalFileURL, options: [.mappedIfSafe])
        let lines = journalData.split(separator: 0x0A, omittingEmptySubsequences: false)
        let endsWithNewline = journalData.last == 0x0A
        for index in lines.indices {
            let line = lines[index]
            guard !line.isEmpty else { continue }
            let lineData = Data(line)
            do {
                let entry = try decoder.decode(ProcessingSessionJournalEntry.self, from: lineData)
                entry.apply(to: &session)
            } catch {
                let isUnterminatedTail = !endsWithNewline && index == lines.index(before: lines.endIndex)
                if isUnterminatedTail && !Self.isSyntacticallyCompleteJSON(lineData) { break }
                throw error
            }
        }
        return session
    }

    /// Loads recovery state for app launch and distinguishes confirmed JSON
    /// corruption from transient file-system failures. Only decode-corrupt
    /// records are quarantined; unreadable files remain in place for retry.
    public func loadForLaunch(quarantineDate: Date = Date()) -> ProcessingSessionLoadOutcome {
        do {
            guard let session = try load() else { return .noSession }
            return .session(session)
        } catch let decodingError as DecodingError {
            do {
                guard let archive = try quarantineCorruptFiles(at: quarantineDate) else {
                    return .corruptFilesMissing
                }
                return .corruptFilesArchived(archive)
            } catch {
                return .corruptFilesCouldNotBeArchived(
                    decodingError: decodingError.localizedDescription,
                    archiveError: error.localizedDescription
                )
            }
        } catch {
            return .readFailed(error.localizedDescription)
        }
    }

    /// Moves a confirmed decode-corrupt baseline and its journal into a unique
    /// sibling archive. Callers must only invoke this after `load()` throws a
    /// `DecodingError`; transient read or permission failures should leave the
    /// original recovery files untouched for a later retry.
    ///
    /// The move is transactional on a best-effort basis: if either file cannot
    /// be archived, every already-moved file is returned to its original path
    /// before the error is rethrown.
    public func quarantineCorruptFiles(at date: Date = Date()) throws -> URL? {
        lock.lock()
        defer { lock.unlock() }

        let manager = FileManager.default
        let sources = [fileURL, journalFileURL].filter {
            manager.fileExists(atPath: $0.path)
        }
        guard !sources.isEmpty else { return nil }

        let parent = fileURL.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let timestamp = max(0, Int64(date.timeIntervalSince1970.rounded(.down)))
        let archive = parent.appendingPathComponent(
            "corrupt-recovery-\(timestamp)-\(UUID().uuidString)",
            isDirectory: true
        )
        try manager.createDirectory(at: archive, withIntermediateDirectories: false)

        var moved: [(source: URL, destination: URL)] = []
        do {
            for source in sources {
                let destination = archive.appendingPathComponent(source.lastPathComponent)
                try manager.moveItem(at: source, to: destination)
                moved.append((source, destination))
            }
            return archive
        } catch {
            for item in moved.reversed()
            where !manager.fileExists(atPath: item.source.path)
                && manager.fileExists(atPath: item.destination.path) {
                try? manager.moveItem(at: item.destination, to: item.source)
            }
            if (try? manager.contentsOfDirectory(atPath: archive.path).isEmpty) == true {
                try? manager.removeItem(at: archive)
            }
            throw error
        }
    }

    public func save(_ session: PendingProcessingSession) throws {
        lock.lock()
        defer { lock.unlock() }
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(session).write(to: fileURL, options: [.atomic])
        try? FileManager.default.removeItem(at: journalFileURL)
    }

    /// Appends durable, newline-delimited changes instead of rewriting the
    /// complete session after every file. Before appending, a decode-invalid
    /// unterminated tail left by an interrupted write is removed; a complete
    /// valid tail is preserved and terminated. Recovery therefore only needs
    /// to tolerate the final unfinished line, while malformed complete lines
    /// remain visible as corruption instead of silently losing state.
    public func append(_ changes: [ProcessingSessionChange], to sessionIdentifier: UUID) throws {
        guard !changes.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for change in changes {
            data.append(try encoder.encode(ProcessingSessionJournalEntry(
                sessionIdentifier: sessionIdentifier,
                change: change
            )))
            data.append(0x0A)
        }

        if !FileManager.default.fileExists(atPath: journalFileURL.path) {
            guard FileManager.default.createFile(atPath: journalFileURL.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forUpdating: journalFileURL)
        defer { try? handle.close() }
        let endOffset = try handle.seekToEnd()
        if endOffset > 0 {
            try handle.seek(toOffset: endOffset - 1)
            let lastByte = try handle.read(upToCount: 1)?.first
            try handle.seekToEnd()
            if lastByte != 0x0A {
                let existing = try Data(contentsOf: journalFileURL, options: [.mappedIfSafe])
                let tailStart = existing.lastIndex(of: 0x0A).map {
                    existing.index(after: $0)
                } ?? existing.startIndex
                let tail = Data(existing[tailStart...])
                do {
                    _ = try JSONDecoder().decode(ProcessingSessionJournalEntry.self, from: tail)
                    try handle.write(contentsOf: Data([0x0A]))
                } catch {
                    if Self.isSyntacticallyCompleteJSON(tail) { throw error }
                    let validPrefixBytes = existing.distance(from: existing.startIndex, to: tailStart)
                    try handle.truncate(atOffset: UInt64(validPrefixBytes))
                    try handle.seekToEnd()
                }
            }
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    private static func isSyntacticallyCompleteJSON(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil
    }

    public func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        // The baseline is the active-session marker. If it cannot be removed,
        // retain the journal as well so a failed clear never degrades a
        // recoverable session into a silently older baseline.
        if manager.fileExists(atPath: fileURL.path) {
            try manager.removeItem(at: fileURL)
        }
        if manager.fileExists(atPath: journalFileURL.path) {
            try manager.removeItem(at: journalFileURL)
        }
    }

    /// Removes only the exact hidden work directories recorded by this
    /// session, and only when they are children of one of its output folders.
    /// This prevents a corrupt recovery file from widening deletion scope.
    @discardableResult
    public func cleanupWorkDirectories(for session: PendingProcessingSession) -> [URL] {
        let allowedParents = Set(session.remainingInputs.map {
            (session.options.outputDirectory ?? $0.deletingLastPathComponent()
                .appendingPathComponent("JiGuang Vision Output", isDirectory: true)).standardizedFileURL.path
        } + session.completedOutputs.map { $0.deletingLastPathComponent().standardizedFileURL.path })

        let manager = FileManager.default
        var failures: [URL] = []
        for directory in session.workDirectories {
            let normalized = directory.standardizedFileURL
            let name = normalized.lastPathComponent
            let isKnownKind = name.hasPrefix(".jgv-image-") || name.hasPrefix(".jgv-video-") ||
                name.hasPrefix(".slv-image-") || name.hasPrefix(".slv-video-")
            guard isKnownKind,
                  allowedParents.contains(normalized.deletingLastPathComponent().path) else { continue }
            guard manager.fileExists(atPath: normalized.path) else { continue }
            do {
                try manager.removeItem(at: normalized)
            } catch {
                failures.append(normalized)
            }
        }
        return failures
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
