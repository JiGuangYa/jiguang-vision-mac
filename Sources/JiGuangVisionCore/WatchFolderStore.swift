import Darwin
import Foundation

/// Only the app holding the existing process lease connects a monitor. Keep
/// the independent settings and record files private and outside source trees.
package final class WatchFolderStore: @unchecked Sendable {
    private struct Records: Codable {
        var version = 1
        var completed = Set<WatchFolderFile.Fingerprint>()
        var held: [WatchFolderFile] = []
    }

    private let directory: URL
    private let lock = NSLock()
    private var records: Records?
    private var issue: String?
    private var settingsURL: URL { directory.appendingPathComponent("watch-folder.json") }
    private var recordsURL: URL { directory.appendingPathComponent("watch-records.json") }
    private static let recordLimit = 32 * 1024 * 1024

    package init(directory: URL) { self.directory = directory }

    private func read<T: Decodable>(_ type: T.Type, from url: URL, limit: Int) throws -> T? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw DurableFileSystem.posixError(errno)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_mode & 0o077 == 0
        else { throw WatchFolderIssue("本地监视记录的类型或权限异常，请检查文件权限。") }
        let bytes = try QueueLocalFile.read(url, limit: limit)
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
        guard value.version == 1 else { throw WatchFolderIssue("监视记录版本不兼容，请先停用监视。") }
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
            return current.completed.union(current.held.map(\.fingerprint))
        }
    }

    package var heldCount: Int { lock.withLock { records?.held.count ?? 0 } }

    /// Claim before submitting to the real queue. A failed or cancelled run,
    /// or a crash between publication and acknowledgement, needs an explicit
    /// retry. A changed file has a new identity and is assessed independently.
    package func reserve(_ file: WatchFolderFile) throws -> Bool {
        try lock.withLock {
            var current = try loadLocked()
            guard !current.completed.contains(file.fingerprint),
                  !current.held.contains(where: { $0.fingerprint == file.fingerprint }) else { return false }
            current.held.append(file)
            try saveLocked(current)
            return true
        }
    }

    package func release(_ file: WatchFolderFile? = nil) throws {
        try lock.withLock {
            var current = try loadLocked()
            current.held.removeAll { file == nil || file == $0 }
            try saveLocked(current)
        }
    }

    /// Runs alongside history submission, including a manually resumed run.
    /// Never throw into the processor after the output has been published.
    package func committed(input: URL) {
        lock.withLock {
            do {
                guard records != nil || FileManager.default.fileExists(atPath: recordsURL.path) else { return }
                var current = try loadLocked()
                let matching = current.held.filter { $0.url.standardizedFileURL == input.standardizedFileURL }
                guard !matching.isEmpty else { return }
                current.held.removeAll { $0.url.standardizedFileURL == input.standardizedFileURL }
                current.completed.formUnion(matching.map(\.fingerprint))
                try saveLocked(current)
            } catch {
                issue = "未能保存监视完成记录，已暂停监视以防重复。请检查可用空间和权限后重新启动。"
            }
        }
    }
}
