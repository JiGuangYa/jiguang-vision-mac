import Darwin
import Foundation

/// The queue and this claim share a UUID. A manual session with the same
/// URL and even the same preset cannot acknowledge another job's output.
package struct WatchFolderClaim: Codable, Equatable, Sendable {
    package let identifier: UUID
    package let file: WatchFolderFile
    package let configuration: WatchFolderConfiguration

    package init(file: WatchFolderFile, configuration: WatchFolderConfiguration) {
        identifier = UUID()
        self.file = file
        self.configuration = configuration
    }

    package func matches(_ session: PendingProcessingSession) -> Bool {
        var locks = QueuePresetLocks()
        locks.assign(configuration.preset, to: [file.url])
        return identifier == session.identifier && session.mode == configuration.preset.mode &&
            session.options == configuration.options && session.presetLocks == locks &&
            session.remainingInputs == [file.url]
    }

    package func matchesCompleted(_ session: PendingProcessingSession) -> Bool {
        identifier == session.identifier && session.mode == configuration.preset.mode &&
            session.options == configuration.options && session.remainingInputs.isEmpty &&
            session.presetLocks.isEmpty && !session.completedOutputs.isEmpty
    }
}

/// Only the app holding the existing process lease connects a monitor. Keep
/// the independent settings and record files private and outside source trees.
package final class WatchFolderStore: @unchecked Sendable {
    private struct Records: Codable {
        var version = 2
        var completed = Set<WatchFolderFile.Fingerprint>()
        var published = Set<WatchFolderFile.Fingerprint>()
        var held: [WatchFolderClaim] = []
        var unassigned: [WatchFolderFile] = []
        // The last queue may still have a recovery card after publication.
        // Retain its owner only until the next successful watch commit.
        var lastCommitted: WatchFolderClaim?

        init() {}
        init(from decoder: Decoder) throws {
            let data = try decoder.container(keyedBy: CodingKeys.self)
            let schema = try data.decode(Int.self, forKey: .version)
            completed = try data.decode(Set<WatchFolderFile.Fingerprint>.self, forKey: .completed)
            switch schema {
            case 1:
                // Existing records have no session owner. Keep them held
                // until explicit retry, never infer ownership from a URL.
                unassigned = try data.decode([WatchFolderFile].self, forKey: .held)
            case 2:
                held = try data.decode([WatchFolderClaim].self, forKey: .held)
                unassigned = try data.decode([WatchFolderFile].self, forKey: .unassigned)
                published = try data.decode(Set<WatchFolderFile.Fingerprint>.self, forKey: .published)
                lastCommitted = try data.decodeIfPresent(WatchFolderClaim.self, forKey: .lastCommitted)
            default: throw WatchFolderIssue("监视记录版本不兼容，请先停用监视。")
            }
        }

        func excludes(_ file: WatchFolderFile) -> Bool {
            completed.contains(file.fingerprint) || published.contains(file.fingerprint) ||
                held.contains { $0.file.fingerprint == file.fingerprint } ||
                unassigned.contains { $0.fingerprint == file.fingerprint }
        }
    }

    private let directory: URL
    private let lock = NSLock()
    private var records: Records?
    private var issue: String?
    private var settingsURL: URL { directory.appendingPathComponent("watch-folder.json") }
    private var recordsURL: URL { directory.appendingPathComponent("watch-records.json") }
    private static let recordLimit = 32 * 1024 * 1024

    package init(directory: URL) { self.directory = directory }

    package var mayContainClaims: Bool {
        var info = stat()
        return lstat(recordsURL.path, &info) == 0 || errno != ENOENT
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL, limit: Int) throws -> T? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw DurableFileSystem.posixError(errno)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else { throw WatchFolderIssue("本地监视记录的类型或权限异常，请检查文件权限。") }
        guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        var bytes = Data()
        while let chunk = try handle.read(upToCount: limit + 1 - bytes.count), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
        return try JSONDecoder().decode(type, from: bytes)
    }

    private func write(_ value: some Encodable, to url: URL, limit: Int) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= limit else { throw WatchFolderIssue("本地监视记录已满，请先停用监视。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try DurableFileSystem.writeAtomically(data, to: url, permissions: 0o600, temporaryPrefix: ".jgv-watch-")
    }

    package func loadConfiguration() throws -> WatchFolderConfiguration? {
        try read(WatchFolderConfiguration.self, from: settingsURL, limit: 1_048_576)
    }

    package func saveConfiguration(_ configuration: WatchFolderConfiguration) throws {
        try write(configuration, to: settingsURL, limit: 1_048_576)
    }

    private func loadLocked() throws -> Records {
        if let issue { throw WatchFolderIssue(issue) }
        if let records { return records }
        let value = try read(Records.self, from: recordsURL, limit: Self.recordLimit) ?? Records()
        records = value
        return value
    }

    private func saveLocked(_ value: Records) throws {
        try write(value, to: recordsURL, limit: Self.recordLimit)
        records = value
    }

    func exclusions() throws -> Set<WatchFolderFile.Fingerprint> {
        try lock.withLock {
            let current = try loadLocked()
            return current.completed.union(current.published).union(current.held.map(\.file.fingerprint))
                .union(current.unassigned.map(\.fingerprint))
        }
    }

    package var heldCount: Int { lock.withLock { (records?.held.count ?? 0) + (records?.unassigned.count ?? 0) } }

    package func heldCount(in configuration: WatchFolderConfiguration) -> Int {
        lock.withLock {
            guard let records else { return 0 }
            return records.held.filter { $0.configuration.sharesInput(with: configuration) }.count +
                records.unassigned.filter { configuration.contains($0.url) }.count
        }
    }

    package func claim(for identifier: UUID) throws -> WatchFolderClaim? {
        try lock.withLock { try loadLocked().held.first { $0.identifier == identifier } }
    }

    /// The queue journal is durable before onCommit runs. If the app exited
    /// between those writes, replay only this session's published output.
    package func recoverOwner(for session: PendingProcessingSession) throws -> WatchFolderClaim? {
        guard let owner = try claim(for: session.identifier) else {
            let previous = try lock.withLock { try loadLocked().lastCommitted }
            return previous?.matchesCompleted(session) == true ? previous : nil
        }
        if owner.matchesCompleted(session), let entry = session.pendingHistory.first(where: {
            $0.input.standardizedFileURL == owner.file.url.standardizedFileURL && $0.mode == session.mode &&
                session.completedOutputs.contains($0.output.standardizedFileURL)
        }) {
            committed(owner, input: entry.input, output: entry.output)
        }
        return owner
    }

    /// Claim before submitting to the real queue. A failed or cancelled run,
    /// or a crash between publication and acknowledgement, needs an explicit
    /// retry. A changed file has a new identity and is assessed independently.
    package func reserve(_ claim: WatchFolderClaim) throws -> Bool {
        try lock.withLock {
            var current = try loadLocked()
            guard !current.excludes(claim.file) else { return false }
            current.held.append(claim)
            try saveLocked(current)
            return true
        }
    }

    package func release(_ claim: WatchFolderClaim) throws {
        try lock.withLock {
            var current = try loadLocked()
            guard let index = current.held.firstIndex(of: claim) else { return }
            current.held.remove(at: index)
            try saveLocked(current)
        }
    }

    package func retry(in configuration: WatchFolderConfiguration) throws {
        _ = try configuration.validate()
        try lock.withLock {
            var current = try loadLocked()
            current.held.removeAll { $0.configuration.sharesInput(with: configuration) }
            current.unassigned.removeAll { configuration.contains($0.url) }
            try saveLocked(current)
        }
    }

    /// Runs alongside history submission, including a manually resumed run.
    /// Never throw into the processor after the output has been published.
    package func committed(_ claim: WatchFolderClaim, input: URL, output: URL) {
        guard input.standardizedFileURL == claim.file.url.standardizedFileURL else { return }
        let verified = (try? claim.file.stillReady(in: claim.configuration)) == true
        let published = WatchFolderFile.outputIdentity(output, in: claim.configuration)
        lock.withLock {
            do {
                var current = try loadLocked()
                guard let index = current.held.firstIndex(of: claim) else { return }
                if let published { current.published.insert(published) }
                // A replacement is a new input. Neither invent a completion
                // for it nor release a previous version held at this URL.
                if verified, published != nil {
                    current.held.remove(at: index)
                    current.completed.insert(claim.file.fingerprint)
                    current.lastCommitted = claim
                }
                try saveLocked(current)
            } catch {
                issue = "未能保存监视完成记录，已暂停监视以防重复。请检查可用空间和权限后重新启动。"
            }
        }
    }
}
