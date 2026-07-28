import CryptoKit
import Darwin
import Foundation

@_silgen_name("flock")
private func jgvInstallerSystemFlock(_ descriptor: Int32, _ operation: Int32) -> Int32

public struct GenerativeModelInstallProgress: Sendable, Equatable {
    public let fraction: Double
    public let stage: String
    public let detail: String

    public init(fraction: Double, stage: String, detail: String) {
        self.fraction = fraction
        self.stage = stage
        self.detail = detail
    }
}

public struct GenerativeModelInstallResult: Sendable, Equatable {
    public let installedURL: URL
    public let backupURL: URL?
    public let wasAlreadyInstalled: Bool
    public let warning: String?

    public init(
        installedURL: URL,
        backupURL: URL?,
        wasAlreadyInstalled: Bool,
        warning: String? = nil
    ) {
        self.installedURL = installedURL
        self.backupURL = backupURL
        self.wasAlreadyInstalled = wasAlreadyInstalled
        self.warning = warning
    }
}

public enum GenerativeModelInstallError: LocalizedError, Equatable {
    case installationInProgress
    case unsupportedSource
    case unsafeArchivePath(String)
    case bundleNotFound
    case incompleteBundle(String)
    case checksumMismatch(String)
    case symbolicLink(String)
    case archiveListingTooLarge
    case oversizedArchive(Int64)
    case insufficientDiskSpace(required: Int64, available: Int64)
    case installationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .installationInProgress:
            return "已有一个模型安装任务正在进行，请等待完成或先取消"
        case .unsupportedSource:
            return "请选择 JiGuang-VOSR-CoreML.zip 或已解压的完整模型目录"
        case .unsafeArchivePath(let path):
            return "模型 ZIP 含有不安全路径：\(path)"
        case .bundleNotFound:
            return "模型包中没有找到 models/vosr-coreml"
        case .incompleteBundle(let path):
            return "模型包不完整：缺少或损坏 \(path)"
        case .checksumMismatch(let path):
            return "模型校验失败：\(path) 的 SHA-256 不匹配"
        case .symbolicLink(let path):
            return "模型包包含不允许的符号链接：\(path)"
        case .archiveListingTooLarge:
            return "模型 ZIP 文件条目异常多，已拒绝安装"
        case .oversizedArchive(let bytes):
            return String(format: "模型 ZIP 解压后体积异常（%.2f GB），已拒绝安装", Double(bytes) / 1_000_000_000)
        case .insufficientDiskSpace(let required, let available):
            let neededGB = Double(required) / 1_000_000_000
            let availableGB = Double(available) / 1_000_000_000
            return String(format: "安装空间不足：至少需要 %.1f GB，当前可用 %.1f GB", neededGB, availableGB)
        case .installationFailed(let reason):
            return "模型安装失败：\(reason)"
        }
    }
}

public final class GenerativeModelInstaller: @unchecked Sendable {
    public typealias ProgressHandler = @Sendable (GenerativeModelInstallProgress) -> Void

    private static let maximumArchiveListingBytes = 8 * 1_024 * 1_024
    private static let stagingPrefix = ".vosr-coreml-stage-"
    private static let exchangeMarkerPrefix = ".jgv-vosr-swap-"
    private static let destinationLockName = ".jgv-vosr-install.lock"

    private static func zeroReturningSystemCallRetryingEINTR(
        operation: () -> Int32,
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

    private final class DestinationInstallationLock: @unchecked Sendable {
        private let releaseLock = NSLock()
        private var descriptor: Int32

        private init(descriptor: Int32) {
            self.descriptor = descriptor
        }

        static func acquire(for destination: URL) throws -> DestinationInstallationLock {
            let parent = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let lockURL = parent.appendingPathComponent(GenerativeModelInstaller.destinationLockName)
            let descriptor = lockURL.path.withCString { path in
                Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
            }
            guard descriptor >= 0 else {
                let code = errno
                throw GenerativeModelInstallError.installationFailed(
                    "无法打开模型安装锁：\(String(cString: strerror(code)))"
                )
            }
            let lockResult = GenerativeModelInstaller.zeroReturningSystemCallRetryingEINTR {
                jgvInstallerSystemFlock(descriptor, LOCK_EX | LOCK_NB)
            }
            guard lockResult.status == 0 else {
                let code = lockResult.errorCode
                _ = Darwin.close(descriptor)
                if code == EWOULDBLOCK || code == EAGAIN {
                    throw GenerativeModelInstallError.installationInProgress
                }
                throw GenerativeModelInstallError.installationFailed(
                    "无法锁定模型安装目录：\(String(cString: strerror(code)))"
                )
            }
            return DestinationInstallationLock(descriptor: descriptor)
        }

        func release() {
            releaseLock.lock()
            let descriptorToClose = descriptor
            descriptor = -1
            releaseLock.unlock()
            guard descriptorToClose >= 0 else { return }
            _ = jgvInstallerSystemFlock(descriptorToClose, LOCK_UN)
            _ = Darwin.close(descriptorToClose)
        }

        deinit { release() }
    }

    /// Cancellation is linearized against the atomic destination exchange.
    /// Preparation remains cancellable, including a detached copy or checksum
    /// pass. Once `beginCommit()` wins the lock, cancellation is intentionally
    /// ignored so callers can never be told that an already-replaced model was
    /// cancelled.
    private final class InstallationCancellationState: @unchecked Sendable {
        private enum Phase {
            case preparing
            case committing
            case finished
        }

        private let lock = NSLock()
        private var phase: Phase = .preparing
        private var cancellationRequested = false

        @discardableResult
        func requestCancellation() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard phase == .preparing else { return false }
            cancellationRequested = true
            return true
        }

        func checkCancellation() throws {
            lock.lock()
            let shouldCancel = phase == .preparing && cancellationRequested
            lock.unlock()
            if shouldCancel { throw CancellationError() }
        }

        func beginCommit() throws {
            lock.lock()
            defer { lock.unlock() }
            guard phase == .preparing else {
                throw GenerativeModelInstallError.installationFailed("模型安装事务状态异常")
            }
            guard !cancellationRequested else { throw CancellationError() }
            phase = .committing
        }

        func completeWithoutCommit() throws {
            lock.lock()
            defer { lock.unlock() }
            guard phase == .preparing else {
                throw GenerativeModelInstallError.installationFailed("模型安装事务状态异常")
            }
            guard !cancellationRequested else { throw CancellationError() }
            phase = .finished
        }

        func finishCommit() {
            lock.lock()
            phase = .finished
            lock.unlock()
        }
    }

    private typealias CancellationCheck = @Sendable () throws -> Void
    private typealias BundleValidator = @Sendable (URL, CancellationCheck) throws -> Void

    private struct InstallationTestHooks: Sendable {
        let afterStagingValidated: (@Sendable () -> Void)?
        let afterCommitStarted: (@Sendable () -> Void)?
        let afterAtomicExchange: (@Sendable () throws -> Void)?

