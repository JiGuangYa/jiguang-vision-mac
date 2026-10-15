import Darwin
import Foundation

// The Darwin overlay imports `struct flock` (the fcntl record-lock type) under
// the same name as the BSD `flock(2)` function, which hides the function.
// This is the only binding in the module; use `AdvisoryFileLock` instead.
@_silgen_name("flock")
private func jgvSystemFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

/// Durability primitives shared by recovery records, model installation, and
/// exported reports.
///
/// On macOS `fsync(2)` only hands data to the drive. It does not flush the
/// drive's volatile write cache, so a power loss can still drop or reorder
/// writes that `fsync` reported as complete. Everything that must survive a
/// crash goes through `F_FULLFSYNC`; places that only need ordering relative
/// to a later full sync use the cheaper `F_BARRIERFSYNC`.
package enum DurableFileSystem {
    package enum SyncLevel: Sendable, Equatable {
        /// `F_FULLFSYNC`: data and metadata reach stable storage.
        case full
        /// `F_BARRIERFSYNC`: every write issued before this point is persisted
        /// before any write issued after it. Only use this where a later
        /// `.full` sync provides the actual durability.
        case barrier
    }

    package enum Event: Sendable, Equatable {
        case synchronize(path: String, level: SyncLevel)
        case rename(from: String, to: String, flags: UInt32)
    }

    /// Records every synchronization and rename issued by the current task and
    /// can inject a POSIX failure into any of them. Used by `jgv-selftest` to
    /// prove ordering (sync before rename, parent sync after rename) through
    /// the production call sites.
    package final class Observer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Event] = []
        private let failure: @Sendable (Event) -> Int32?

        package init(failing failure: @escaping @Sendable (Event) -> Int32? = { _ in nil }) {
            self.failure = failure
        }

        package var events: [Event] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        fileprivate func record(_ event: Event) -> Int32? {
            lock.lock()
            storage.append(event)
            lock.unlock()
            return failure(event)
        }
    }

    @TaskLocal package static var observer: Observer?

    /// Retries a zero-on-success system call while it fails with `EINTR`.
    package static func retryingEINTR(
        _ operation: () -> Int32,
        errorCode: () -> Int32 = { errno }
    ) -> (status: Int32, errorCode: Int32) {
        while true {
            let status = operation()
            if status == 0 { return (status, 0) }
            let code = errorCode()
            if code == EINTR { continue }
            return (status, code)
        }
    }

    package static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    /// The `strerror` text for POSIX failures, otherwise the localized
    /// description. Keeps Chinese wrapper messages free of Foundation's
    /// English "The operation couldn't be completed" boilerplate.
    package static func describe(_ error: Error) -> String {
        if let posix = error as? POSIXError {
            return String(cString: strerror(posix.code.rawValue))
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain,
           nsError.userInfo[NSLocalizedDescriptionKey] == nil {
            return String(cString: strerror(Int32(nsError.code)))
        }
        return error.localizedDescription
    }

    // MARK: Synchronization

    /// Synchronizes an open descriptor. Falls back from `F_BARRIERFSYNC` to
    /// `F_FULLFSYNC`, and from `F_FULLFSYNC` to `fsync`, only when the file
    /// system reports the stronger request as unsupported (for example SMB,
    /// exFAT, or FAT volumes).
    package static func synchronize(descriptor: Int32, path: String, level: SyncLevel) throws {
        if let injected = observer?.record(.synchronize(path: path, level: level)) {
            throw posixError(injected)
        }
        let code = performSynchronization(descriptor, level: level)
        guard code == 0 else { throw posixError(code) }
    }

    /// Opens `url` read-only (files and directories alike) and synchronizes it.
    /// Symbolic links are followed so a user-selected output folder that is a
    /// link still has its real directory entry persisted.
    package static func synchronize(_ url: URL, level: SyncLevel) throws {
        if let injected = observer?.record(.synchronize(path: url.path, level: level)) {
            throw posixError(injected)
        }
        let descriptor = try openDescriptor(url.path, O_RDONLY | O_CLOEXEC)
        defer { _ = Darwin.close(descriptor) }
        let code = performSynchronization(descriptor, level: level)
        guard code == 0 else { throw posixError(code) }
    }

    package static func synchronizeDirectory(_ directory: URL) throws {
        try synchronize(directory, level: .full)
    }

    private static func performSynchronization(_ descriptor: Int32, level: SyncLevel) -> Int32 {
        if level == .barrier {
            let barrier = retryingEINTR { Darwin.fcntl(descriptor, F_BARRIERFSYNC) == -1 ? -1 : 0 }
            if barrier.status == 0 { return 0 }
            guard isUnsupportedSynchronization(barrier.errorCode) else { return barrier.errorCode }
        }
        let full = retryingEINTR { Darwin.fcntl(descriptor, F_FULLFSYNC) == -1 ? -1 : 0 }
        if full.status == 0 { return 0 }
        guard isUnsupportedSynchronization(full.errorCode) else { return full.errorCode }
        let plain = retryingEINTR { Darwin.fsync(descriptor) }
        return plain.status == 0 ? 0 : plain.errorCode
    }

    private static func isUnsupportedSynchronization(_ code: Int32) -> Bool {
        code == ENOTSUP || code == EOPNOTSUPP || code == EINVAL || code == ENOTTY
    }

    // MARK: Renames

    /// `rename(2)` with `renameatx_np` flags, retried on `EINTR`. Throws
    /// `POSIXError`; `RENAME_EXCL` reports an occupied destination as `EEXIST`.
    package static func rename(_ source: URL, to destination: URL, flags: UInt32 = 0) throws {
        if let injected = observer?.record(.rename(from: source.path, to: destination.path, flags: flags)) {
            throw posixError(injected)
        }
        let result = retryingEINTR {
            source.path.withCString { sourcePath in
                destination.path.withCString { destinationPath in
                    renameatx_np(AT_FDCWD, sourcePath, AT_FDCWD, destinationPath, flags)
                }
            }
        }
        guard result.status == 0 else { throw posixError(result.errorCode) }
    }

    /// Moves `source` only if `destination` does not exist, as one kernel step.
    package static func renameExclusively(_ source: URL, to destination: URL) throws {
        try rename(source, to: destination, flags: UInt32(RENAME_EXCL))
    }

    /// Exchanges two existing paths as one kernel step; neither name is ever
    /// absent.
    package static func swap(_ first: URL, _ second: URL) throws {
        try rename(first, to: second, flags: UInt32(RENAME_SWAP))
    }

    // MARK: Atomic file replacement

    /// Replaces `destination` without ever exposing a partial file:
    /// 1. create an exclusive, no-follow temporary sibling with the final mode,
    /// 2. let `prepare` adjust the open descriptor (for example strip ACLs)
    ///    before any byte is written,
    /// 3. write and synchronize the temporary file,
    /// 4. rename it over the destination,
    /// 5. fully synchronize the parent directory.
    ///
    /// Step 3 is a barrier: it only has to order the data before the rename.
    /// Step 5 is a full sync, which also flushes the data written in step 3.
    /// Any failure before the rename removes the temporary file and leaves the
    /// destination untouched.
    package static func writeAtomically(
        _ data: Data,
        to destination: URL,
        permissions: mode_t = 0o644,
        temporaryPrefix: String = ".jgv-atomic-",
        prepare: (Int32) throws -> Void = { _ in }
    ) throws {
        let directory = destination.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent("\(temporaryPrefix)\(UUID().uuidString).tmp")
        let descriptor = try openDescriptor(
            temporary.path,
            O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC,
            permissions
        )
        var renamed = false
        defer {
            if !renamed { _ = temporary.path.withCString { Darwin.unlink($0) } }
        }
        do {
            defer { _ = Darwin.close(descriptor) }
            // `open` applies the umask; set the exact requested mode.
            let modeResult = retryingEINTR { Darwin.fchmod(descriptor, permissions) }
            guard modeResult.status == 0 else { throw posixError(modeResult.errorCode) }
            try prepare(descriptor)
            try writeAll(data, to: descriptor)
            try synchronize(descriptor: descriptor, path: temporary.path, level: .barrier)
        }
        try rename(temporary, to: destination)
        renamed = true
        try synchronize(directory, level: .full)
    }

    package static func writeAll(_ data: Data, to descriptor: Int32) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(descriptor, base + offset, buffer.count - offset)
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw posixError(code)
                }
                offset += written
            }
        }
    }

    package static func openDescriptor(_ path: String, _ flags: Int32, _ mode: mode_t = 0) throws -> Int32 {
        while true {
            let descriptor = path.withCString { Darwin.open($0, flags, mode) }
            if descriptor >= 0 { return descriptor }
            let code = errno
            if code == EINTR { continue }
            throw posixError(code)
        }
    }

    // MARK: Copying

    package struct CopyFailure: Error, Equatable {
        package let relativePath: String
        /// `ELOOP` for a link, `EFTYPE` for anything but a regular file or
        /// folder, otherwise the failing call's errno.
        package let code: Int32
    }

    /// Creates `destinationRoot` (which must not exist) and copies exactly the
    /// listed regular files into it, creating intermediate folders as needed.
    ///
    /// Every component below `sourceRoot` is opened relative to its parent
    /// with `O_NOFOLLOW`, so a link anywhere along a path fails with `ELOOP`
    /// instead of being followed, and FIFOs or devices fail with `EFTYPE`
    /// without blocking. Files are cloned on APFS and byte-copied elsewhere;
    /// copies get mode 0644 and folders 0755.
    package static func copyRegularFiles(
        _ relativePaths: [String],
        from sourceRoot: URL,
        into destinationRoot: URL,
        cancellationCheck: () throws -> Void
    ) throws {
        let made = destinationRoot.path.withCString { Darwin.mkdir($0, 0o755) }
        guard made == 0 else { throw CopyFailure(relativePath: "", code: errno) }
        let sourceDirectory = try copyStep("") {
            try openDescriptor(sourceRoot.path, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
        }
        defer { _ = Darwin.close(sourceDirectory) }
        let destinationDirectory = try copyStep("") {
            try openDescriptor(destinationRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        defer { _ = Darwin.close(destinationDirectory) }

        for relativePath in relativePaths {
            try cancellationCheck()
            let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard let fileName = components.last,
                  !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw CopyFailure(relativePath: relativePath, code: EINVAL)
            }
            var opened: [Int32] = []
            defer { opened.forEach { _ = Darwin.close($0) } }
            var sourceParent = sourceDirectory
            var destinationParent = destinationDirectory
            for component in components.dropLast() {
                sourceParent = try copyStep(relativePath) {
                    try openChild(component, in: sourceParent, flags: O_RDONLY | O_DIRECTORY)
                }
                opened.append(sourceParent)
                let created = component.withCString { Darwin.mkdirat(destinationParent, $0, 0o755) }
                guard created == 0 || errno == EEXIST else {
                    throw CopyFailure(relativePath: relativePath, code: errno)
                }
                destinationParent = try copyStep(relativePath) {
                    try openChild(component, in: destinationParent, flags: O_RDONLY | O_DIRECTORY)
                }
                opened.append(destinationParent)
            }

            let sourceFile = try copyStep(relativePath) {
                try openChild(fileName, in: sourceParent, flags: O_RDONLY)
            }
            opened.append(sourceFile)
            var status = stat()
            guard Darwin.fstat(sourceFile, &status) == 0 else {
                throw CopyFailure(relativePath: relativePath, code: errno)
            }
            guard status.st_mode & S_IFMT == S_IFREG else {
                throw CopyFailure(relativePath: relativePath, code: EFTYPE)
            }
            try copyStep(relativePath) {
                try cloneOrCopy(
                    sourceFile,
                    into: destinationParent,
                    name: fileName,
                    cancellationCheck: cancellationCheck
                )
            }
        }
    }

    private static func copyStep<T>(_ relativePath: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as POSIXError {
            throw CopyFailure(relativePath: relativePath, code: error.code.rawValue)
        }
    }

    /// Opens one path component without following links. `O_NONBLOCK` keeps a
    /// FIFO from blocking the open; it has no effect on regular files.
    private static func openChild(_ name: String, in parent: Int32, flags: Int32) throws -> Int32 {
        while true {
            let descriptor = name.withCString {
                Darwin.openat(parent, $0, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
            if descriptor >= 0 { return descriptor }
            let code = errno
            if code == EINTR { continue }
            throw posixError(code)
        }
    }

    private static func cloneOrCopy(
        _ sourceFile: Int32,
        into directory: Int32,
        name: String,
        cancellationCheck: () throws -> Void
    ) throws {
        let cloned = name.withCString {
            fclonefileat(sourceFile, directory, $0, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY))
        }
        if cloned == 0 {
            let modeSet = name.withCString { Darwin.fchmodat(directory, $0, 0o644, AT_SYMLINK_NOFOLLOW) }
            guard modeSet == 0 else { throw posixError(errno) }
            return
        }
        let cloneError = errno
        guard cloneError == ENOTSUP || cloneError == EXDEV || cloneError == EPERM else {
            throw posixError(cloneError)
        }

        let destination = try name.withCString { path -> Int32 in
            let descriptor = Darwin.openat(directory, path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard descriptor >= 0 else { throw posixError(errno) }
            return descriptor
        }
        defer { _ = Darwin.close(destination) }
        let modeResult = retryingEINTR { Darwin.fchmod(destination, 0o644) }
        guard modeResult.status == 0 else { throw posixError(modeResult.errorCode) }
        var buffer = [UInt8](repeating: 0, count: 4 * 1_024 * 1_024)
        while true {
            try cancellationCheck()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(sourceFile, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw posixError(errno)
            }
            if count == 0 { return }
            try writeAll(Data(buffer[0..<count]), to: destination)
        }
    }

    // MARK: Tree inspection

    package struct TreeEntry: Sendable {
        package enum Kind: Sendable, Equatable {
            case regularFile
            case directory
            case symbolicLink
            /// FIFOs, sockets, and device nodes.
            case special
        }

        package let relativePath: String
        package let kind: Kind
        package let logicalBytes: Int64
    }

    /// Visits every entry below `root` with `lstat` semantics: hidden names
    /// are included, symbolic links are reported and never followed, and the
    /// walk does not cross into other mounted volumes. The root itself is not
    /// reported and, if it is a link the user chose, is followed. Directories
    /// are reported before their contents.
    package static func walkTree(at root: URL, _ visit: (TreeEntry) throws -> Void) throws {
        guard let rootPath = strdup(root.path) else { throw posixError(ENOMEM) }
        defer { free(rootPath) }
        let arguments: [UnsafeMutablePointer<CChar>?] = [rootPath, nil]
        guard let stream = fts_open(arguments, FTS_PHYSICAL | FTS_COMFOLLOW | FTS_NOCHDIR | FTS_XDEV, nil) else {
            throw posixError(errno)
        }
        defer { fts_close(stream) }
        let prefixLength = root.path.utf8.count + (root.path.hasSuffix("/") ? 0 : 1)

        while true {
            errno = 0
            guard let entry = fts_read(stream) else {
                let code = errno
                if code != 0 { throw posixError(code) }
                return
            }
            let info = Int32(entry.pointee.fts_info)
            if info == FTS_DP { continue }
            if info == FTS_DNR || info == FTS_ERR || info == FTS_NS || info == FTS_DC {
                throw posixError(entry.pointee.fts_errno != 0 ? entry.pointee.fts_errno : EIO)
            }
            guard entry.pointee.fts_level > 0 else { continue }

            let kind: TreeEntry.Kind
            switch info {
            case FTS_F: kind = .regularFile
            case FTS_D: kind = .directory
            case FTS_SL, FTS_SLNONE: kind = .symbolicLink
            default: kind = .special
            }
            let fullPath = String(cString: entry.pointee.fts_path)
            let relativePath = String(decoding: fullPath.utf8.dropFirst(prefixLength), as: UTF8.self)
            let logical = entry.pointee.fts_statp.map { Int64($0.pointee.st_size) } ?? 0
            try visit(TreeEntry(relativePath: relativePath, kind: kind, logicalBytes: logical))
        }
    }
}

/// A `flock(2)` advisory lock held on a dedicated lock file. The lock is tied
/// to this object's open file description: it is released by `release()`,
/// by deinitialization, or by process exit, whichever comes first.
package final class AdvisoryFileLock: @unchecked Sendable {
    package enum AcquisitionError: Error, Equatable {
        case cannotOpen(Int32)
        /// Another open file description holds the lock (non-blocking mode).
        case contended
        case cannotLock(Int32)

        package var systemMessage: String {
            switch self {
            case .cannotOpen(let code), .cannotLock(let code):
                return String(cString: strerror(code))
            case .contended:
                return String(cString: strerror(EWOULDBLOCK))
            }
        }
    }

    package let fileURL: URL
    private let stateLock = NSLock()
    private var descriptor: Int32

    private init(fileURL: URL, descriptor: Int32) {
        self.fileURL = fileURL
        self.descriptor = descriptor
    }

    deinit { release() }

    /// Opens (creating with mode 0600 if needed) and exclusively locks
    /// `fileURL`. The parent directory must already exist.
    package static func acquire(at fileURL: URL, blocking: Bool) throws -> AdvisoryFileLock {
        let descriptor: Int32
        do {
            descriptor = try DurableFileSystem.openDescriptor(
                fileURL.path,
                O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
                S_IRUSR | S_IWUSR
            )
        } catch let error as POSIXError {
            throw AcquisitionError.cannotOpen(error.code.rawValue)
        }
        let operation = blocking ? LOCK_EX : LOCK_EX | LOCK_NB
        let result = DurableFileSystem.retryingEINTR {
            jgvSystemFlock(descriptor, operation)
        }
        guard result.status == 0 else {
            _ = Darwin.close(descriptor)
            if result.errorCode == EWOULDBLOCK || result.errorCode == EAGAIN {
                throw AcquisitionError.contended
            }
            throw AcquisitionError.cannotLock(result.errorCode)
        }
        return AdvisoryFileLock(fileURL: fileURL, descriptor: descriptor)
    }

    package var isHeld: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return descriptor >= 0
    }

    package func release() {
        stateLock.lock()
        let descriptorToClose = descriptor
        descriptor = -1
        stateLock.unlock()
        guard descriptorToClose >= 0 else { return }
        _ = jgvSystemFlock(descriptorToClose, LOCK_UN)
        _ = Darwin.close(descriptorToClose)
    }
}
