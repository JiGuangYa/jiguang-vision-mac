import Darwin
import Foundation

/// A durable description of work that had started but did not reach a normal
/// terminal state. The app updates it after every committed output so a crash
/// never turns already-finished files back into unknown work.
public struct PendingProcessingSession: Codable, Sendable, Equatable {
    public let identifier: UUID
    public let startedAt: Date
    public let mode: TaskMode
    public let options: ProcessingOptions
    public private(set) var presetLocks: QueuePresetLocks
    public private(set) var retryPlan: FailedRetryPlan?
    public private(set) var queueRevision: UInt64
    /// Completions replayed from disk before the background history writer
    /// was guaranteed to finish. Only the most recent window is recoverable.
    public private(set) var pendingHistory: [ProcessingHistoryEntry] = []
    private var pendingInputs: [URL]
    private var completedInputPaths: Set<String>
    public private(set) var completedOutputs: [URL]
    private var completedOutputPaths: Set<String>
    public private(set) var publishedVideoRanges: [PublishedVideoRange]
    private(set) var videoIntent: VideoPublicationIntent?
    public private(set) var workDirectories: [URL]
    private var workDirectoryPaths: Set<String>

    public var remainingInputs: [URL] {
        guard !completedInputPaths.isEmpty else { return pendingInputs }
        return pendingInputs.filter { !completedInputPaths.contains($0.standardizedFileURL.path) }
    }

    /// Queue edits are deliberately applied to the recovery snapshot as soon
    /// as they are accepted. This keeps an append, reorder, or removal safe if
    /// the process is terminated before the next media checkpoint.
    @discardableResult
    public mutating func appendPendingInputs(_ inputs: [URL]) -> [URL] {
        var known = Set(pendingInputs.map { $0.standardizedFileURL.path })
        known.formUnion(publishedVideoRanges.map(\.input.standardizedFileURL.path))
        // A resumed retry displays just its remaining work. Its deferred
        // inputs still belong to the original queue and must not join twice.
        if let retryPlan, !retryPlan.coversQueue {
            known.formUnion(retryPlan.remainingQueue(after: []).files.map { $0.standardizedFileURL.path })
        }
        let additions = inputs.compactMap { input -> URL? in
            let normalized = input.standardizedFileURL
            guard known.insert(normalized.path).inserted else { return nil }
            return normalized
        }
        pendingInputs.append(contentsOf: additions)
        return additions
    }

    @discardableResult
    public mutating func removePendingInput(_ input: URL) -> Bool {
        let path = input.standardizedFileURL.path
        guard let index = pendingInputs.firstIndex(where: { $0.standardizedFileURL.path == path }) else { return false }
        pendingInputs.remove(at: index)
        presetLocks.assign(nil, to: [input])
        return true
    }

    @discardableResult
    public mutating func reorderPendingInputs(_ inputs: [URL]) -> Bool {
        let current = remainingInputs
        let currentPaths = current.map { $0.standardizedFileURL.path }
        let proposed = inputs.map { $0.standardizedFileURL }
        guard proposed.count == current.count,
              Set(proposed.map(\.path)) == Set(currentPaths) else { return false }
        // Keep completed inputs in the private backing list for deduplication
        // and journal replay. Only the remaining portion changes order.
        var iterator = proposed.makeIterator()
        pendingInputs = pendingInputs.map { input in
            completedInputPaths.contains(input.standardizedFileURL.path)
                ? input
                : iterator.next()!
        }
        return true
    }

    /// A prepared takeover is only safe while the original task contract and
    /// exact remaining queue are unchanged. Reusing the same recovery identity
    /// with different settings or inputs would mix old outputs into a new job.
    public func matchesPreparedResume(
        mode: TaskMode,
        options: ProcessingOptions,
        remainingInputs inputs: [URL],
        presetLocks: QueuePresetLocks = QueuePresetLocks()
    ) -> Bool {
        guard self.mode == mode, self.options == options, self.presetLocks == presetLocks else { return false }
        let remaining = remainingInputs
        guard remaining.count == inputs.count else { return false }
        return zip(remaining, inputs).allSatisfy { $0.standardizedFileURL.path == $1.standardizedFileURL.path }
    }

    public init(
        identifier: UUID = UUID(),
        startedAt: Date = Date(),
        mode: TaskMode,
        options: ProcessingOptions,
        remainingInputs: [URL],
        completedOutputs: [URL] = [],
        publishedVideoRanges: [PublishedVideoRange] = [],
        workDirectories: [URL] = [],
        presetLocks: QueuePresetLocks = QueuePresetLocks(),
        retryPlan: FailedRetryPlan? = nil,
        queueRevision: UInt64 = 0
    ) {
        self.identifier = identifier
        self.startedAt = startedAt
        self.mode = mode
        self.options = options
        self.presetLocks = presetLocks.keeping(remainingInputs)
        self.retryPlan = retryPlan
        self.queueRevision = queueRevision
        pendingInputs = remainingInputs
        completedInputPaths = []
        self.completedOutputs = completedOutputs
        self.publishedVideoRanges = publishedVideoRanges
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
        let normalizedOutput = output.standardizedFileURL
        let intent = videoIntent.flatMap {
            $0.input == input.standardizedFileURL && $0.output == normalizedOutput ? $0 : nil
        }
        let isNew = completedOutputPaths.insert(normalizedOutput.path).inserted
        if isNew { completedOutputs.append(normalizedOutput) }
        if let intent {
            rememberHistory(intent.history)
            videoIntent = nil
        }
        // The exclusive output rename serializes ranges in selection order.
        // An already folded journal line must not advance the cursor twice.
        if let position = nextVideoRange(for: input) {
            guard isNew, !publishedVideoRanges.contains(where: { $0.output == normalizedOutput }) else { return }
            publishedVideoRanges.append(.init(input: input.standardizedFileURL, output: normalizedOutput,
                                              position: position, job: intent?.job))
            if !position.isLast { return }
        }
        completedInputPaths.insert(input.standardizedFileURL.path)
        if !presetLocks.isEmpty { presetLocks.assign(nil, to: [input]) }
    }

    mutating func prepareVideoPublication(_ intent: VideoPublicationIntent) {
        guard !mode.expectsImages, intent.input.isFileURL, intent.output.isFileURL,
              intent.history.map({ $0.input.standardizedFileURL == intent.input &&
                  $0.output.standardizedFileURL == intent.output && $0.isValid }) ?? true else { return }
        if completedOutputPaths.contains(intent.output.path) {
            rememberHistory(intent.history)
            return
        }
        guard publishedRanges(for: intent.input).count == intent.index,
              remainingInputs.contains(where: { $0.standardizedFileURL == intent.input }) else { return }
        videoIntent = intent
    }

    fileprivate mutating func recoverVideoPublication() throws {
        guard let intent = videoIntent, try intent.matchesPublishedFile() else { return }
        markCompleted(input: intent.input, output: intent.output)
    }