        static let none = InstallationTestHooks(
            afterStagingValidated: nil,
            afterCommitStarted: nil,
            afterAtomicExchange: nil
        )
    }

    private struct InstallationFileOperations: Sendable {
        let atomicSwap: @Sendable (URL, URL) throws -> Void
        let exclusiveRename: @Sendable (URL, URL) throws -> Void
        let synchronizeDirectory: @Sendable (URL) throws -> Void

        static let system = InstallationFileOperations(
            atomicSwap: { try GenerativeModelInstaller.atomicSwap($0, $1) },
            exclusiveRename: { try GenerativeModelInstaller.exclusiveRename($0, $1) },
            synchronizeDirectory: { try GenerativeModelInstaller.synchronizeDirectory(at: $0) }
        )
    }

    private final class DirectorySyncFailureInjector: @unchecked Sendable {
        private let lock = NSLock()
        private let parent: URL
        private let failingParentSyncOrdinal: Int
        private var parentSyncCount = 0

        init(parent: URL, failingParentSyncOrdinal: Int) {
            self.parent = parent.standardizedFileURL
            self.failingParentSyncOrdinal = failingParentSyncOrdinal
        }

        func synchronize(_ directory: URL) throws {
            let shouldFail: Bool
            lock.lock()
            if directory.standardizedFileURL == parent {
                parentSyncCount += 1
                shouldFail = parentSyncCount == failingParentSyncOrdinal
            } else {
                shouldFail = false
            }
            lock.unlock()

            if shouldFail {
                throw GenerativeModelInstallError.installationFailed("自测注入父目录持久化失败")
            }
            try GenerativeModelInstaller.synchronizeDirectory(at: directory)
        }
    }

    private final class AtomicSwapFailureInjector: @unchecked Sendable {
        private let lock = NSLock()
        private let failingSwapOrdinal: Int
        private var swapCount = 0

        init(failingSwapOrdinal: Int) {
            self.failingSwapOrdinal = failingSwapOrdinal
        }

        func swap(_ first: URL, _ second: URL) throws {
            let shouldFail: Bool
            lock.lock()
            swapCount += 1
            shouldFail = swapCount == failingSwapOrdinal
            lock.unlock()

            if shouldFail {
                throw GenerativeModelInstallError.installationFailed("自测注入原子回滚失败")
            }
            try GenerativeModelInstaller.atomicSwap(first, second)
        }
    }

    package enum CancellationTestPoint: Sendable {
        case beforeCommit
        case afterCommitStarted
    }

    package struct CancellationTestOutcome: Sendable {
        package let result: GenerativeModelInstallResult
        package let cancellationWasAccepted: Bool
    }

    /// Verifies the shared retry primitive used by flock, renameatx_np, and
    /// fsync without relying on nondeterministic delivery of a Unix signal.
    package static func interruptedSystemCallAttemptCountForTest(
        interruptionCount: Int
    ) -> Int {
        guard interruptionCount >= 0 else { return -1 }
        var attempts = 0
        let result = zeroReturningSystemCallRetryingEINTR(
            operation: {
                attempts += 1
                return attempts <= interruptionCount ? -1 : 0
            },
            errorCode: { EINTR }
        )
        return result.status == 0 ? attempts : -1
    }

    private struct Artifact: Sendable {
        let relativePath: String
        let bytes: Int64
        let sha256: String
    }

    private static let artifacts: [Artifact] = [
        Artifact(
            relativePath: "VOSRDINOv2BLayer8.mlmodelc/analytics/coremldata.bin",
            bytes: 243,
            sha256: "7821042a6863b9aef41c7f099f6cfe499a8131a83ade167684572d0064771496"
        ),
        Artifact(
            relativePath: "VOSRDINOv2BLayer8.mlmodelc/coremldata.bin",
            bytes: 458,
            sha256: "ddbf03219a443a964af5f58a6c1f93edfd24b616f0f0b80062cdce9be14aa035"
        ),
        Artifact(
            relativePath: "VOSRDINOv2BLayer8.mlmodelc/model.mil",
            bytes: 114_832,
            sha256: "34fe5b3e96c7b2ba2bfbca66b6f9565f39116c8fd604d24f2af0b332d503976b"
        ),
        Artifact(
            relativePath: "VOSRDINOv2BLayer8.mlmodelc/weights/weight.bin",
            bytes: 130_098_368,
            sha256: "0648cee5209431fff4db96254b99a32c48e347139c09f11d959c4eb1830fb4b0"
        ),
        Artifact(
            relativePath: "VOSRDiT05BOneStep.mlmodelc/analytics/coremldata.bin",
            bytes: 243,
            sha256: "2cf0aaa67644573b57411bfbe389477927dc11c9e27a130e2183d7d5c63ec01a"
        ),
        Artifact(
            relativePath: "VOSRDiT05BOneStep.mlmodelc/coremldata.bin",
            bytes: 512,
            sha256: "d067dfd1fd9d8b7c3a74d755c5dd02adb925212392c5cf803de6a06c36ee7f11"
        ),
        Artifact(
            relativePath: "VOSRDiT05BOneStep.mlmodelc/model.mil",
            bytes: 1_142_534,
            sha256: "9ff2247ec59b86e1b58651fad82b9af415a89e953e6530d2b85b016f9dfe5890"
        ),
        Artifact(
            relativePath: "VOSRDiT05BOneStep.mlmodelc/weights/weight.bin",
            bytes: 487_970_624,
            sha256: "85666f9adf9c6873ca82beeb0b09baf6716f969f08d0426c6d9b621074adde0d"
        ),
        Artifact(
            relativePath: "VOSRLightDecoderExport.mlmodelc/analytics/coremldata.bin",
            bytes: 243,
            sha256: "fcf653834ef04457bad45fd8867643ff9c177872f7cf7f95f7c9ee0af4784634"
        ),
        Artifact(
            relativePath: "VOSRLightDecoderExport.mlmodelc/coremldata.bin",
            bytes: 379,
            sha256: "3d998f39efcee9a50be06d1df835dd52614575c412e6bfc9d849b0fcbfb0c746"
        ),
        Artifact(
            relativePath: "VOSRLightDecoderExport.mlmodelc/model.mil",
            bytes: 187_900,
            sha256: "dcd9107c3c84bdc7ff89422cdf1817c400696fe86e6e31107484ba1b5b4f12c0"
        ),
        Artifact(
            relativePath: "VOSRLightDecoderExport.mlmodelc/weights/weight.bin",
            bytes: 26_028_032,
            sha256: "770c826f5033f29680023153920f5c9001dc2d624666c4020106fa6836601970"
        ),
        Artifact(
            relativePath: "VOSRSD2Encoder.mlmodelc/analytics/coremldata.bin",
            bytes: 243,
            sha256: "81edc544b2765edab81240e2a2785e2d9cf6e94913d1b9497f673359cea268a9"
        ),
        Artifact(
            relativePath: "VOSRSD2Encoder.mlmodelc/coremldata.bin",
            bytes: 485,
            sha256: "0e1793dac5945da26033022cd1c427e9051008c39240db8ee01c1563d6cd3d94"
        ),
        Artifact(
            relativePath: "VOSRSD2Encoder.mlmodelc/model.mil",
            bytes: 150_482,
            sha256: "2992e4fc17e1071f1f5be8be969c6d73eac85f5e3d03123814899ddc306f2d95"
        ),
        Artifact(
            relativePath: "VOSRSD2Encoder.mlmodelc/weights/weight.bin",
            bytes: 68_338_112,
            sha256: "71bf826e5ee1b455462aff0b34e3a469f5f58955ae715708962b1d81db92dc64"
        ),
    ]

