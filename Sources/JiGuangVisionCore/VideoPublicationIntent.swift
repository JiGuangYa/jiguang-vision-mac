import Darwin
import Foundation

/// The GUI journal lives in the application's private recovery directory.
/// Record the collision-resolved destination *before* rename, together with
/// the stable history ID that the normal completion will submit. At most one
/// video can cross this boundary at a time in a RunningQueue.
struct VideoPublicationIntent: Codable, Sendable, Equatable {
    let input: URL
    let output: URL
    let index: Int
    let job: String?
    let history: ProcessingHistoryEntry?
    private let inode: UInt64
    private let bytes: Int64
    private let digest: String

    init(staged: URL, output: URL, input: URL, index: Int, job: String?, history: ProcessingHistoryEntry?) throws {
        guard let file = VideoWorkDirectory.info(staged, kind: S_IFREG), file.st_nlink == 1, file.st_size > 0,
              staged.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path ==
                output.deletingLastPathComponent().standardizedFileURL.path else { throw CocoaError(.fileWriteUnknown) }
        self.input = input.standardizedFileURL
        self.output = output.standardizedFileURL
        self.index = index
        self.job = job
        self.history = history
        inode = file.st_ino
        bytes = file.st_size
        digest = try VideoSegmentTaskSignature.fingerprint(of: staged).headTailSHA256
    }

    /// No source access, tool discovery or model resolution is needed to
    /// recognize a finished output, even if the source was moved afterwards.
    func matchesPublishedFile() throws -> Bool {
        var file = stat()
        guard lstat(output.path, &file) == 0 else {
            if errno == ENOENT || errno == ENOTDIR { return false }
            throw DurableFileSystem.posixError(errno)
        }
        // A competing creator can win the exclusive rename. Its file must
        // never be counted as ours, even if it has identical contents.
        guard file.st_mode & S_IFMT == S_IFREG, file.st_ino == inode, file.st_size == bytes else { return false }
        return try VideoSegmentTaskSignature.fingerprint(of: output).headTailSHA256 == digest
    }
}
