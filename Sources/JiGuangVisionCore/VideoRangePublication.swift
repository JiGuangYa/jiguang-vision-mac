import CryptoKit
import Darwin
import Foundation

/// A multi-range run has a second, small checkpoint next to its segment
/// directories. Before each *exclusive* rename, record the chosen destination
/// and staged inode. This closes the window between rename and journal append
/// and also gives --resume (without an app session) a durable range cursor.
package final class VideoRangePublication {
    private struct Identity: Encodable {
        let source: VideoSegmentTaskSignature.FileFingerprint
        let mode: TaskMode
        let model: String
        let recipe: ProcessingOptions
        let geometry: VideoGeometryIdentity?
    }

    private struct Receipt: Codable {
        let filename: String
        let inode: UInt64
        let size: Int64
        let digest: String
        var confirmed: Bool?
    }

    let job: String
    let root: URL
    private let lock: AdvisoryFileLock
    private var receipts: [Receipt]
    private var file: URL { root.appendingPathComponent(VideoWorkDirectory.ledgerName) }

    package static func identity(input: URL, mode: TaskMode, options: ProcessingOptions, geometry: VideoGeometryIdentity?) throws -> String {
        guard (options.videoInputHandling.geometry == .init()) == (geometry == nil) else {
            throw ProcessorError.invalidOptions("视频区间需要已确认的画面方向和裁切结果")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var recipe = options.scopedToQueueInputs([input])
        recipe.imageProtectionSelections = []
        let data = try encoder.encode(Identity(source: VideoSegmentTaskSignature.fingerprint(of: input),
                                               mode: mode, model: recipe.currentModel.taskIdentifier, recipe: recipe, geometry: geometry))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    init(input: URL, mode: TaskMode, options: ProcessingOptions, geometry: VideoGeometryIdentity?, directory: URL,
         session: PendingProcessingSession?, record: (URL) throws -> Void) throws {
        let key = try Self.identity(input: input, mode: mode, options: options, geometry: geometry)
        job = key
        if let session, let first = session.publishedRanges(for: input).first {
            // A locked partial run must never splice two versions of a source
            // or silently switch a modified custom model halfway through.
            let mismatch = ProcessorError.invalidOptions("素材或配方已改变，无法接续已发布的区间。请恢复原文件或放弃剩余任务后重新标记")
            if let job = first.job {
                guard job == key else { throw mismatch }
            } else {
                for root in session.workDirectories {
                    guard let owner = VideoWorkDirectory.owner(root), owner.session == session.identifier, owner.ledger,
                          owner.input == input.standardizedFileURL.path else { continue }
                    guard owner.rangeJob == key else { throw mismatch }
                }
            }
        }
        for candidate in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where VideoWorkDirectory.belongs(candidate, to: session, input: input, job: key, ledger: true) {
            guard let acquired = try? VideoWorkDirectory.acquire(candidate) else {
                throw ProcessorError.invalidOptions("这个视频的区间任务正在使用中，请稍后再继续")
            }
            guard VideoWorkDirectory.belongs(candidate, to: session, input: input, job: key, ledger: true) else {
                throw ProcessorError.invalidOptions("区间记录已被替换，请重新检查输出位置")
            }
            try VideoWorkDirectory.safeContents(candidate)
            let url = candidate.appendingPathComponent(VideoWorkDirectory.ledgerName)
            guard VideoWorkDirectory.regular(url),
                  let data = try? QueueLocalFile.read(url, limit: 128 * 1024),
                  let saved = try? JSONDecoder().decode([Receipt].self, from: data),
                  saved.count <= options.videoRanges(for: input).count else {
                throw ProcessorError.invalidOptions("区间发布记录不完整，请核对已完成的文件后再重新处理")
            }
            root = candidate
            lock = acquired
            receipts = saved
            return
        }
        // Concurrent CLI invocations must not both win the first directory
        // scan. Exclusive mkdir arbitrates ownership before the lock exists.
        let name = session == nil ? [0..<8, 8..<12, 12..<16, 16..<20, 20..<32]
            .map { String(key.dropFirst($0.lowerBound).prefix($0.count)) }.joined(separator: "-").uppercased()
            : UUID().uuidString
        root = directory.appendingPathComponent(VideoWorkDirectory.prefix + name, isDirectory: true)
        try record(root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        guard let created = VideoWorkDirectory.info(root, kind: S_IFDIR) else { throw CocoaError(.fileWriteNoPermission) }
        do {
            lock = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: root), blocking: false)
            receipts = []
            try persist()
            try VideoWorkDirectory.register(root, input: input, session: session?.identifier, rangeJob: key, ledger: true)
        } catch {
            try? VideoWorkDirectory.removeLocked(root, created: created)
            throw error
        }
    }

    private func persist() throws {
        try DurableFileSystem.writeAtomically(JSONEncoder().encode(receipts), to: file,
                                              permissions: 0o600, temporaryPrefix: ".jgv-range-publications-")
    }

    func prepare(index: Int, staged: URL, destination: URL) throws {
        guard let info = VideoWorkDirectory.info(staged, kind: S_IFREG), info.st_nlink == 1,
              info.st_size > 0, destination.deletingLastPathComponent().standardizedFileURL.path == root.deletingLastPathComponent().standardizedFileURL.path
        else { throw CocoaError(.fileWriteUnknown) }
        let receipt = Receipt(filename: destination.lastPathComponent, inode: info.st_ino, size: info.st_size,
                              digest: try VideoSegmentTaskSignature.fingerprint(of: staged).headTailSHA256)
        // Keep the absolute ordinal even when the GUI held an older prefix
        // in its main session and this sidecar had to be recreated.
        while receipts.count < index { receipts.append(.init(filename: "", inode: 0, size: 0, digest: "")) }
        receipts = Array(receipts.prefix(index)) + [receipt]
        try persist()
    }

    func committed(at index: Int) throws -> URL? {
        guard index < receipts.count else { return nil }
        let receipt = receipts[index]
        let url = root.deletingLastPathComponent().appendingPathComponent(receipt.filename)
        guard !receipt.filename.isEmpty, url.lastPathComponent == receipt.filename,
              ["mov", "mkv", "mp4"].contains(url.pathExtension),
              let info = VideoWorkDirectory.info(url, kind: S_IFREG),
              info.st_ino == receipt.inode, info.st_size == receipt.size,
              try VideoSegmentTaskSignature.fingerprint(of: url).headTailSHA256 == receipt.digest else {
            guard index + 1 == receipts.count, receipt.confirmed != true else {
                throw ProcessorError.invalidOptions("先前发布的区间文件已被移动或替换，请核对输出目录")
            }
            // A collision or a cancellation before the final rename.
            return nil
        }
        return url.standardizedFileURL
    }

    func confirm(at index: Int) throws {
        guard receipts.indices.contains(index) else { throw CocoaError(.fileReadCorruptFile) }
        guard receipts[index].confirmed != true else { return }
        receipts[index].confirmed = true
        try persist()
    }

    func finish() throws {
        // A hard exit between rename and defer may leave the just-completed
        // pass's working directory. CLI jobs have no GUI session sweep.
        if let owner = VideoWorkDirectory.owner(root), owner.session == nil, owner.ledger, owner.rangeJob == job {
            let input = URL(fileURLWithPath: owner.input)
            let directory = root.deletingLastPathComponent()
            for item in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where VideoWorkDirectory.belongs(item, to: nil, input: input, job: job) {
                guard let acquired = try? VideoWorkDirectory.acquire(item) else { continue }
                defer { acquired.release() }
                guard VideoWorkDirectory.belongs(item, to: nil, input: input, job: job) else { continue }
                try? VideoWorkDirectory.removeLocked(item)
            }
        }
        try VideoWorkDirectory.removeLocked(root)
        lock.release()
    }
}