    private static let requiredNotices = [
        "VOSR-COREML-README.md",
        "VOSR-COREML-MANIFEST.json",
        "VOSR-DINOV2-APACHE-2.0.txt",
        "STABLE-DIFFUSION-2.1-OPENRAIL++-M.txt",
    ]

    private let runner: ProcessRunner
    private let activeInstallationLock = NSLock()
    private var activeInstallation: InstallationCancellationState?

    public init(runner: ProcessRunner = ProcessRunner()) {
        self.runner = runner
    }

    public static var defaultDestinationURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("JiGuang Vision Mac", isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent("vosr-coreml", isDirectory: true)
    }

    public static var expectedArtifactCount: Int { artifacts.count }

    public func cancel() {
        activeInstallationLock.lock()
        defer { activeInstallationLock.unlock() }
        if activeInstallation?.requestCancellation() == true {
            runner.cancel()
        }
    }

    public func install(
        from source: URL,
        destination: URL = GenerativeModelInstaller.defaultDestinationURL,
        progress: @escaping ProgressHandler
    ) async throws -> GenerativeModelInstallResult {
        try await withExclusiveInstallation { [self] cancellation in
            let destinationLock = try DestinationInstallationLock.acquire(for: destination)
            defer { destinationLock.release() }
            return try await performInstall(
                from: source,
                destination: destination,
                cancellation: cancellation,
                progress: progress
            )
        }
    }

    private func withExclusiveInstallation<Result: Sendable>(
        _ operation: @escaping @Sendable (InstallationCancellationState) async throws -> Result
    ) async throws -> Result {
        let cancellation = InstallationCancellationState()
        guard registerActiveInstallation(cancellation) else {
            throw GenerativeModelInstallError.installationInProgress
        }
        defer { unregisterActiveInstallation(cancellation) }

        return try await withTaskCancellationHandler {
            try await operation(cancellation)
        } onCancel: { [self] in
            cancelActiveInstallation(cancellation)
        }
    }