    fileprivate mutating func rememberHistory(_ history: ProcessingHistoryEntry?) {
        guard let history, completedOutputPaths.contains(history.output.standardizedFileURL.path),
              !pendingHistory.contains(where: { $0.id == history.id }) else { return }
        pendingHistory.append(history)
        if pendingHistory.count > ProcessingHistoryStore.limit { pendingHistory.removeFirst() }
    }

    fileprivate mutating func clearPendingHistory() { pendingHistory.removeAll() }

    /// A single journal line describes a multi-row edit. A later full
    /// snapshot carries its revision so replay cannot resurrect a removed,
    /// completed or filtered-out input (or its old lock).
    mutating func apply(_ edit: QueueEdit, revision: UInt64) {
        guard revision > queueRevision else { return }
        switch edit {
        case .append(let inputs):
            appendPendingInputs(inputs)
        case .order(let inputs):
            reorderPendingInputs(inputs)
        case .remove(let inputs):
            let paths = Set(inputs.map { $0.standardizedFileURL.path })
            pendingInputs.removeAll { paths.contains($0.standardizedFileURL.path) }
            presetLocks.assign(nil, to: inputs)
        case .assign(let preset, let inputs):
            presetLocks.assign(preset, to: inputs)
        }
        retryPlan?.apply(edit)
        queueRevision = revision
    }

    private enum CodingKeys: String, CodingKey {
        case identifier
        case startedAt
        case mode
        case options
        case presetLocks, retryPlan, queueRevision, pendingHistory
        case remainingInputs
        case completedOutputs, publishedVideoRanges, videoIntent
        case workDirectories
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identifier = try container.decode(UUID.self, forKey: .identifier)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        mode = try container.decode(TaskMode.self, forKey: .mode)
        options = try container.decode(ProcessingOptions.self, forKey: .options)
        pendingInputs = try container.decode([URL].self, forKey: .remainingInputs)
        presetLocks = try container.decodeIfPresent(QueuePresetLocks.self, forKey: .presetLocks)?.keeping(pendingInputs) ?? QueuePresetLocks()
        retryPlan = try container.decodeIfPresent(FailedRetryPlan.self, forKey: .retryPlan)
        queueRevision = try container.decodeIfPresent(UInt64.self, forKey: .queueRevision) ?? 0
        completedInputPaths = []
        completedOutputs = try container.decode([URL].self, forKey: .completedOutputs)
        publishedVideoRanges = try container.decodeIfPresent([PublishedVideoRange].self, forKey: .publishedVideoRanges) ?? []
        var seenOutputs = Set<URL>()
        var offsets = [URL: Int]()
        for item in publishedVideoRanges {
            let ranges = options.videoRanges(for: item.input)
            let index = offsets[item.input.standardizedFileURL, default: 0]
            guard !mode.expectsImages, item.input.isFileURL, item.output.isFileURL,
                  ranges.count > 1, index < ranges.count,
                  item.position == VideoRangePosition(range: ranges[index], index: index, count: ranges.count),
                  seenOutputs.insert(item.output.standardizedFileURL).inserted else {
                throw DecodingError.dataCorruptedError(forKey: .publishedVideoRanges, in: container,
                                                       debugDescription: "已完成区间的顺序或来源不符")
            }
            offsets[item.input.standardizedFileURL] = index + 1
        }
        let outputPaths = Set(completedOutputs.map { $0.standardizedFileURL.path })
        completedOutputPaths = outputPaths
        let history = try container.decodeIfPresent([ProcessingHistoryEntry].self, forKey: .pendingHistory) ?? []
        pendingHistory = history.suffix(ProcessingHistoryStore.limit).filter {
            outputPaths.contains($0.output.standardizedFileURL.path) && $0.isValid
        }
        workDirectories = try container.decode([URL].self, forKey: .workDirectories)
        workDirectoryPaths = Set(workDirectories.map { $0.standardizedFileURL.path })
        if let intent = try container.decodeIfPresent(VideoPublicationIntent.self, forKey: .videoIntent) {
            prepareVideoPublication(intent)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(identifier, forKey: .identifier)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(mode, forKey: .mode)
        try container.encode(options, forKey: .options)
        if !presetLocks.isEmpty { try container.encode(presetLocks, forKey: .presetLocks) }
        try container.encodeIfPresent(retryPlan, forKey: .retryPlan)
        if queueRevision != 0 { try container.encode(queueRevision, forKey: .queueRevision) }
        if !pendingHistory.isEmpty { try container.encode(pendingHistory, forKey: .pendingHistory) }
        try container.encode(remainingInputs, forKey: .remainingInputs)
        try container.encode(completedOutputs, forKey: .completedOutputs)
        if !publishedVideoRanges.isEmpty { try container.encode(publishedVideoRanges, forKey: .publishedVideoRanges) }
        try container.encodeIfPresent(videoIntent, forKey: .videoIntent)
        try container.encode(workDirectories, forKey: .workDirectories)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identifier == rhs.identifier
            && lhs.startedAt == rhs.startedAt
            && lhs.mode == rhs.mode
            && lhs.options == rhs.options
            && lhs.presetLocks == rhs.presetLocks
            && lhs.retryPlan == rhs.retryPlan
            && lhs.queueRevision == rhs.queueRevision
            && lhs.remainingInputs == rhs.remainingInputs
            && lhs.completedOutputs == rhs.completedOutputs
            && lhs.publishedVideoRanges == rhs.publishedVideoRanges
            && lhs.workDirectories == rhs.workDirectories
    }
}

public enum ProcessingSessionChange: Sendable, Equatable {
    case completed(input: URL, output: URL)
    case workDirectory(URL)
    case appendedInputs([URL])
    case reorderedInputs([URL])
    case removedInput(URL)
}

enum QueueEdit: Codable {
    case append([URL])
    case order([URL])
    case remove([URL])
    case assign(ProcessingPreset?, [URL])
}

private struct ProcessingSessionJournalEntry: Codable {
    enum Kind: String, Codable {
        case completed
        case workDirectory
        case appendedInputs
        case reorderedInputs
        case removedInput
        case queueEdit
        case videoPublication
    }

    let sessionIdentifier: UUID
    let kind: Kind
    let input: URL?
    let output: URL?
    let directory: URL?
    let inputs: [URL]?

    var edit: QueueEdit?
    var revision: UInt64?
    var history: ProcessingHistoryEntry?
    var videoIntent: VideoPublicationIntent?

    init(sessionIdentifier: UUID, videoIntent: VideoPublicationIntent) {
        self.sessionIdentifier = sessionIdentifier
        kind = .videoPublication
        self.videoIntent = videoIntent
        input = nil
        output = nil
        directory = nil
        inputs = nil
    }

    init(sessionIdentifier: UUID, edit: QueueEdit, revision: UInt64) {
        self.sessionIdentifier = sessionIdentifier
        kind = .queueEdit
        input = nil
        output = nil
        directory = nil
        inputs = nil
        self.edit = edit
        self.revision = revision
    }

