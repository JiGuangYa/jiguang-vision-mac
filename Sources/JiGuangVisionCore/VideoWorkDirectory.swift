import Darwin
import Foundation

/// The session journal authorizes a specific path. Also bind that path to
/// the folder originally created there, not a replacement or a sibling task.
package struct VideoWorkDirectory: Codable, Equatable, Sendable {
    let session: UUID?
    let rangeJob: String?
    let ledger: Bool
    let input: String
    let name: String
    let inode: UInt64

    static let ownerName = "video-work-owner"
    static let ledgerName = "video-range-publications.json"
    static let prefix = ".jgv-video-"

    static func info(_ url: URL, kind: mode_t) -> stat? {
        var info = stat()
        guard url.isFileURL, lstat(url.path, &info) == 0, info.st_mode & S_IFMT == kind else { return nil }
        return info
    }

    static func isRoot(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            && info(url, kind: S_IFDIR) != nil
    }

    static func regular(_ url: URL) -> Bool { info(url, kind: S_IFREG) != nil }

    package static func register(_ root: URL, input: URL, session: UUID?, rangeJob: String? = nil, ledger: Bool = false) throws {
        guard let directory = info(root, kind: S_IFDIR), isRoot(root) else { throw CocoaError(.fileWriteInvalidFileName) }
        let owner = Self(session: session, rangeJob: rangeJob, ledger: ledger, input: input.standardizedFileURL.path,
                         name: root.lastPathComponent, inode: directory.st_ino)
        try DurableFileSystem.writeAtomically(JSONEncoder().encode(owner), to: root.appendingPathComponent(ownerName),
                                              permissions: 0o600, temporaryPrefix: ".jgv-video-owner-")
        try VideoSegmentCheckpointStore.writeInput(input, in: root)
    }

    static func owner(_ root: URL) -> Self? {
        let marker = root.appendingPathComponent(ownerName)
        guard isRoot(root), regular(marker),
              let data = try? QueueLocalFile.read(marker, limit: 64 * 1024),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.name == root.lastPathComponent, value.inode == info(root, kind: S_IFDIR)?.st_ino else { return nil }
        return value
    }

    static func markedInput(_ root: URL) -> String? {
        let url = VideoSegmentCheckpointStore.inputURL(in: root)
        guard isRoot(root), regular(url), let data = try? QueueLocalFile.read(url, limit: 64 * 1024) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Older v2 caches predate ownership markers. Never infer ownership
    /// from just a name, an empty directory, or an untrusted JSON path.
    static func legacyInput(_ root: URL) -> String? {
        var status = stat()
        guard isRoot(root), lstat(root.appendingPathComponent(ownerName).path, &status) != 0, errno == ENOENT,
              let input = markedInput(root), let saved = try? VideoSegmentCheckpointStore.load(from: root),
              saved.formatVersion == 2, saved.signature.input.path == input else { return nil }
        return input
    }

    static func belongs(_ root: URL, to session: PendingProcessingSession?, input: URL, job: String?, ledger: Bool = false) -> Bool {
        if let session, !session.workDirectories.contains(where: { $0.standardizedFileURL.path == root.standardizedFileURL.path }) {
            return false
        }
        let path = input.standardizedFileURL.path
        guard markedInput(root) == path else { return false }
        if let owner = owner(root) {
            return owner.input == path && owner.session == session?.identifier && owner.rangeJob == job && owner.ledger == ledger
        }
        return job == nil && !ledger && legacyInput(root) == path
    }

    /// Reject links, foreign contents and special files before either
    /// adopting or removing a cache. Nothing read from a checkpoint becomes
    /// an arbitrary unlink path. The calling code holds the directory lock.
    static func safeContents(_ root: URL) throws {
        guard isRoot(root) else { throw CocoaError(.fileReadNoPermission) }
        let known: Set<String> = [
            ownerName, ledgerName, VideoSegmentCheckpointStore.lockFileName, VideoSegmentCheckpointStore.fileName,
            VideoSegmentCheckpointStore.inputFileName, "encoder-test.mov", "range-chapters.txt", "range-companion.mkv",
            "final.mp4", "final.mov", "final.mkv", "segments/segments.txt"
        ]
        let frameFolders: Set<String> = ["source", "upscaled", "resized", "interpolated"]
        let segmentNames = try NSRegularExpression(pattern: #"^segments/(\.segment_[0-9]{5,}-[A-F0-9-]{36}\.tmp|segment_[0-9]{5,})\.(mov|mp4)$"#)
        let rootNames = try NSRegularExpression(pattern: #"^(\.context_[0-9]{5,}\.png\.tmp-[A-F0-9-]{36}|context_[0-9]{5,}\.png|cover-[0-9]+\.(jpg|png|webp|bmp|jpeg)|\.jgv-(segment-input|segment-checkpoint|video-owner|range-publications)-[A-F0-9-]{36}\.tmp)$"#)
        try DurableFileSystem.walkTree(at: root) { item in
            let path = item.relativePath
            let parts = path.split(separator: "/")
            let isFrameFolder = parts.count >= 2 && parts[0] == "chunk"
                && (frameFolders.contains(String(parts[1])) || parts[1].hasPrefix(".changed-"))
            switch item.kind {
            case .directory:
                if path == "chunk" || path == "segments" || (isFrameFolder && parts.count == 2) { return }
            case .regularFile:
                if known.contains(path) { return }
                if isFrameFolder, parts.count == 3, parts[2].hasSuffix(".png"),
                   Int(parts[2].dropLast(4)) != nil { return }
                let matcher = parts.count == 1 ? rootNames : segmentNames
                if matcher.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil { return }
            default: break
            }
            throw ProcessorError.invalidOptions("视频缓存含有无法确认归属的文件或链接，已保留原目录")
        }
    }

    static func acquire(_ root: URL) throws -> AdvisoryFileLock {
        let url = VideoSegmentCheckpointStore.lockURL(in: root)
        guard isRoot(root), regular(url) else { throw CocoaError(.fileReadNoPermission) }
        return try AdvisoryFileLock.acquire(at: url, blocking: false)
    }

    static func removeLocked(_ root: URL) throws {
        try safeContents(root)
        // Keep ownership and the lock until the data is gone. An immutable
        // segment or a full disk must leave a retryable, identifiable cache.
        let keep = [ownerName, VideoSegmentCheckpointStore.lockFileName, VideoSegmentCheckpointStore.inputFileName]
        for entry in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        where !keep.contains(entry.lastPathComponent) {
            try FileManager.default.removeItem(at: entry)
        }
        try FileManager.default.removeItem(at: root)
    }
}