    private func performInstall(
        from source: URL,
        destination: URL,
        cancellation: InstallationCancellationState,
        progress: @escaping ProgressHandler,
        operations: InstallationFileOperations = .system
    ) async throws -> GenerativeModelInstallResult {
        try Self.checkCancellation(cancellation)
        let destinationParent = destination.deletingLastPathComponent()
        do {
            // The destination lock is already held. This must precede recovery,
            // source inspection, and both already-installed fast paths so a
            // rename/swap from a previous failed durability attempt cannot be
            // mistaken for a stable terminal state.
            try operations.synchronizeDirectory(destinationParent)
        } catch {
            throw GenerativeModelInstallError.installationFailed(
                "进入安装前无法持久化模型父目录，未执行恢复或快速返回：\(error.localizedDescription)"
            )
        }
        _ = try Self.recoverInterruptedAtomicExchanges(
            at: destination,
            operations: operations
        )
        try Self.checkCancellation(cancellation)
        let fileValues = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        var temporaryRoot: URL?
        defer {
            if let temporaryRoot { try? FileManager.default.removeItem(at: temporaryRoot) }
        }

        let searchRoot: URL
        if fileValues.isDirectory == true {
            progress(.init(fraction: 0.04, stage: "读取模型目录", detail: source.lastPathComponent))
            searchRoot = source
        } else if fileValues.isRegularFile == true, source.pathExtension.lowercased() == "zip" {
            progress(.init(fraction: 0.02, stage: "检查模型 ZIP", detail: "验证压缩包路径安全性"))
            let listing = try await runner.run(
                executable: URL(fileURLWithPath: "/usr/bin/unzip"),
                arguments: ["-Z1", source.path],
                maximumCapturedOutputBytes: Self.maximumArchiveListingBytes
            )
            guard !ProcessRunner.capturedOutputWasTruncated(listing) else {
                throw GenerativeModelInstallError.archiveListingTooLarge
            }
            if let unsafe = Self.firstUnsafeArchivePath(in: listing) {
                throw GenerativeModelInstallError.unsafeArchivePath(unsafe)
            }
            let metadata = try await runner.run(
                executable: URL(fileURLWithPath: "/usr/bin/unzip"),
                arguments: ["-Zl", source.path],
                maximumCapturedOutputBytes: Self.maximumArchiveListingBytes
            )
            guard !ProcessRunner.capturedOutputWasTruncated(metadata) else {
                throw GenerativeModelInstallError.archiveListingTooLarge
            }
            if let link = Self.firstSymbolicLink(in: metadata) {
                throw GenerativeModelInstallError.symbolicLink(link)
            }
            let expandedBytes = Self.archiveExpandedBytes(in: metadata)
            guard expandedBytes > 0, expandedBytes <= 1_000_000_000 else {
                throw GenerativeModelInstallError.oversizedArchive(expandedBytes)
            }
            try Self.checkCancellation(cancellation)
            let expanded = FileManager.default.temporaryDirectory
                .appendingPathComponent("jgv-vosr-install-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: expanded, withIntermediateDirectories: true)
            temporaryRoot = expanded
            progress(.init(fraction: 0.08, stage: "解压模型包", detail: "约 624 MB，请稍候"))
            _ = try await runner.run(
                executable: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: ["-x", "-k", source.path, expanded.path],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
            )
            searchRoot = expanded
        } else {
            throw GenerativeModelInstallError.unsupportedSource
        }

        try Self.checkCancellation(cancellation)
        guard let bundleRoot = Self.resolveBundleRoot(in: searchRoot) else {
            throw GenerativeModelInstallError.bundleNotFound
        }
        progress(.init(fraction: 0.28, stage: "校验模型", detail: "核对 16 个 Core ML 文件的大小与 SHA-256"))
        try await Task.detached(priority: .userInitiated) {
            try cancellation.checkCancellation()
            try Self.validateBundle(
                at: bundleRoot,
                cancellationCheck: { try cancellation.checkCancellation() }
            )
        }.value
        try Self.checkCancellation(cancellation)

        if bundleRoot.standardizedFileURL == destination.standardizedFileURL {
            return try Self.completeAlreadyInstalled(
                at: destination,
                cancellation: cancellation,
                progress: progress
            )
        }
        let destinationIsValid = await Task.detached(priority: .userInitiated) {
            do {
                try cancellation.checkCancellation()
                try Self.validateBundle(
                    at: destination,
                    cancellationCheck: { try cancellation.checkCancellation() }
                )
                return true
            } catch {
                return false
            }
        }.value
        try Self.checkCancellation(cancellation)
        if destinationIsValid {
            return try Self.completeAlreadyInstalled(
                at: destination,
                cancellation: cancellation,
                progress: progress
            )
        }

        progress(.init(fraction: 0.55, stage: "检查安装空间", detail: "为原子替换保留安全余量"))
        let requiredBytes = Self.artifacts.reduce(Int64(256_000_000)) { $0 + $1.bytes }
        try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        let available = try destinationParent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard available >= requiredBytes else {
            throw GenerativeModelInstallError.insufficientDiskSpace(required: requiredBytes, available: available)
        }
        try Self.checkCancellation(cancellation)

        progress(.init(fraction: 0.62, stage: "安装 Core ML 模型", detail: "复制到 Application Support 暂存目录"))
        let result = try await Task.detached(priority: .userInitiated) {
            try Self.installValidatedBundle(
                from: bundleRoot,
                to: destination,
                cancellation: cancellation,
                validator: { root, cancellationCheck in
                    try Self.validateBundle(at: root, cancellationCheck: cancellationCheck)
                },
                hooks: .none,
                operations: operations
            )
        }.value
        progress(.init(fraction: 0.94, stage: "安装后复核", detail: "再次验证完整模型包"))
        // The destination has already crossed the non-interruptible commit
        // boundary. Revalidation must complete even if the caller cancelled
        // while the atomic exchange was in flight.
        try await Task.detached(priority: .userInitiated) {
            try Self.validateCommittedInstallation(result: result) { installedURL in
                try Self.validateBundle(at: installedURL, cancellationCheck: {})
            }
        }.value
        if let warning = result.warning {
            progress(.init(fraction: 1, stage: "模型安装完成（有警告）", detail: warning))
        } else {
            progress(.init(fraction: 1, stage: "模型安装完成", detail: destination.path))
        }
        return result
    }

    private static func checkCancellation(_ cancellation: InstallationCancellationState) throws {
        try Task.checkCancellation()
        try cancellation.checkCancellation()
    }

    private static func completeWithoutCommit(
        _ cancellation: InstallationCancellationState
    ) throws {
        try Task.checkCancellation()
        try cancellation.completeWithoutCommit()
    }

    private static func completeAlreadyInstalled(
        at destination: URL,
        cancellation: InstallationCancellationState,
        progress: ProgressHandler
    ) throws -> GenerativeModelInstallResult {
        try completeWithoutCommit(cancellation)
        progress(.init(fraction: 1, stage: "模型已安装", detail: "现有模型与所选模型包完全一致"))
        return GenerativeModelInstallResult(
            installedURL: destination,
            backupURL: nil,
            wasAlreadyInstalled: true
        )
    }

    @discardableResult
    private func registerActiveInstallation(
        _ cancellation: InstallationCancellationState
    ) -> Bool {
        activeInstallationLock.lock()
        defer { activeInstallationLock.unlock() }
        guard activeInstallation == nil else { return false }
        activeInstallation = cancellation
        return true
    }

    private func unregisterActiveInstallation(_ cancellation: InstallationCancellationState) {
        activeInstallationLock.lock()
        if activeInstallation === cancellation {
            activeInstallation = nil
        }
        activeInstallationLock.unlock()
    }

    private func cancelActiveInstallation(_ cancellation: InstallationCancellationState) {
        activeInstallationLock.lock()
        defer { activeInstallationLock.unlock() }
        guard activeInstallation === cancellation else { return }
        if cancellation.requestCancellation() {
            runner.cancel()
        }
    }

    public static func resolveBundleRoot(in root: URL) -> URL? {
        let candidates = [
            root,
            root.appendingPathComponent("models/vosr-coreml", isDirectory: true),
            root.appendingPathComponent("JiGuang-VOSR-CoreML/models/vosr-coreml", isDirectory: true),
            // Accept packages produced before the product rename.
            root.appendingPathComponent("SnowLeopard-VOSR-CoreML/models/vosr-coreml", isDirectory: true),
        ]
        return candidates.first { candidate in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(
                atPath: candidate.appendingPathComponent("VOSRSD2Encoder.mlmodelc", isDirectory: true).path,
                isDirectory: &isDirectory
            ) && isDirectory.boolValue
        }
    }

    public static func firstUnsafeArchivePath(in listing: String) -> String? {
        for original in listing.split(whereSeparator: \.isNewline).map(String.init) {
            let path = original.replacingOccurrences(of: "\\", with: "/")
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            if path.hasPrefix("/") || components.contains("..") || components.first?.contains(":") == true {
                return original
            }
        }
        return nil
    }

    public static func firstSymbolicLink(in metadataListing: String) -> String? {
        for line in metadataListing.split(whereSeparator: \.isNewline).map(String.init) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.first == "l" {
                return trimmed.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? "ZIP 中的符号链接"
            }
        }
        return nil
    }

    public static func archiveExpandedBytes(in metadataListing: String) -> Int64 {
        metadataListing.split(whereSeparator: \.isNewline).reduce(into: Int64(0)) { total, rawLine in
            let fields = rawLine.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4,
                  let permissions = fields.first,
                  ["-", "d", "l"].contains(permissions.first),
                  let bytes = Int64(fields[3]) else { return }
            total += bytes
        }
    }

    public static func validateBundle(at root: URL) throws {
        try validateBundle(at: root, cancellationCheck: { try Task.checkCancellation() })
    }