    init(sessionIdentifier: UUID, change: ProcessingSessionChange) {
        self.sessionIdentifier = sessionIdentifier
        switch change {
        case .completed(let input, let output):
            kind = .completed
            self.input = input.standardizedFileURL
            self.output = output.standardizedFileURL
            directory = nil
            inputs = nil
        case .workDirectory(let directory):
            kind = .workDirectory
            input = nil
            output = nil
            self.directory = directory.standardizedFileURL
            inputs = nil
        case .appendedInputs(let inputs):
            kind = .appendedInputs
            input = nil
            output = nil
            directory = nil
            self.inputs = inputs.map(\.standardizedFileURL)
        case .reorderedInputs(let inputs):
            kind = .reorderedInputs
            input = nil
            output = nil
            directory = nil
            self.inputs = inputs.map(\.standardizedFileURL)
        case .removedInput(let input):
            kind = .removedInput
            self.input = input.standardizedFileURL
            output = nil
            directory = nil
            inputs = nil
        }
    }

    func apply(to session: inout PendingProcessingSession) {
        guard session.identifier == sessionIdentifier else { return }
        switch kind {
        case .videoPublication:
            if let videoIntent { session.prepareVideoPublication(videoIntent) }
        case .queueEdit:
            if let edit, let revision { session.apply(edit, revision: revision) }
        case .completed:
            guard let input, let output else { return }
            session.markCompleted(input: input, output: output)
            session.rememberHistory(matchingHistory)
        case .workDirectory:
            guard let directory else { return }
            session.registerWorkDirectory(directory)
        case .appendedInputs:
            if let inputs { _ = session.appendPendingInputs(inputs) }
        case .reorderedInputs:
            if let inputs { _ = session.reorderPendingInputs(inputs) }
        case .removedInput:
            if let input { _ = session.removePendingInput(input) }
        }
    }

    var matchingHistory: ProcessingHistoryEntry? {
        guard let history, history.isValid, history.input.standardizedFileURL == input,
              history.output.standardizedFileURL == output else { return nil }
        return history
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

public enum ProcessingSessionStoreError: LocalizedError, Equatable {
    case ownershipConflict(expected: UUID, actual: UUID)
    case queueChanged
    case unmountedVolumes([String])
    case transactionRecoveryFailed(String)
    case advisoryLockFailed(String)

    public var errorDescription: String? {
        switch self {
        case .queueChanged:
            return "磁盘上的队列、配方或完成状态已变化，请重新打开应用读取最新记录"
        case .ownershipConflict(let expected, let actual):
            return "恢复记录已由其他任务更新（期望 \(expected.uuidString)，实际 \(actual.uuidString)）"
        case .unmountedVolumes(let paths):
            return "恢复记录使用的外置磁盘尚未挂载，已保留全部记录：\n" + paths.joined(separator: "\n")
        case .transactionRecoveryFailed(let detail):
            return "无法恢复中断的恢复记录清理事务：\(detail)"
        case .advisoryLockFailed(let detail):
            return "无法锁定恢复记录：\(detail)"
        }
    }
}

/// A non-blocking advisory lease held for the lifetime of the GUI process.
/// Both application initialization and recovery-store access share this exact
/// object, eliminating any dependency on SwiftUI delegate/model init order.
public final class ProcessLifetimeLease: @unchecked Sendable {
    public let fileURL: URL
    public let acquisitionError: String?
    private let fileLock: AdvisoryFileLock?

    public init(fileURL: URL) {
        self.fileURL = fileURL
        let result = Self.acquire(fileURL: fileURL)
        fileLock = result.lock
        acquisitionError = result.error
    }

    deinit {
        release()
    }

    public var isHeld: Bool {
        fileLock?.isHeld ?? false
    }

    public func release() {
        fileLock?.release()
    }

    private static func acquire(fileURL: URL) -> (lock: AdvisoryFileLock?, error: String?) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return (nil, "无法创建单实例锁目录：\(error.localizedDescription)")
        }

        do {
            return (try AdvisoryFileLock.acquire(at: fileURL, blocking: false), nil)
        } catch AdvisoryFileLock.AcquisitionError.contended {
            return (nil, "另一个实例正在使用任务恢复记录。为避免两个实例互相覆盖或清除任务，此实例将退出。")
        } catch let error as AdvisoryFileLock.AcquisitionError {
            if case .cannotOpen = error {
                return (nil, "无法打开单实例锁：\(error.systemMessage)")
            }
            return (nil, "无法获取单实例锁：\(error.systemMessage)")
        } catch {
            return (nil, "无法获取单实例锁：\(error.localizedDescription)")
        }
    }
}

public final class ProcessingSessionStore: @unchecked Sendable {
    public let fileURL: URL
    public let journalFileURL: URL
    public let lockFileURL: URL
    private let lock = NSLock()
    /// The baseline's identifier and the file it was read from. Ownership
    /// checks before each journal append then cost one fstat instead of
    /// decoding the whole baseline again. Guarded by `lock`.
    private var cachedBaseline: (file: BaselineFileIdentity, identifier: UUID)?
    private static let clearTransactionPrefix = ".jgv-recovery-clear-"
    private static let clearPreparingPrefix = ".jgv-recovery-clear-preparing-"
    private static let clearCommittedPrefix = ".jgv-recovery-clear-committed-"
    private static let legacyClearCommitMarkerName = ".committed"

    public init(fileURL: URL = ProcessingSessionStore.defaultFileURL()) {
        self.fileURL = fileURL
        journalFileURL = fileURL.appendingPathExtension("journal")
        lockFileURL = fileURL.appendingPathExtension("lock")
    }

    public func load() throws -> PendingProcessingSession? {
        try withExclusiveAccess {
            try loadUnlocked()
        }
    }

    private func loadUnlocked() throws -> PendingProcessingSession? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        var session = try JSONDecoder().decode(
            PendingProcessingSession.self,
            from: Data(contentsOf: fileURL)
        )
        for entry in try journalEntriesUnlocked() {
            entry.apply(to: &session)
        }
        try session.recoverVideoPublication()
        return session
    }