    private static func validateBundle(
        at root: URL,
        cancellationCheck: CancellationCheck
    ) throws {
        try cancellationCheck()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw GenerativeModelInstallError.bundleNotFound
        }
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw GenerativeModelInstallError.bundleNotFound
        }
        for case let url as URL in enumerator {
            try cancellationCheck()
            if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                throw GenerativeModelInstallError.symbolicLink(url.path.replacingOccurrences(of: root.path + "/", with: ""))
            }
        }
        for notice in requiredNotices {
            try cancellationCheck()
            let url = root.appendingPathComponent(notice)
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else {
                throw GenerativeModelInstallError.incompleteBundle(notice)
            }
        }
        for artifact in artifacts {
            try cancellationCheck()
            let url = root.appendingPathComponent(artifact.relativePath)
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, Int64(values?.fileSize ?? -1) == artifact.bytes else {
                throw GenerativeModelInstallError.incompleteBundle(artifact.relativePath)
            }
            guard try sha256(of: url, cancellationCheck: cancellationCheck) == artifact.sha256 else {
                throw GenerativeModelInstallError.checksumMismatch(artifact.relativePath)
            }
        }
    }

    private static func sha256(
        of url: URL,
        cancellationCheck: CancellationCheck
    ) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try cancellationCheck()
            guard let data = try handle.read(upToCount: 4 * 1_024 * 1_024), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validateCommittedInstallation(
        result: GenerativeModelInstallResult,
        validator: @Sendable (URL) throws -> Void
    ) throws {
        do {
            try validator(result.installedURL)
        } catch let validationError {
            let recoveryDetail: String
            do {
                recoveryDetail = try rollbackFailedCommittedInstallation(
                    destination: result.installedURL,
                    backup: result.backupURL
                )
            } catch let rollbackError {
                throw GenerativeModelInstallError.installationFailed(
                    "安装后复核失败，且自动回滚未完成：\(rollbackError.localizedDescription)。"
                        + "原始复核错误：\(validationError.localizedDescription)"
                )
            }
            throw GenerativeModelInstallError.installationFailed(
                "安装后复核失败；\(recoveryDetail)。原始复核错误：\(validationError.localizedDescription)"
            )
        }
    }

    private static func rollbackFailedCommittedInstallation(
        destination: URL,
        backup: URL?
    ) throws -> String {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let quarantine = parent.appendingPathComponent(
            ".vosr-coreml-failed-\(UUID().uuidString)",
            isDirectory: true
        )
        if let backup, manager.fileExists(atPath: backup.path) {
            if manager.fileExists(atPath: destination.path) {
                // The formal destination is never absent: the known-good old
                // model and failed new model exchange names in one kernel step.
                try atomicSwap(destination, backup)
                do {
                    try synchronizeDirectory(at: parent)
                } catch {
                    return "已原子恢复旧模型，但回滚目录持久化失败：\(error.localizedDescription)；"
                        + "失效新模型仍隔离在 \(backup.path)"
                }
            } else {
                try exclusiveRename(backup, destination)
                do {
                    try synchronizeDirectory(at: parent)
                } catch {
                    return "已恢复旧模型，但回滚目录持久化失败：\(error.localizedDescription)"
                }
                return "已恢复旧模型"
            }

            // After RENAME_SWAP the failed new model is isolated at the old
            // backup name. Moving/removing it cannot create a destination gap.
            do {
                try exclusiveRename(backup, quarantine)
                do {
                    try synchronizeDirectory(at: parent)
                } catch {
                    return "已原子恢复旧模型；失效新模型已隔离到 \(quarantine.path)，"
                        + "但隔离目录持久化失败：\(error.localizedDescription)"
                }
            } catch {
                return "已原子恢复旧模型；失效新模型仍隔离在 \(backup.path)，"
                    + "无法改名为隔离目录：\(error.localizedDescription)"
            }
            do {
                try manager.removeItem(at: quarantine)
                try synchronizeDirectory(at: parent)
                return "已原子恢复旧模型并移除失效新模型"
            } catch {
                return "已原子恢复旧模型；失效新模型仍隔离在 \(quarantine.path)："
                    + error.localizedDescription
            }
        }

        guard manager.fileExists(atPath: destination.path) else {
            return backup == nil
                ? "未保留失效的新模型，目标目录已不存在"
                : "旧模型备份和目标目录均已不存在"
        }
        // With no usable backup there is no old destination to restore. An
        // exclusive rename removes the failed model from the formal path
        // without risking overwrite of an existing quarantine.
        try exclusiveRename(destination, quarantine)
        do {
            try synchronizeDirectory(at: parent)
            return backup == nil
                ? "失效的新模型已隔离到 \(quarantine.path)"
                : "旧模型备份已不存在；失效的新模型已隔离到 \(quarantine.path)"
        } catch {
            return "失效的新模型已隔离到 \(quarantine.path)，但隔离目录持久化失败："
                + error.localizedDescription
        }
    }

    private static func atomicSwap(_ first: URL, _ second: URL) throws {
        try atomicRename(
            from: first,
            to: second,
            flags: UInt32(RENAME_SWAP),
            action: "原子交换新旧模型"
        )
    }

    private static func exclusiveRename(_ source: URL, _ destination: URL) throws {
        try atomicRename(
            from: source,
            to: destination,
            flags: UInt32(RENAME_EXCL),
            action: "排他移动模型目录"
        )
    }

    private static func atomicRename(
        from source: URL,
        to destination: URL,
        flags: UInt32,
        action: String
    ) throws {
        let renameResult = zeroReturningSystemCallRetryingEINTR {
            let status = source.path.withCString { sourcePath in
                destination.path.withCString { destinationPath in
                    renameatx_np(AT_FDCWD, sourcePath, AT_FDCWD, destinationPath, flags)
                }
            }
            return status
        }
        guard renameResult.status == 0 else {
            let message = String(cString: strerror(renameResult.errorCode))
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(renameResult.errorCode),
                userInfo: [NSLocalizedDescriptionKey: "\(action)失败：\(message)"]
            )
        }
    }

    private static func synchronizeTree(
        at root: URL,
        cancellationCheck: CancellationCheck
    ) throws {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        ) else {
            throw GenerativeModelInstallError.installationFailed("无法遍历模型暂存目录以持久化写入")
        }
        var directories: [URL] = []
        for case let url as URL in enumerator {
            try cancellationCheck()
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true {
                directories.append(url)
            } else if values.isRegularFile == true {
                try synchronizePath(at: url)
            }
        }
        for directory in directories.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            try cancellationCheck()
            try synchronizePath(at: directory)
        }
        try synchronizePath(at: root)
    }

    private static func synchronizeDirectory(at directory: URL) throws {
        try synchronizePath(at: directory)
    }

    private static func synchronizePath(at url: URL) throws {
        let descriptor = url.path.withCString { path in
            Darwin.open(path, O_RDONLY | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            let code = errno
            throw GenerativeModelInstallError.installationFailed(
                "无法打开待持久化的路径 \(url.path)：\(String(cString: strerror(code)))"
            )
        }
        defer { _ = Darwin.close(descriptor) }
        let syncResult = zeroReturningSystemCallRetryingEINTR {
            Darwin.fsync(descriptor)
        }
        guard syncResult.status == 0 else {
            throw GenerativeModelInstallError.installationFailed(
                "无法持久化路径 \(url.path)：\(String(cString: strerror(syncResult.errorCode)))"
            )
        }
    }

    private static func uniqueBackupURL(in parent: URL) -> URL {
        parent.appendingPathComponent(
            "vosr-coreml.previous.\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString)",
            isDirectory: true
        )
    }

    private static func markerName(for transactionID: String) -> String {
        exchangeMarkerPrefix + transactionID
    }

    private static func transactionID(fromMarkerName name: String) -> String? {
        guard name.hasPrefix(exchangeMarkerPrefix) else { return nil }
        let identifier = String(name.dropFirst(exchangeMarkerPrefix.count))
        guard UUID(uuidString: identifier) != nil else { return nil }
        return identifier
    }

    @discardableResult
    private static func createExchangeMarker(
        in staging: URL,
        transactionID: String
    ) throws -> URL {
        let marker = staging.appendingPathComponent(markerName(for: transactionID))
        let contents = Data("JiGuang Vision atomic model exchange \(transactionID)\n".utf8)
        guard FileManager.default.createFile(atPath: marker.path, contents: contents) else {
            throw GenerativeModelInstallError.installationFailed("无法创建模型交换恢复标记")
        }
        do {
            let handle = try FileHandle(forWritingTo: marker)
            defer { try? handle.close() }
            try handle.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: marker)
            throw error
        }
        return marker
    }

    @discardableResult
    private static func recoverInterruptedAtomicExchanges(
        at destination: URL,
        operations: InstallationFileOperations = .system
    ) throws -> [URL] {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        guard manager.fileExists(atPath: parent.path) else { return [] }

        let destinationEntries: [URL]
        if manager.fileExists(atPath: destination.path) {
            destinationEntries = try manager.contentsOfDirectory(
                at: destination,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]
            )
        } else {
            destinationEntries = []
        }
        let markers = destinationEntries.compactMap { marker -> (URL, String)? in
            guard let identifier = transactionID(fromMarkerName: marker.lastPathComponent) else { return nil }
            return (marker, identifier)
        }
        var recoveredBackups: [URL] = []
        for (marker, identifier) in markers {
            let staging = parent.appendingPathComponent(stagingPrefix + identifier, isDirectory: true)
            if manager.fileExists(atPath: staging.path) {
                let backup = uniqueBackupURL(in: parent)
                do {
                    try operations.exclusiveRename(staging, backup)
                } catch {
                    throw GenerativeModelInstallError.installationFailed(
                        "检测到已完成的原子模型交换；当前模型仍安全位于 \(destination.path)，"
                            + "但旧模型暂存目录 \(staging.path) 尚无法归档：\(error.localizedDescription)"
                    )
                }
                recoveredBackups.append(backup)
            }
            // This parent fsync is unconditional. A previous process may have
            // renamed staging to a backup and crashed before that rename became
            // durable. Removing the destination marker first would allow a later
            // power loss to resurrect staging, after which it could be mistaken
            // for an abandoned pre-swap copy and deleted.
            do {
                try operations.synchronizeDirectory(parent)
            } catch {
                throw GenerativeModelInstallError.installationFailed(
                    "检测到已完成的原子模型交换；当前模型仍安全位于 \(destination.path)，"
                        + "但父目录尚未持久化，已保留恢复标记等待重试：\(error.localizedDescription)"
                )
            }
            do {
                try manager.removeItem(at: marker)
                try operations.synchronizeDirectory(destination)
            } catch {
                // Keeping a stale marker is safe and makes cleanup retryable.
            }
        }

        let parentEntries = try manager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsSubdirectoryDescendants]
        )
        for staging in parentEntries where staging.lastPathComponent.hasPrefix(stagingPrefix) {
            let identifier = String(staging.lastPathComponent.dropFirst(stagingPrefix.count))
            guard UUID(uuidString: identifier) != nil else { continue }
            let destinationMarker = destination.appendingPathComponent(markerName(for: identifier))
            guard !manager.fileExists(atPath: destinationMarker.path) else { continue }
            // Recovery runs only while holding the destination flock. With the
            // staging tree and its parent synced before swap, an old destination
            // residue always has its marker at the formal destination. Any UUID
            // staging path without that marker is an abandoned pre-swap copy.
            do {
                try manager.removeItem(at: staging)
                try operations.synchronizeDirectory(parent)
            } catch {
                // It is safe to leave a pre-swap copy for the next recovery pass.
            }
        }
        return recoveredBackups
    }

    private static func installValidatedBundle(
        from source: URL,
        to destination: URL,
        cancellation: InstallationCancellationState,
        validator: BundleValidator,
        hooks: InstallationTestHooks,
        operations: InstallationFileOperations = .system
    ) throws -> GenerativeModelInstallResult {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let transactionID = UUID().uuidString
        let staging = parent.appendingPathComponent(stagingPrefix + transactionID, isDirectory: true)
        var backup: URL?
        var warning: String?
        var stagingContainsPreviousDestination = false
        func recordWarning(_ message: String) {
            warning = warning.map { $0 + "\n" + message } ?? message
        }
        defer {
            if !stagingContainsPreviousDestination, manager.fileExists(atPath: staging.path) {
                try? manager.removeItem(at: staging)
            }
        }
        do {
            try cancellation.checkCancellation()
            try manager.copyItem(at: source, to: staging)
            try cancellation.checkCancellation()
            try validator(staging, { try cancellation.checkCancellation() })
            try cancellation.checkCancellation()
            try synchronizeTree(at: staging, cancellationCheck: { try cancellation.checkCancellation() })
            try cancellation.checkCancellation()
            hooks.afterStagingValidated?()
            try cancellation.beginCommit()
            hooks.afterCommitStarted?()
            defer { cancellation.finishCommit() }
            if manager.fileExists(atPath: destination.path) {
                let destinationMarker = destination.appendingPathComponent(markerName(for: transactionID))
                try createExchangeMarker(in: staging, transactionID: transactionID)
                try operations.synchronizeDirectory(staging)
                try operations.synchronizeDirectory(parent)
                try operations.atomicSwap(staging, destination)
                stagingContainsPreviousDestination = true
                do {
                    try operations.synchronizeDirectory(parent)
                } catch let durabilityError {
                    do {
                        try operations.atomicSwap(staging, destination)
                        stagingContainsPreviousDestination = false
                    } catch let rollbackError {
                        recordWarning(
                            "新模型已原子安装，但交换目录持久化失败，且无法原子恢复旧模型："
                                + "\(durabilityError.localizedDescription)；\(rollbackError.localizedDescription)"
                        )
                    }
                    if warning == nil {
                        let rollbackSyncDetail: String
                        do {
                            try operations.synchronizeDirectory(parent)
                            rollbackSyncDetail = ""
                        } catch {
                            rollbackSyncDetail = "；恢复后目录持久化仍失败：\(error.localizedDescription)"
                        }
                        throw GenerativeModelInstallError.installationFailed(
                            "原子交换目录持久化失败，已恢复旧模型，正式目录未保留新模型："
                                + durabilityError.localizedDescription + rollbackSyncDetail
                        )
                    }
                }
                try hooks.afterAtomicExchange?()

                let backupURL = uniqueBackupURL(in: parent)
                let archiveError: Error?
                do {
                    try operations.exclusiveRename(staging, backupURL)
                    archiveError = nil
                } catch {
                    archiveError = error
                }
                if let archiveError {
                    // The atomic exchange is already durable. Preserve the old
                    // destination at staging and report that real location as
                    // the backup instead of claiming the installation failed.
                    backup = manager.fileExists(atPath: staging.path) ? staging : nil
                    if let backup {
                        recordWarning("新模型已安装；旧模型暂时保留在 \(backup.path)，下次安装将自动归档：\(archiveError.localizedDescription)")
                    } else {
                        recordWarning("新模型已安装，但旧模型备份位置已不存在：\(archiveError.localizedDescription)")
                        do {
                            try manager.removeItem(at: destinationMarker)
                            try operations.synchronizeDirectory(destination)
                        } catch {
                            recordWarning("交换恢复标记也尚未清理：\(error.localizedDescription)")
                        }
                    }
                } else {
                    stagingContainsPreviousDestination = false
                    backup = backupURL
                    do {
                        try operations.synchronizeDirectory(parent)
                    } catch let durabilityError {
                        let rollbackError: Error?
                        do {
                            try operations.atomicSwap(destination, backupURL)
                            rollbackError = nil
                        } catch {
                            rollbackError = error
                        }
                        if let rollbackError {
                            recordWarning(
                                "新模型已安装且旧模型已保留在 \(backupURL.path)，"
                                    + "但备份目录持久化失败，且无法原子恢复："
                                    + "\(durabilityError.localizedDescription)；\(rollbackError.localizedDescription)"
                            )
                        } else {
                            let rollbackSyncDetail: String
                            do {
                                try operations.synchronizeDirectory(parent)
                                rollbackSyncDetail = ""
                            } catch {
                                rollbackSyncDetail = "；恢复后目录持久化仍失败：\(error.localizedDescription)"
                            }
                            throw GenerativeModelInstallError.installationFailed(
                                "备份目录持久化失败，已原子恢复旧模型；"
                                    + "失效新模型保留在 \(backupURL.path)："
                                    + durabilityError.localizedDescription + rollbackSyncDetail
                            )
                        }
                    }
                    do {
                        try manager.removeItem(at: destinationMarker)
                        try operations.synchronizeDirectory(destination)
                    } catch {
                        recordWarning("新模型已安装，但交换恢复标记尚未清理，下次安装将自动重试：\(error.localizedDescription)")
                    }
                }
            } else {
                // RENAME_EXCL closes the check/rename race: a destination that
                // appears concurrently is never overwritten.
                try operations.exclusiveRename(staging, destination)
                do {
                    try operations.synchronizeDirectory(parent)
                } catch let durabilityError {
                    do {
                        try operations.exclusiveRename(destination, staging)
                    } catch let rollbackError {
                        recordWarning(
                            "首次模型安装已完成，但目标目录持久化失败，且无法撤销安装："
                                + "\(durabilityError.localizedDescription)；\(rollbackError.localizedDescription)"
                        )
                    }
                    if warning == nil {
                        let rollbackSyncDetail: String
                        do {
                            try operations.synchronizeDirectory(parent)
                            rollbackSyncDetail = ""
                        } catch {
                            rollbackSyncDetail = "；撤销后目录持久化仍失败：\(error.localizedDescription)"
                        }
                        throw GenerativeModelInstallError.installationFailed(
                            "首次安装目录持久化失败，已撤销新模型："
                                + durabilityError.localizedDescription + rollbackSyncDetail
                        )
                    }
                }
            }
            return GenerativeModelInstallResult(
                installedURL: destination,
                backupURL: backup,
                wasAlreadyInstalled: false,
                warning: warning
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as GenerativeModelInstallError {
            throw error
        } catch {
            throw GenerativeModelInstallError.installationFailed(error.localizedDescription)
        }
    }

    /// Package-only seam used to exercise the production active-install gate
    /// and task cancellation handler without requiring the 624 MB model bundle.
    package func holdActiveInstallationUntilCancelledForTest(
        onStarted: @escaping @Sendable () -> Void
    ) async throws {
        try await withExclusiveInstallation { cancellation in
            onStarted()
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                try cancellation.checkCancellation()
                await Task.yield()
            }
            throw GenerativeModelInstallError.installationFailed("自测未收到取消信号")
        }
    }

    /// Holds the same destination-scoped advisory lock used by production so a
    /// second installer instance can verify non-blocking cross-process exclusion.
    package func holdDestinationInstallationLockUntilCancelledForTest(
        at destination: URL,
        onStarted: @escaping @Sendable () -> Void
    ) async throws {
        try await withExclusiveInstallation { cancellation in
            let destinationLock = try DestinationInstallationLock.acquire(for: destination)
            defer { destinationLock.release() }
            onStarted()
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                try cancellation.checkCancellation()
                await Task.yield()
            }
            throw GenerativeModelInstallError.installationFailed("自测未收到目标锁取消信号")
        }
    }

    /// Runs the production locked entry sequence with its first parent fsync
    /// forced to fail. Recovery, source inspection, and already-installed fast
    /// paths must remain unreachable and any destination marker must survive.
    package func installWithEntryParentSyncFailureForTest(
        from source: URL,
        to destination: URL
    ) async throws -> GenerativeModelInstallResult {
        let injector = DirectorySyncFailureInjector(
            parent: destination.deletingLastPathComponent(),
            failingParentSyncOrdinal: 1
        )
        let operations = InstallationFileOperations(
            atomicSwap: { try Self.atomicSwap($0, $1) },
            exclusiveRename: { try Self.exclusiveRename($0, $1) },
            synchronizeDirectory: { try injector.synchronize($0) }
        )
        return try await withExclusiveInstallation { [self] cancellation in
            let destinationLock = try DestinationInstallationLock.acquire(for: destination)
            defer { destinationLock.release() }
            return try await performInstall(
                from: source,
                destination: destination,
                cancellation: cancellation,
                progress: { _ in },
                operations: operations
            )
        }
    }

    /// Injects failure only when the already-swapped old destination is being
    /// archived. Production must still return committed success and preserve a
    /// recoverable old-model residue.
    package static func installPreparedBundleWithBackupArchiveFailureForTest(
        from source: URL,
        to destination: URL
    ) throws -> GenerativeModelInstallResult {
        let cancellation = InstallationCancellationState()
        let operations = InstallationFileOperations(
            atomicSwap: { try atomicSwap($0, $1) },
            exclusiveRename: { source, target in
                if target.lastPathComponent.hasPrefix("vosr-coreml.previous.") {
                    throw GenerativeModelInstallError.installationFailed("自测注入备份归档失败")
                }
                try exclusiveRename(source, target)
            },
            synchronizeDirectory: { try synchronizeDirectory(at: $0) }
        )
        return try installValidatedBundle(
            from: source,
            to: destination,
            cancellation: cancellation,
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: .none,
            operations: operations
        )
    }

    /// Fails the parent-directory fsync immediately after the old destination
    /// has moved from staging to its final backup name. The production state
    /// machine must atomically swap the old model back before reporting failure.
    package static func installPreparedBundleWithBackupDurabilityFailureForTest(
        from source: URL,
        to destination: URL
    ) throws -> GenerativeModelInstallResult {
        let injector = DirectorySyncFailureInjector(
            parent: destination.deletingLastPathComponent(),
            failingParentSyncOrdinal: 3
        )
        let operations = InstallationFileOperations(
            atomicSwap: { try atomicSwap($0, $1) },
            exclusiveRename: { try exclusiveRename($0, $1) },
            synchronizeDirectory: { try injector.synchronize($0) }
        )
        return try installValidatedBundle(
            from: source,
            to: destination,
            cancellation: InstallationCancellationState(),
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: .none,
            operations: operations
        )
    }

    /// Exercises the only valid non-error outcome after a committed durability
    /// failure: if the atomic rollback itself fails, keep the new model and
    /// surface an explicit success warning together with the old-model backup.
    package static func installPreparedBundleWithDurabilityRollbackFailureForTest(
        from source: URL,
        to destination: URL
    ) throws -> GenerativeModelInstallResult {
        let syncInjector = DirectorySyncFailureInjector(
            parent: destination.deletingLastPathComponent(),
            failingParentSyncOrdinal: 3
        )
        let swapInjector = AtomicSwapFailureInjector(failingSwapOrdinal: 2)
        let operations = InstallationFileOperations(
            atomicSwap: { try swapInjector.swap($0, $1) },
            exclusiveRename: { try exclusiveRename($0, $1) },
            synchronizeDirectory: { try syncInjector.synchronize($0) }
        )
        return try installValidatedBundle(
            from: source,
            to: destination,
            cancellation: InstallationCancellationState(),
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: .none,
            operations: operations
        )
    }

    /// Stops immediately after the durable kernel swap, modeling process death
    /// before the old destination can be renamed to its final backup path.
    package static func installPreparedBundleSimulatingCrashAfterExchangeForTest(
        from source: URL,
        to destination: URL
    ) throws {
        let hooks = InstallationTestHooks(
            afterStagingValidated: nil,
            afterCommitStarted: nil,
            afterAtomicExchange: {
                throw GenerativeModelInstallError.installationFailed("自测模拟原子交换后崩溃")
            }
        )
        _ = try installValidatedBundle(
            from: source,
            to: destination,
            cancellation: InstallationCancellationState(),
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: hooks
        )
    }

    /// Injects a competing first destination after the preflight absence check
    /// but before RENAME_EXCL, proving the concurrent path is never overwritten.
    package static func installPreparedBundleWithFirstInstallRaceForTest(
        from source: URL,
        to destination: URL,
        competingPayload: Data
    ) throws {
        let operations = InstallationFileOperations(
            atomicSwap: { try atomicSwap($0, $1) },
            exclusiveRename: { source, target in
                if target.standardizedFileURL == destination.standardizedFileURL {
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                    try competingPayload.write(to: target.appendingPathComponent("competitor.bin"))
                }
                try exclusiveRename(source, target)
            },
            synchronizeDirectory: { try synchronizeDirectory(at: $0) }
        )
        _ = try installValidatedBundle(
            from: source,
            to: destination,
            cancellation: InstallationCancellationState(),
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: .none,
            operations: operations
        )
    }

    package static func recoverInterruptedAtomicExchangeForTest(
        at destination: URL
    ) throws -> [URL] {
        try recoverInterruptedAtomicExchanges(at: destination)
    }

    /// Forces the marker-deletion prerequisite parent fsync to fail once. The
    /// marker must remain so a later recovery pass can safely retry after an
    /// already-visible staging-to-backup rename.
    package static func recoverInterruptedAtomicExchangeFailingParentSyncForTest(
        at destination: URL
    ) throws -> [URL] {
        let injector = DirectorySyncFailureInjector(
            parent: destination.deletingLastPathComponent(),
            failingParentSyncOrdinal: 1
        )
        let operations = InstallationFileOperations(
            atomicSwap: { try atomicSwap($0, $1) },
            exclusiveRename: { try exclusiveRename($0, $1) },
            synchronizeDirectory: { try injector.synchronize($0) }
        )
        return try recoverInterruptedAtomicExchanges(
            at: destination,
            operations: operations
        )
    }

    /// Exercises the exact production cancellation handler and staging/commit
    /// boundary with a tiny prepared fixture. The callback may block briefly so
    /// a test can cancel the owning task at a deterministic transaction phase.
    package func installPreparedBundleForTaskCancellationTest(
        from source: URL,
        to destination: URL,
        cancellingAt point: CancellationTestPoint,
        onCancellationPoint: @escaping @Sendable () -> Void
    ) async throws -> GenerativeModelInstallResult {
        try await withExclusiveInstallation { cancellation in
            let hooks: InstallationTestHooks
            switch point {
            case .beforeCommit:
                hooks = InstallationTestHooks(
                    afterStagingValidated: onCancellationPoint,
                    afterCommitStarted: nil,
                    afterAtomicExchange: nil
                )
            case .afterCommitStarted:
                hooks = InstallationTestHooks(
                    afterStagingValidated: nil,
                    afterCommitStarted: onCancellationPoint,
                    afterAtomicExchange: nil
                )
            }
            return try Self.installValidatedBundle(
                from: source,
                to: destination,
                cancellation: cancellation,
                validator: { _, cancellationCheck in try cancellationCheck() },
                hooks: hooks
            )
        }
    }

    /// Exercises the terminal boundary shared by both production
    /// `wasAlreadyInstalled` fast paths.
    package static func completeAlreadyInstalledForCancellationTest(
        at destination: URL,
        cancelBeforeCompletion: Bool
    ) throws -> CancellationTestOutcome {
        let cancellation = InstallationCancellationState()
        if cancelBeforeCompletion {
            cancellation.requestCancellation()
        }
        let result = try completeAlreadyInstalled(
            at: destination,
            cancellation: cancellation,
            progress: { _ in }
        )
        return CancellationTestOutcome(
            result: result,
            cancellationWasAccepted: cancellation.requestCancellation()
        )
    }

    /// Runs the exact post-commit validation failure and recovery path with a
    /// tiny fixture prepared by `jgv-selftest`.
    package static func failCommittedInstallationValidationForTest(
        at destination: URL,
        backup: URL?
    ) throws {
        let result = GenerativeModelInstallResult(
            installedURL: destination,
            backupURL: backup,
            wasAlreadyInstalled: false
        )
        try validateCommittedInstallation(result: result) { _ in
            throw GenerativeModelInstallError.checksumMismatch("selftest-fixture")
        }
    }

    /// Package-only deterministic seam used by `jgv-selftest`. It performs the
    /// exact production staging and atomic exchange with tiny fixture folders,
    /// replacing only the expensive artifact validator.
    package static func installPreparedBundleForCancellationTest(
        from source: URL,
        to destination: URL,
        cancellingAt point: CancellationTestPoint
    ) throws -> CancellationTestOutcome {
        let cancellation = InstallationCancellationState()
        let observation = CancellationTestObservation()
        let afterStagingValidated: (@Sendable () -> Void)?
        let afterCommitStarted: (@Sendable () -> Void)?
        switch point {
        case .beforeCommit:
            afterStagingValidated = {
                observation.record(cancellation.requestCancellation())
            }
            afterCommitStarted = nil
        case .afterCommitStarted:
            afterStagingValidated = nil
            afterCommitStarted = {
                observation.record(cancellation.requestCancellation())
            }
        }
        let hooks = InstallationTestHooks(
            afterStagingValidated: afterStagingValidated,
            afterCommitStarted: afterCommitStarted,
            afterAtomicExchange: nil
        )
        let result = try installValidatedBundle(
            from: source,
            to: destination,
            cancellation: cancellation,
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: hooks
        )
        return CancellationTestOutcome(
            result: result,
            cancellationWasAccepted: observation.value
        )
    }

    private final class CancellationTestObservation: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = false

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func record(_ value: Bool) {
            lock.lock()
            storage = value
            lock.unlock()
        }
    }
}