    /// Decodes every journal line. Only a syntactically incomplete final line
    /// (the remainder of an interrupted append) is ignored; any other
    /// undecodable line throws so corruption stays visible.
    private func journalEntriesUnlocked() throws -> [ProcessingSessionJournalEntry] {
        guard FileManager.default.fileExists(atPath: journalFileURL.path) else { return [] }
        let decoder = JSONDecoder()
        let journalData = try Data(contentsOf: journalFileURL, options: [.mappedIfSafe])
        let lines = journalData.split(separator: 0x0A, omittingEmptySubsequences: false)
        let endsWithNewline = journalData.last == 0x0A
        var entries: [ProcessingSessionJournalEntry] = []
        for index in lines.indices {
            let line = lines[index]
            guard !line.isEmpty else { continue }
            let lineData = Data(line)
            do {
                let entry = try decoder.decode(ProcessingSessionJournalEntry.self, from: lineData)
                if entry.kind == .queueEdit, entry.edit == nil || entry.revision == nil {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "队列编辑记录不完整"))
                }
                if entry.kind == .videoPublication, entry.videoIntent == nil {
                    throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "视频发布记录不完整"))
                }
                entries.append(entry)
            } catch {
                let isUnterminatedTail = !endsWithNewline && index == lines.index(before: lines.endIndex)
                if isUnterminatedTail && !Self.isSyntacticallyCompleteJSON(lineData) { break }
                throw error
            }
        }
        return entries
    }

    /// Journal entries are durable acknowledgements written by workers while
    /// the app's in-memory session learns about them later, through progress
    /// events. A full snapshot taken from that view can therefore be older
    /// than the journal it replaces (and deletes). Fold the acknowledgements
    /// back in so a snapshot never retracts a committed output or a work
    /// directory that still needs cleanup.
    ///
    /// A completion only applies while its input is still pending in the
    /// snapshot: a resume takeover intentionally omits outputs that went
    /// missing and inputs that were dropped, and must not get them back.
    private static func mergingJournalEntries(
        _ entries: [ProcessingSessionJournalEntry],
        into session: PendingProcessingSession
    ) -> PendingProcessingSession {
        guard !entries.isEmpty else { return session }
        var merged = session
        var pendingPaths = Set(session.remainingInputs.map { $0.standardizedFileURL.path })
        for entry in entries where entry.sessionIdentifier == session.identifier {
            switch entry.kind {
            case .videoPublication:
                entry.apply(to: &merged)
            case .queueEdit:
                let revision = merged.queueRevision
                entry.apply(to: &merged)
                if revision != merged.queueRevision {
                    pendingPaths = Set(merged.remainingInputs.map { $0.standardizedFileURL.path })
                }
            case .completed:
                guard let input = entry.input, let output = entry.output else { continue }
                if pendingPaths.contains(input.standardizedFileURL.path) {
                    merged.markCompleted(input: input, output: output)
                }
                merged.rememberHistory(entry.matchingHistory)
            case .workDirectory:
                guard let directory = entry.directory else { continue }
                merged.registerWorkDirectory(directory)
            case .appendedInputs:
                if let inputs = entry.inputs { _ = merged.appendPendingInputs(inputs) }
            case .reorderedInputs:
                if let inputs = entry.inputs { _ = merged.reorderPendingInputs(inputs) }
            case .removedInput:
                if let input = entry.input { _ = merged.removePendingInput(input) }
            }
        }
        return merged
    }

    /// Loads recovery state for app launch and distinguishes confirmed JSON
    /// corruption from transient file-system failures. Only decode-corrupt
    /// records are quarantined; unreadable files remain in place for retry.
    public func loadForLaunch(quarantineDate: Date = Date()) -> ProcessingSessionLoadOutcome {
        do {
            return try withExclusiveAccess {
                do {
                    guard let session = try loadUnlocked() else { return .noSession }
                    return .session(session)
                } catch let decodingError as DecodingError {
                    do {
                        guard let archive = try quarantineCorruptFilesUnlocked(at: quarantineDate) else {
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
        try withExclusiveAccess {
            try quarantineCorruptFilesUnlocked(at: date)
        }
    }

    private func quarantineCorruptFilesUnlocked(at date: Date) throws -> URL? {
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
        try withExclusiveAccess {
            var snapshot = session
            if let actual = try baselineIdentifierUnlocked() {
                guard actual == session.identifier else {
                    throw ProcessingSessionStoreError.ownershipConflict(
                        expected: session.identifier,
                        actual: actual
                    )
                }
                // Best effort: a full snapshot is also the repair path for a
                // journal that can no longer be appended to, so an unreadable
                // or corrupt journal must not make the snapshot fail.
                if let entries = try? journalEntriesUnlocked() {
                    snapshot = Self.mergingJournalEntries(entries, into: session)
                }
            }
            try saveUnlocked(snapshot)
        }
    }

    private func saveUnlocked(_ session: PendingProcessingSession) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // `Data.write(options: .atomic)` renames before anything is synced, so
        // a power loss could leave the new name pointing at unwritten blocks.
        // The shared writer syncs the temporary file before the rename and
        // fully syncs the parent after it.
        try DurableFileSystem.writeAtomically(
            encoder.encode(session),
            to: fileURL,
            permissions: 0o600,
            temporaryPrefix: ".jgv-recovery-baseline-"
        )
        if FileManager.default.fileExists(atPath: journalFileURL.path) {
            guard unlink(journalFileURL.path) == 0 else { throw DurableFileSystem.posixError(errno) }
            try synchronizeDirectory(at: parent)
        }
    }

    /// Appends durable, newline-delimited changes instead of rewriting the
    /// complete session after every file. Before appending, a decode-invalid
    /// unterminated tail left by an interrupted write is removed; a complete
    /// valid tail is preserved and terminated. Recovery therefore only needs
    /// to tolerate the final unfinished line, while malformed complete lines
    /// remain visible as corruption instead of silently losing state.
    public func append(_ changes: [ProcessingSessionChange], to sessionIdentifier: UUID) throws {
        guard !changes.isEmpty else { return }
        try appendEntries(changes.map { ProcessingSessionJournalEntry(sessionIdentifier: sessionIdentifier, change: $0) },
                          to: sessionIdentifier)
    }

    func appendEdit(_ edit: QueueEdit, revision: UInt64, to id: UUID) throws {
        try appendEntries([ProcessingSessionJournalEntry(sessionIdentifier: id, edit: edit, revision: revision)], to: id)
    }

    func appendCompletion(_ change: ProcessingSessionChange, history: ProcessingHistoryEntry, to id: UUID) throws {
        var entry = ProcessingSessionJournalEntry(sessionIdentifier: id, change: change)
        entry.history = history
        try appendEntries([entry], to: id)
    }

    func appendVideoPublication(_ intent: VideoPublicationIntent, to id: UUID) throws {
        try appendEntries([ProcessingSessionJournalEntry(sessionIdentifier: id, videoIntent: intent)], to: id)
    }

    /// Explicitly clearing history must also prevent a later relaunch from
    /// importing those same journal entries again. Keep recovery itself intact.
    public func clearPendingHistory() throws {
        try withExclusiveAccess {
            guard var session = try loadUnlocked(), !session.pendingHistory.isEmpty else { return }
            session.clearPendingHistory()
            try saveUnlocked(session)
        }
    }

    private func appendEntries(_ entries: [ProcessingSessionJournalEntry], to sessionIdentifier: UUID) throws {
        try withExclusiveAccess {
            guard let actual = try baselineIdentifierUnlocked() else {
                throw CocoaError(.fileNoSuchFile)
            }
            guard actual == sessionIdentifier else {
                throw ProcessingSessionStoreError.ownershipConflict(
                    expected: sessionIdentifier,
                    actual: actual
                )
            }
            try appendUnlocked(entries)
        }
    }

    private func appendUnlocked(_ entries: [ProcessingSessionJournalEntry]) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for entry in entries {
            data.append(try encoder.encode(entry))
            data.append(0x0A)
        }

        let createdJournal = !FileManager.default.fileExists(atPath: journalFileURL.path)
        if createdJournal {
            guard FileManager.default.createFile(atPath: journalFileURL.path, contents: nil,
                                                 attributes: [.posixPermissions: 0o600]) else {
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
        let offset = try handle.offset()
        do {
            try handle.write(contentsOf: data)
            try DurableFileSystem.synchronize(
                descriptor: handle.fileDescriptor,
                path: journalFileURL.path,
                level: .full
            )
            if createdJournal { try synchronizeDirectory(at: parent) }
        } catch {
            // A failed sync can still leave a complete, readable edit. Never
            // replay that rejected revision in place of the user's next edit.
            // Published output checkpoints instead use the snapshot repair path.
            if entries.first?.kind == .queueEdit {
                try handle.truncate(atOffset: offset)
                try handle.synchronize()
            }
            throw error
        }
    }

    private static func isSyntacticallyCompleteJSON(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil
    }

    public func clear() throws {
        try withExclusiveAccess {
            try clearUnlocked()
        }
    }

    private func clearUnlocked() throws {
        let manager = FileManager.default
        let sources = [fileURL, journalFileURL].filter {
            manager.fileExists(atPath: $0.path)
        }
        guard !sources.isEmpty else { return }

        let parent = fileURL.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let identifier = UUID().uuidString
        let preparingDirectory = parent.appendingPathComponent(
            "\(Self.clearPreparingPrefix)\(identifier)",
            isDirectory: true
        )
        let committedDirectory = parent.appendingPathComponent(
            "\(Self.clearCommittedPrefix)\(identifier)",
            isDirectory: true
        )
        try manager.createDirectory(at: preparingDirectory, withIntermediateDirectories: false)
        try synchronizeDirectory(at: parent)

        do {
            for source in sources {
                let destination = preparingDirectory.appendingPathComponent(source.lastPathComponent)
                try manager.moveItem(at: source, to: destination)
            }
            // Persist both sides of the moves before publishing the committed
            // directory name. If power is lost before the rename, recovery
            // always treats this directory as preparing and restores it.
            try synchronizeDirectory(at: preparingDirectory)
            try synchronizeDirectory(at: parent)
        } catch {
            do {
                try rollbackPreparingTransactionUnlocked(preparingDirectory)
            } catch let rollbackError {
                throw ProcessingSessionStoreError.transactionRecoveryFailed(
                    "清理准备失败（\(error.localizedDescription)），回滚也失败（\(rollbackError.localizedDescription)）"
                )
            }
            throw error
        }

        do {
            try manager.moveItem(at: preparingDirectory, to: committedDirectory)
        } catch {
            do {
                try rollbackPreparingTransactionUnlocked(preparingDirectory)
            } catch let rollbackError {
                throw ProcessingSessionStoreError.transactionRecoveryFailed(
                    "无法提交清理事务（\(error.localizedDescription)），回滚也失败（\(rollbackError.localizedDescription)）"
                )
            }
            throw error
        }

        // The atomic directory rename is the commit point. Never roll back
        // after it succeeds. The committed name remains visible throughout a
        // recursive deletion because the outer directory is removed last.
        try finalizeCommittedTransactionUnlocked(committedDirectory)
    }

    /// Removes only the exact hidden work directories recorded by this
    /// session, and only when they are children of one of its output folders.
    /// This prevents a corrupt recovery file from widening deletion scope.
    @discardableResult
    public func cleanupWorkDirectories(for session: PendingProcessingSession) -> [URL] {
        cleanupWorkDirectories(in: [session])
    }

    /// Cleans the union of several views of the same task: the caller's
    /// session and the durable record it came from. A restore drops sources
    /// and outputs that went missing, which also removed their folders from
    /// the allowed parents, so their work directories (often gigabytes of
    /// video frames) were skipped silently and orphaned once the record was
    /// cleared. Parents are compared both as recorded and with symlinks in
    /// existing ancestors resolved, because grouped image jobs create their
    /// work directory under the resolved output folder.
    private func cleanupWorkDirectories(in sessions: [PendingProcessingSession], preservingVideoCheckpoints: Bool = false,
                                        videoCachesOnly: Bool = false) -> [URL] {
        var allowedParents = Set<String>()
        for session in sessions {
            let outputParents = [session.options.outputDirectory].compactMap { $0 }
                + session.remainingInputs.map {
                    session.options.outputNaming.outputDirectory(for: $0, override: session.options.outputDirectory)
                }
                + session.completedOutputs.map { $0.deletingLastPathComponent() }
            for parent in outputParents {
                allowedParents.insert(parent.standardizedFileURL.path)
                allowedParents.insert(canonicalDirectoryURL(parent).path)
            }
        }

        let remaining = Set(sessions.flatMap { $0.remainingInputs.map(\.standardizedFileURL.path) })
        let published = Set(sessions.flatMap {
            ($0.completedOutputs + $0.publishedVideoRanges.map(\.output)).map(\.standardizedFileURL.path)
        })
        let recordedVideoRoots = Set(sessions.last?.workDirectories.map(\.standardizedFileURL.path) ?? [])
        let manager = FileManager.default
        var failures: [URL] = []
        var visited = Set<String>()
        for directory in sessions.flatMap(\.workDirectories) {
            let normalized = directory.standardizedFileURL
            guard visited.insert(normalized.path).inserted else { continue }
            let name = normalized.lastPathComponent
            let isKnownKind = name.hasPrefix(".jgv-image-") || name.hasPrefix(".jgv-video-") ||
                name.hasPrefix(".slv-image-") || name.hasPrefix(".slv-video-")
            let parent = normalized.deletingLastPathComponent()
            guard isKnownKind,
                  allowedParents.contains(parent.path)
                    || allowedParents.contains(canonicalDirectoryURL(parent).path) else { continue }
            let video = name.hasPrefix(".jgv-video-")
            if name.hasPrefix(".slv-video-") || (!video && (videoCachesOnly || sessions.first?.mode.expectsImages == false)) { continue }
            do {
                _ = try manager.attributesOfItem(atPath: normalized.path)
            } catch {
                if Self.isConfirmedMissingFileError(error) { continue }
                // Permission and I/O failures are retryable cleanup failures,
                // never evidence that the directory is already absent.
                failures.append(normalized)
                continue
            }
            do {
                if video {
                    guard let session = sessions.last, !session.mode.expectsImages,
                          recordedVideoRoots.contains(normalized.path), VideoWorkDirectory.isRoot(normalized),
                          !published.contains(where: { $0 == normalized.path || $0.hasPrefix(normalized.path + "/") }) else { continue }
                    let owner = VideoWorkDirectory.owner(normalized)
                    let input: String
                    if let owner {
                        guard owner.session == session.identifier,
                              VideoWorkDirectory.markedInput(normalized) == owner.input else { continue }
                        input = owner.input
                    } else {
                        guard let path = VideoWorkDirectory.legacyInput(normalized), remaining.contains(path) else { continue }
                        input = path
                    }
                    let expected = session.options.outputNaming.outputDirectory(for: URL(fileURLWithPath: input),
                                                                               override: session.options.outputDirectory)
                    guard expected.standardizedFileURL.path == parent.path else { continue }
                    if videoCachesOnly && (owner?.ledger == true || !remaining.contains(input)) { continue }
                    let lock = try VideoWorkDirectory.acquire(normalized)
                    defer { lock.release() }
                    guard VideoWorkDirectory.owner(normalized) == owner,
                          VideoWorkDirectory.markedInput(normalized) == input else { throw CocoaError(.fileReadNoPermission) }
                    if preservingVideoCheckpoints, remaining.contains(input),
                       owner?.ledger == true || VideoWorkDirectory.regular(VideoSegmentCheckpointStore.fileURL(in: normalized)) {
                        try VideoWorkDirectory.safeContents(normalized)
                        continue
                    }
                    try VideoWorkDirectory.removeLocked(normalized)
                    continue
                }
                try manager.removeItem(at: normalized)
            } catch {
                if Self.isConfirmedMissingFileError(error) { continue }
                failures.append(normalized)
            }
        }
        return failures
    }

    /// Explicit cache cleanup leaves the queue, publication receipts, preset
    /// locks and all finished outputs intact. Never widen the on-disk scope
    /// from a stale card or accept a different owner's request.
    public func clearVideoCaches(for session: PendingProcessingSession) throws -> [URL] {
        try withExclusiveAccess {
            guard !session.mode.expectsImages, let stored = session.refreshed(from: try loadUnlocked()),
                  stored.publishedVideoRanges == session.publishedVideoRanges else { throw ProcessingSessionStoreError.queueChanged }
            let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
            let missing = Self.unmountedVolumeRoots(for: stored, mountedVolumeURLs: mounted)
            guard missing.isEmpty else { throw ProcessingSessionStoreError.unmountedVolumes(missing.map(\.path)) }
            return cleanupWorkDirectories(in: [stored], videoCachesOnly: true)
        }
    }

    /// The caller's session plus the durable record with the same identity
    /// (already verified by the caller), when it can be read.
    private func cleanupScopesUnlocked(for session: PendingProcessingSession) -> [PendingProcessingSession] {
        guard let recorded = (try? loadUnlocked()) ?? nil,
              recorded.identifier == session.identifier else { return [session] }
        return [session, recorded]
    }

    private static func unmountedVolumeRoots(
        for sessions: [PendingProcessingSession],
        mountedVolumeURLs: [URL]
    ) -> [URL] {
        Array(Set(sessions.flatMap { unmountedVolumeRoots(for: $0, mountedVolumeURLs: mountedVolumeURLs) }))
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// FileManager reports a missing path as either Cocoa 4 or Cocoa 260,
    /// depending on which API discovered it. POSIX-backed implementations may
    /// instead surface ENOENT/ENOTDIR directly. Only those confirmed absence
    /// codes are success; permission and I/O failures remain retryable.
    private static func isConfirmedMissingFileError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == CocoaError.Code.fileNoSuchFile.rawValue
                || nsError.code == CocoaError.Code.fileReadNoSuchFile.rawValue
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(ENOENT) || nsError.code == Int(ENOTDIR)
        }
        return false
    }

    /// Finishes a session without discarding the only durable list of its
    /// temporary directories. The recovery record is cleared only after every
    /// recorded work directory is gone; callers can retain the session and
    /// retry when this method returns failures.
    ///
    /// A record that names an unmounted `/Volumes/<name>` is normally kept,
    /// because its work directories there cannot be checked. A disk that is
    /// gone for good (failed, reformatted, renamed) would then block every
    /// new task, so after the user confirms a second time the caller may pass
    /// `discardingUnmountedVolumes`: directories on mounted volumes are still
    /// removed, those on the missing disk are left for the user.
    @discardableResult
    public func clearSessionArtifacts(
        for session: PendingProcessingSession,
        mountedVolumeURLs: [URL]? = nil,
        discardingUnmountedVolumes: Bool = false
    ) throws -> [URL] {
        try withExclusiveAccess {
            if let actual = try baselineIdentifierUnlocked(), actual != session.identifier {
                throw ProcessingSessionStoreError.ownershipConflict(
                    expected: session.identifier,
                    actual: actual
                )
            }
            let scopes = cleanupScopesUnlocked(for: session)
            if !discardingUnmountedVolumes {
                let mountedVolumes = mountedVolumeURLs ?? FileManager.default.mountedVolumeURLs(
                    includingResourceValuesForKeys: nil,
                    options: []
                ) ?? []
                let unavailableVolumes = Self.unmountedVolumeRoots(
                    for: scopes,
                    mountedVolumeURLs: mountedVolumes
                )
                guard unavailableVolumes.isEmpty else {
                    throw ProcessingSessionStoreError.unmountedVolumes(unavailableVolumes.map(\.path))
                }
            }
            let failures = cleanupWorkDirectories(in: scopes)
            guard failures.isEmpty else { return failures }
            try clearUnlocked()
            return []
        }
    }

    /// Removes stale work directories before a recovered queue is resumed,
    /// while deliberately retaining its baseline and journal. The caller may
    /// only replace that record with an owned takeover snapshot after this
    /// method succeeds.
    @discardableResult
    public func prepareSessionForResume(
        _ session: PendingProcessingSession,
        mountedVolumeURLs: [URL]? = nil,
        preserveVideoCheckpoints: Bool = false
    ) throws -> [URL] {
        try withExclusiveAccess {
            guard let actual = try baselineIdentifierUnlocked() else {
                throw CocoaError(.fileNoSuchFile)
            }
            guard actual == session.identifier else {
                throw ProcessingSessionStoreError.ownershipConflict(
                    expected: session.identifier,
                    actual: actual
                )
            }
            // A prepared card may omit confirmed-missing files. It may not
            // undo a later edit or replay a job that has since committed.
            guard let recorded = session.refreshed(from: try loadUnlocked()),
                  recorded.publishedVideoRanges == session.publishedVideoRanges else {
                throw ProcessingSessionStoreError.queueChanged
            }
            let expected = session.remainingInputs.map(\.standardizedFileURL)
            let paths = Set(expected)
            guard recorded.remainingInputs.map(\.standardizedFileURL).filter(paths.contains) == expected else {
                throw ProcessingSessionStoreError.queueChanged
            }
            let scopes = [session, recorded]
            let mountedVolumes = mountedVolumeURLs ?? FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: nil,
                options: []
            ) ?? []
            let unavailableVolumes = Self.unmountedVolumeRoots(
                for: scopes,
                mountedVolumeURLs: mountedVolumes
            )
            guard unavailableVolumes.isEmpty else {
                throw ProcessingSessionStoreError.unmountedVolumes(unavailableVolumes.map(\.path))
            }
            return cleanupWorkDirectories(in: scopes, preservingVideoCheckpoints: preserveVideoCheckpoints)
        }
    }

    /// Returns recorded `/Volumes/<name>` roots that are not in the current
    /// mounted-volume snapshot. A missing file on a mounted volume is a normal
    /// per-file condition; a missing volume is transient and must not cause its
    /// recovery paths to be discarded.
    public static func unmountedVolumeRoots(
        for session: PendingProcessingSession,
        mountedVolumeURLs: [URL]
    ) -> [URL] {
        let recordedURLs = session.remainingInputs
            + session.completedOutputs
            + session.workDirectories
            + [session.options.outputDirectory].compactMap { $0 }
        let mountedPaths = Set(mountedVolumeURLs.map { $0.standardizedFileURL.path })
        let roots = recordedURLs.compactMap { url -> URL? in
            let components = url.standardizedFileURL.pathComponents
            guard components.count >= 3,
                  components[0] == "/",
                  components[1] == "Volumes" else { return nil }
            return URL(fileURLWithPath: "/Volumes/\(components[2])", isDirectory: true)
                .standardizedFileURL
        }
        return Array(Set(roots.filter { !mountedPaths.contains($0.path) }))
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Returns `false` only for a confirmed missing/non-regular path. Access
    /// denial and I/O failures are thrown so recovery callers never mistake a
    /// temporarily unreadable file for one the user intentionally removed.
    public static func readableRegularFileExists(at url: URL) throws -> Bool {
        var descriptor: Int32 = -1
        while descriptor < 0 {
            let result = url.path.withCString { path in
                Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
            }
            if result >= 0 {
                descriptor = result
                continue
            }
            let code = errno
            if code == EINTR { continue }
            if code == ENOENT || code == ENOTDIR { return false }
            throw POSIXError(POSIXError.Code(rawValue: code) ?? .EIO)
        }
        defer { _ = Darwin.close(descriptor) }

        var status = stat()
        while Darwin.fstat(descriptor, &status) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO)
        }
        guard (status.st_mode & S_IFMT) == S_IFREG else { return false }

        var byte: UInt8 = 0
        while Darwin.pread(descriptor, &byte, 1, 0) < 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO)
        }
        return true
    }

    private func baselineIdentifierUnlocked() throws -> UUID? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            if Self.isConfirmedMissingFileError(error) {
                cachedBaseline = nil
                return nil
            }
            throw error
        }
        defer { try? handle.close() }
        var status = stat()
        guard fstat(handle.fileDescriptor, &status) == 0 else {
            throw POSIXError(POSIXError.Code(rawValue: errno) ?? .EIO)
        }
        let file = BaselineFileIdentity(status)
        if let cachedBaseline, cachedBaseline.file == file { return cachedBaseline.identifier }
        // A new or replaced baseline is decoded in full, so a corrupt record
        // is still refused before anything is appended to it.
        let identifier = try JSONDecoder().decode(
            PendingProcessingSession.self,
            from: handle.readToEnd() ?? Data()
        ).identifier
        cachedBaseline = (file, identifier)
        return identifier
    }

    private func withExclusiveAccess<T>(_ operation: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }

        let parent = lockFileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let fileLock: AdvisoryFileLock
        do {
            fileLock = try AdvisoryFileLock.acquire(at: lockFileURL, blocking: true)
        } catch let error as AdvisoryFileLock.AcquisitionError {
            throw ProcessingSessionStoreError.advisoryLockFailed(error.systemMessage)
        }
        defer { fileLock.release() }

        try recoverClearTransactionsUnlocked()
        return try operation()
    }

    private func recoverClearTransactionsUnlocked() throws {
        let manager = FileManager.default
        let parent = fileURL.deletingLastPathComponent()
        guard manager.fileExists(atPath: parent.path) else { return }
        let candidates = try manager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsSubdirectoryDescendants]
        ).filter { candidate in
            var isDirectory: ObjCBool = false
            return manager.fileExists(atPath: candidate.path, isDirectory: &isDirectory)
                && isDirectory.boolValue
                && candidate.lastPathComponent.hasPrefix(Self.clearTransactionPrefix)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }

        // Finish committed transactions first. No later operation is allowed
        // to observe or replace recovery state while one remains incomplete.
        for directory in candidates where Self.transactionIdentifier(
            in: directory.lastPathComponent,
            prefix: Self.clearCommittedPrefix
        ) != nil {
            try finalizeCommittedTransactionUnlocked(directory)
        }

        for legacyDirectory in candidates where Self.legacyTransactionIdentifier(
            in: legacyDirectory.lastPathComponent
        ) != nil {
            let marker = legacyDirectory.appendingPathComponent(Self.legacyClearCommitMarkerName)
            if manager.fileExists(atPath: marker.path) {
                // Compatibility with the previous release candidate: first
                // publish the stable committed directory name, then remove it.
                let committedDirectory = parent.appendingPathComponent(
                    "\(Self.clearCommittedPrefix)\(UUID().uuidString)",
                    isDirectory: true
                )
                do {
                    try manager.moveItem(at: legacyDirectory, to: committedDirectory)
                } catch {
                    throw ProcessingSessionStoreError.transactionRecoveryFailed(
                        "无法迁移旧清理事务：\(error.localizedDescription)"
                    )
                }
                try finalizeCommittedTransactionUnlocked(committedDirectory)
            } else {
                try rollbackPreparingTransactionUnlocked(legacyDirectory)
            }
        }

        for directory in candidates where Self.transactionIdentifier(
            in: directory.lastPathComponent,
            prefix: Self.clearPreparingPrefix
        ) != nil {
            try rollbackPreparingTransactionUnlocked(directory)
        }
    }

    private func rollbackPreparingTransactionUnlocked(_ transactionDirectory: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: transactionDirectory.path) else { return }
        let mappings = [fileURL, journalFileURL].map { source in
            (source: source, archived: transactionDirectory.appendingPathComponent(source.lastPathComponent))
        }
        for mapping in mappings {
            guard manager.fileExists(atPath: mapping.archived.path) else { continue }
            guard !manager.fileExists(atPath: mapping.source.path) else {
                throw ProcessingSessionStoreError.transactionRecoveryFailed(
                    "\(mapping.source.path) 与未提交事务中的同名记录同时存在"
                )
            }
            do {
                try manager.moveItem(at: mapping.archived, to: mapping.source)
            } catch {
                throw ProcessingSessionStoreError.transactionRecoveryFailed(
                    "\(mapping.source.path)：\(error.localizedDescription)"
                )
            }
        }

        try synchronizeDirectory(at: transactionDirectory)
        try synchronizeDirectory(at: fileURL.deletingLastPathComponent())
        let remaining = (try? manager.contentsOfDirectory(atPath: transactionDirectory.path)) ?? []
        guard remaining.isEmpty else {
            throw ProcessingSessionStoreError.transactionRecoveryFailed(
                "\(transactionDirectory.path) 含有未识别的事务文件"
            )
        }
        try manager.removeItem(at: transactionDirectory)
        try synchronizeDirectory(at: fileURL.deletingLastPathComponent())
    }

    private func finalizeCommittedTransactionUnlocked(_ transactionDirectory: URL) throws {
        let manager = FileManager.default
        let parent = transactionDirectory.deletingLastPathComponent()

        // Make the committed identity durable before deleting any child. If
        // this sync fails, leave the archive untouched for the next access.
        try synchronizeDirectory(at: parent)
        guard manager.fileExists(atPath: transactionDirectory.path) else { return }
        do {
            try manager.removeItem(at: transactionDirectory)
        } catch {
            throw ProcessingSessionStoreError.transactionRecoveryFailed(
                "无法完成已提交的恢复记录清理：\(error.localizedDescription)"
            )
        }
        try synchronizeDirectory(at: parent)
    }

    private static func transactionIdentifier(in name: String, prefix: String) -> UUID? {
        guard name.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(name.dropFirst(prefix.count)))
    }

    private static func legacyTransactionIdentifier(in name: String) -> UUID? {
        guard name.hasPrefix(clearTransactionPrefix),
              !name.hasPrefix(clearPreparingPrefix),
              !name.hasPrefix(clearCommittedPrefix) else { return nil }
        return UUID(uuidString: String(name.dropFirst(clearTransactionPrefix.count)))
    }

    private func synchronizeDirectory(at url: URL) throws {
        try DurableFileSystem.synchronizeDirectory(url)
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
    public static func commit(
        stagedOutput: URL,
        preferredDestination: URL,
        beforeCommit: () throws -> Void = {},
        beforeRename: (URL) throws -> Void = { _ in },
        afterCommit: (URL) throws -> Void = { _ in },
        directorySynchronizer: ((URL) throws -> Void)? = nil
    ) throws -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: stagedOutput.path) else {
            throw ProcessorError.invalidMedia("暂存输出不存在，无法提交")
        }

        // Only ordering is needed here: the staged bytes must not become
        // durable after the rename that publishes them. The directory sync
        // below and the caller's recovery checkpoint are full syncs.
        let handle = try FileHandle(forUpdating: stagedOutput)
        do {
            try DurableFileSystem.synchronize(
                descriptor: handle.fileDescriptor,
                path: stagedOutput.path,
                level: .barrier
            )
        } catch {
            try? handle.close()
            throw error
        }
        try handle.close()

        let directory = preferredDestination.deletingLastPathComponent()
        let baseName = preferredDestination.deletingPathExtension().lastPathComponent
        let extensionName = preferredDestination.pathExtension
        for attempt in 1...100_000 {
            let destination: URL
            if attempt == 1 {
                destination = preferredDestination
            } else {
                let numbered = directory.appendingPathComponent("\(baseName)-\(attempt)")
                destination = extensionName.isEmpty
                    ? numbered
                    : numbered.appendingPathExtension(extensionName)
            }
            // This is the final cancellable boundary. The potentially long
            // staged-file fsync has completed, but no destination exists yet.
            try beforeRename(destination)
            try beforeCommit()
            if try renameExclusively(stagedOutput, to: destination) {
                // Once rename succeeds the output is committed. Persist the
                // directory entry without invoking cancellation again, so a
                // late cancellation can never relabel a published output.
                do {
                    try (directorySynchronizer ?? DurableFileSystem.synchronizeDirectory)(directory)
                } catch {
                    // The rename is the irreversible linearization point. A
                    // durability-sync error must not turn an already published
                    // output into a reported failure and trigger duplicates.
                }
                // A caller that owns recovery state checkpoints the exact
                // collision-resolved destination here, before this method can
                // report success or any enclosing scope can delete its work
                // directory. If the checkpoint throws, the published URL is
                // carried by that error and the batch must pause globally.
                try afterCommit(destination)
                return destination
            }
        }
        throw ProcessorError.invalidMedia("输出目录中的同名文件过多，无法选择安全文件名")
    }

    /// `FileManager.moveItem` eventually calls `rename(2)`, which is allowed to
    /// replace a destination created between its existence check and the move.
    /// `RENAME_EXCL` makes the no-overwrite guarantee a single kernel operation.
    private static func renameExclusively(_ source: URL, to destination: URL) throws -> Bool {
        do {
            try DurableFileSystem.renameExclusively(source, to: destination)
            return true
        } catch let error as POSIXError where error.code == .EEXIST {
            return false
        } catch let error as POSIXError where error.code == .ENOTSUP || error.code == .EOPNOTSUPP {
            // exFAT and FAT32 (camera cards, cross-platform drives) and some
            // network volumes reject RENAME_EXCL for a free name.
            return try renameIntoReservedName(source, to: destination)
        }
    }

    /// Fallback for volumes without `RENAME_EXCL`: an exclusive create
    /// reserves the name as one kernel step, so another committer (another
    /// app instance or the CLI) gets EEXIST and numbers its output instead.
    /// A plain rename then replaces only that empty placeholder. If the
    /// rename fails, the placeholder is removed only while it is still the
    /// exact empty file created here. A crash between the two calls can leave
    /// an empty file under the final name; it is never overwritten later.
    private static func renameIntoReservedName(_ source: URL, to destination: URL) throws -> Bool {
        let placeholder: Int32
        do {
            placeholder = try DurableFileSystem.openDescriptor(
                destination.path,
                O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
                0o644
            )
        } catch let error as POSIXError where error.code == .EEXIST {
            return false
        }
        var reserved = stat()
        let statusError = Darwin.fstat(placeholder, &reserved) == 0 ? 0 : errno
        _ = Darwin.close(placeholder)
        do {
            guard statusError == 0 else { throw DurableFileSystem.posixError(statusError) }
            try DurableFileSystem.rename(source, to: destination)
            return true
        } catch {
            var current = stat()
            let isOwnPlaceholder = statusError == 0
                && Darwin.lstat(destination.path, &current) == 0
                && current.st_dev == reserved.st_dev
                && current.st_ino == reserved.st_ino
                && current.st_size == 0
            if isOwnPlaceholder || statusError != 0 {
                _ = destination.path.withCString { Darwin.unlink($0) }
            }
            throw error
        }
    }
}

/// Identifies one version of the baseline file: an atomic save replaces the
/// inode, and an in-place edit changes the size or change time.
private struct BaselineFileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modificationSeconds: Int
    let modificationNanoseconds: Int
    let changeSeconds: Int
    let changeNanoseconds: Int

    init(_ status: stat) {
        device = status.st_dev
        inode = status.st_ino
        size = status.st_size
        modificationSeconds = status.st_mtimespec.tv_sec
        modificationNanoseconds = status.st_mtimespec.tv_nsec
        changeSeconds = status.st_ctimespec.tv_sec
        changeNanoseconds = status.st_ctimespec.tv_nsec
    }
}
