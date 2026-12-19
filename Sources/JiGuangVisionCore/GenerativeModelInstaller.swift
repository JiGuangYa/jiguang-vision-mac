import CryptoKit
import Darwin
import Foundation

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
    case unsupportedFileType(String)
    case malformedArchive(String)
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
        case .unsupportedFileType(let path):
            return "模型包包含不允许的特殊文件：\(path)"
        case .malformedArchive(let detail):
            return "模型 ZIP 结构异常或不受支持（\(detail)），已拒绝安装。请重新下载完整模型包"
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
    private static let maximumArchiveEntries = 4_096
    private static let maximumDeclaredArchiveBytes: Int64 = 1_000_000_000
    private static let installationSafetyMarginBytes: Int64 = 256_000_000
    private static let stagingPrefix = ".vosr-coreml-stage-"
    private static let exchangeMarkerPrefix = ".jgv-vosr-swap-"
    private static let destinationLockName = ".jgv-vosr-install.lock"
    private static let backupPrefix = "vosr-coreml.previous."

    /// Takes the destination-scoped, cross-process advisory lock without
    /// blocking. Recovery, backup pruning, and the commit all run under it.
    private static func acquireDestinationLock(for destination: URL) throws -> AdvisoryFileLock {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lockURL = parent.appendingPathComponent(destinationLockName)
        do {
            return try AdvisoryFileLock.acquire(at: lockURL, blocking: false)
        } catch AdvisoryFileLock.AcquisitionError.contended {
            throw GenerativeModelInstallError.installationInProgress
        } catch let error as AdvisoryFileLock.AcquisitionError {
            if case .cannotOpen = error {
                throw GenerativeModelInstallError.installationFailed("无法打开模型安装锁：\(error.systemMessage)")
            }
            throw GenerativeModelInstallError.installationFailed("无法锁定模型安装目录：\(error.systemMessage)")
        }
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
        var validateBundle: BundleValidator = { try GenerativeModelInstaller.validateBundle(at: $0, cancellationCheck: $1) }

        static let system = InstallationFileOperations(
            atomicSwap: { try GenerativeModelInstaller.atomicSwap($0, $1) },
            exclusiveRename: { try GenerativeModelInstaller.exclusiveRename($0, $1) },
            synchronizeDirectory: { try GenerativeModelInstaller.synchronizeDirectory(at: $0) }
        )
    }

    /// Where and how a ZIP is expanded. Production uses `.standard`;
    /// `jgv-selftest` points extraction at a fixture folder and can inject the
    /// reported free space so crafted archives are exercised safely.
    private struct ArchiveExtractionPolicy: Sendable {
        let extractionParent: URL
        let quotaPollNanoseconds: UInt64
        let availableCapacity: @Sendable (URL) throws -> Int64

        static var standard: ArchiveExtractionPolicy {
            ArchiveExtractionPolicy(
                extractionParent: FileManager.default.temporaryDirectory,
                quotaPollNanoseconds: 20_000_000,
                availableCapacity: { try GenerativeModelInstaller.availableCapacity(at: $0) }
            )
        }
    }

    /// The most an extraction may actually write. Declared sizes are only
    /// claims; a well-formed archive writes exactly them, so the slack is a
    /// small fixed allowance rather than a proportion.
    private struct ExtractionBudget: Sendable {
        let bytes: Int64
        let entries: Int

        init(_ summary: ModelArchiveInspector.Summary) {
            bytes = summary.declaredBytes + Int64(summary.entryCount) * 4_096 + 1_048_576
            // `ditto` also creates parent directories that have no entry.
            entries = 2 * GenerativeModelInstaller.maximumArchiveEntries
        }
    }

    private final class ExtractionQuotaViolation: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: GenerativeModelInstallError?

        var error: GenerativeModelInstallError? {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }

        func record(_ error: GenerativeModelInstallError) {
            lock.lock()
            if storage == nil { storage = error }
            lock.unlock()
        }
    }

    /// The exact regular files that make up an installed bundle. Installation
    /// copies only these paths, so hidden files, extra folders, or links next
    /// to them in a source folder or ZIP never reach Application Support.
    private struct BundleLayout: Sendable {
        let relativePaths: [String]

        static let production = BundleLayout(
            relativePaths: GenerativeModelInstaller.artifacts.map(\.relativePath)
                + GenerativeModelInstaller.requiredNotices
        )

        /// For package test seams, whose tiny fixtures stand in for the model:
        /// every regular file in the fixture.
        static func regularFiles(in root: URL) throws -> BundleLayout {
            var paths: [String] = []
            try DurableFileSystem.walkTree(at: root) { entry in
                if entry.kind == .regularFile { paths.append(entry.relativePath) }
            }
            return BundleLayout(relativePaths: paths.sorted())
        }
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
        let result = DurableFileSystem.retryingEINTR(
            {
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
            let destinationLock = try Self.acquireDestinationLock(for: destination)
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
        operations: InstallationFileOperations = .system,
        archivePolicy: ArchiveExtractionPolicy = .standard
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
        // Follow the selected entry point. Links inside the bundle are still rejected.
        let resolvedSource = source.resolvingSymlinksInPath()
        let fileValues = try resolvedSource.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        var temporaryRoot: URL?
        defer {
            if let temporaryRoot { try? FileManager.default.removeItem(at: temporaryRoot) }
        }

        let searchRoot: URL
        if fileValues.isDirectory == true {
            progress(.init(fraction: 0.04, stage: "读取模型目录", detail: source.lastPathComponent))
            searchRoot = resolvedSource
        } else if fileValues.isRegularFile == true, source.pathExtension.lowercased() == "zip" {
            progress(.init(fraction: 0.02, stage: "检查模型 ZIP", detail: "验证压缩包路径安全性"))
            let expanded = try await extractArchive(
                resolvedSource,
                destinationParent: destinationParent,
                policy: archivePolicy,
                cancellation: cancellation,
                progress: progress
            )
            temporaryRoot = expanded
            searchRoot = expanded
        } else {
            throw GenerativeModelInstallError.unsupportedSource
        }

        try Self.checkCancellation(cancellation)
        guard let bundleRoot = Self.resolveBundleRoot(in: searchRoot) else {
            throw GenerativeModelInstallError.bundleNotFound
        }
        let protectedSources = [source, resolvedSource, bundleRoot, bundleRoot.resolvingSymlinksInPath()]
        func pruneBackups(after result: GenerativeModelInstallResult) {
            // Resolve the live destination after verification. A swap moves the old
            // link itself to the backup name, so follow that chain there as well.
            var paths = protectedSources + [destination, destination.resolvingSymlinksInPath()]
            if let backup = result.backupURL { paths.append(backup) }
            Self.pruneSupersededBackups(in: destinationParent, keeping: result.backupURL, protecting: paths)
        }

        progress(.init(fraction: 0.28, stage: "校验模型", detail: "核对 16 个 Core ML 文件的大小与 SHA-256"))
        try await Task.detached(priority: .userInitiated) {
            try cancellation.checkCancellation()
            try operations.validateBundle(bundleRoot) { try cancellation.checkCancellation() }
        }.value
        try Self.checkCancellation(cancellation)

        let destinationIsValid = await Task.detached(priority: .userInitiated) {
            if bundleRoot.standardizedFileURL == destination.standardizedFileURL { return true }
            do {
                try cancellation.checkCancellation()
                try operations.validateBundle(destination) { try cancellation.checkCancellation() }
                return true
            } catch {
                return false
            }
        }.value
        try Self.checkCancellation(cancellation)
        if destinationIsValid {
            let result = try Self.completeAlreadyInstalled(
                at: destination,
                cancellation: cancellation
            )
            pruneBackups(after: result)
            progress(.init(fraction: 1, stage: "模型已安装", detail: "现有模型与所选模型包完全一致"))
            return result
        }

        progress(.init(fraction: 0.55, stage: "检查安装空间", detail: "为原子替换保留安全余量"))
        let requiredBytes = Self.requiredInstallationBytes
        try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        let available = try archivePolicy.availableCapacity(destinationParent)
        guard available >= requiredBytes else {
            throw GenerativeModelInstallError.insufficientDiskSpace(required: requiredBytes, available: available)
        }
        try Self.checkCancellation(cancellation)

        progress(.init(fraction: 0.62, stage: "安装 Core ML 模型", detail: "复制到 Application Support 暂存目录"))
        let result = try await Task.detached(priority: .userInitiated) {
            try Self.installValidatedBundle(
                from: bundleRoot,
                to: destination,
                layout: .production,
                cancellation: cancellation,
                validator: operations.validateBundle,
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
                try operations.validateBundle(installedURL, {})
            }
        }.value
        pruneBackups(after: result)
        if let warning = result.warning {
            progress(.init(fraction: 1, stage: "模型安装完成（有警告）", detail: warning))
        } else {
            progress(.init(fraction: 1, stage: "模型安装完成", detail: destination.path))
        }
        return result
    }

    /// Expands a model ZIP into a new temporary directory and returns it.
    ///
    /// The archive's own claims are checked first (Info-ZIP listing for path
    /// safety, then the raw records), free space is checked before anything
    /// is written, and `ditto` runs under a watchdog that measures what it
    /// actually writes. The directory is removed on any failure.
    private func extractArchive(
        _ source: URL,
        destinationParent: URL,
        policy: ArchiveExtractionPolicy,
        cancellation: InstallationCancellationState,
        progress: ProgressHandler
    ) async throws -> URL {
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
        let summary = try Self.inspectArchive(at: source)
        let budget = ExtractionBudget(summary)
        try Self.checkCancellation(cancellation)

        try Self.ensureSpaceForExtraction(
            budgetBytes: budget.bytes,
            extractionParent: policy.extractionParent,
            destinationParent: destinationParent,
            availableCapacity: policy.availableCapacity
        )
        try Self.checkCancellation(cancellation)

        let expanded = policy.extractionParent
            .appendingPathComponent("jgv-vosr-install-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: expanded, withIntermediateDirectories: true)
        do {
            progress(.init(fraction: 0.08, stage: "解压模型包", detail: "约 624 MB，请稍候"))
            try await runQuotaEnforcedExtraction(
                of: source,
                into: expanded,
                budget: budget,
                pollNanoseconds: policy.quotaPollNanoseconds
            )
            return expanded
        } catch {
            try? FileManager.default.removeItem(at: expanded)
            throw error
        }
    }

    private static func inspectArchive(at source: URL) throws -> ModelArchiveInspector.Summary {
        do {
            return try ModelArchiveInspector.inspect(
                archiveAt: source,
                limits: .init(
                    maximumEntries: maximumArchiveEntries,
                    maximumDeclaredBytes: maximumDeclaredArchiveBytes,
                    maximumCentralDirectoryBytes: maximumArchiveListingBytes
                )
            )
        } catch let error as GenerativeModelInstallError {
            throw error
        } catch {
            throw GenerativeModelInstallError.malformedArchive(DurableFileSystem.describe(error))
        }
    }

    /// `ditto` writes whatever its own reading of the archive produces; a
    /// deflate stream that inflates past its declared size is extracted in
    /// full. A watchdog therefore walks the output while `ditto` runs and
    /// terminates it as soon as the real bytes, entry count, or entry types
    /// break the budget. The overrun is bounded by one poll interval of
    /// write throughput, which the pre-extraction space margin absorbs.
    private func runQuotaEnforcedExtraction(
        of source: URL,
        into expanded: URL,
        budget: ExtractionBudget,
        pollNanoseconds: UInt64
    ) async throws {
        let violation = ExtractionQuotaViolation()
        let processRunner = runner
        let watchdog = Task.detached(priority: .userInitiated) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollNanoseconds)
                guard !Task.isCancelled else { return }
                do {
                    try Self.inspectExtractedTree(at: expanded, budget: budget)
                } catch let error as GenerativeModelInstallError {
                    violation.record(error)
                    processRunner.cancel()
                    return
                } catch {
                    // Entries appear and vanish while ditto writes. The walk
                    // after it exits is the authoritative one.
                }
            }
        }

        let extractionError: Error?
        do {
            _ = try await processRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/ditto"),
                arguments: ["-x", "-k", source.path, expanded.path],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
            )
            extractionError = nil
        } catch {
            extractionError = error
        }
        watchdog.cancel()
        await watchdog.value

        if let quotaError = violation.error { throw quotaError }
        if let extractionError { throw extractionError }
        do {
            try Self.inspectExtractedTree(at: expanded, budget: budget)
        } catch let error as GenerativeModelInstallError {
            throw error
        } catch {
            throw GenerativeModelInstallError.installationFailed(
                "无法检查解压后的模型目录：\(DurableFileSystem.describe(error))"
            )
        }
    }

    /// Walks every extracted entry, hidden ones included, without following
    /// links. Links and special files are rejected outright. Regular files
    /// are charged their logical size, which is what `ditto` wrote and is not
    /// understated by sparse files. Allocation can run a few percent higher
    /// because APFS preallocates large sequential writes (about 16 MB on the
    /// 488 MB DiT weights); the pre-extraction safety margin covers that.
    private static func inspectExtractedTree(at root: URL, budget: ExtractionBudget) throws {
        var chargedBytes: Int64 = 0
        var entryCount = 0
        try DurableFileSystem.walkTree(at: root) { entry in
            entryCount += 1
            guard entryCount <= budget.entries else {
                throw GenerativeModelInstallError.archiveListingTooLarge
            }
            switch entry.kind {
            case .symbolicLink:
                throw GenerativeModelInstallError.symbolicLink(entry.relativePath)
            case .special:
                throw GenerativeModelInstallError.unsupportedFileType(entry.relativePath)
            case .directory:
                break
            case .regularFile:
                let (sum, overflow) = chargedBytes.addingReportingOverflow(entry.logicalBytes)
                chargedBytes = overflow ? .max : sum
                guard chargedBytes <= budget.bytes else {
                    throw GenerativeModelInstallError.oversizedArchive(chargedBytes)
                }
            }
        }
    }

    private static var requiredInstallationBytes: Int64 {
        artifacts.reduce(installationSafetyMarginBytes) { $0 + $1.bytes }
    }

    /// Checked before extraction starts. When the temporary directory and the
    /// model store share a volume, both the extraction budget and the later
    /// installation copy must fit at the same time.
    private static func ensureSpaceForExtraction(
        budgetBytes: Int64,
        extractionParent: URL,
        destinationParent: URL,
        availableCapacity: (URL) throws -> Int64
    ) throws {
        try FileManager.default.createDirectory(at: extractionParent, withIntermediateDirectories: true)
        let installationBytes = requiredInstallationBytes
        if try volumeIdentifier(of: extractionParent) == volumeIdentifier(of: destinationParent) {
            let required = budgetBytes + installationBytes
            let available = try availableCapacity(destinationParent)
            guard available >= required else {
                throw GenerativeModelInstallError.insufficientDiskSpace(required: required, available: available)
            }
            return
        }
        let extractionRequired = budgetBytes + installationSafetyMarginBytes
        let extractionAvailable = try availableCapacity(extractionParent)
        guard extractionAvailable >= extractionRequired else {
            throw GenerativeModelInstallError.insufficientDiskSpace(
                required: extractionRequired,
                available: extractionAvailable
            )
        }
        let destinationAvailable = try availableCapacity(destinationParent)
        guard destinationAvailable >= installationBytes else {
            throw GenerativeModelInstallError.insufficientDiskSpace(
                required: installationBytes,
                available: destinationAvailable
            )
        }
    }

    private static func volumeIdentifier(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let device = attributes[.systemNumber] as? NSNumber else {
            throw GenerativeModelInstallError.installationFailed("无法读取 \(url.path) 所在卷")
        }
        return device.intValue
    }

    private static func availableCapacity(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let important = values.volumeAvailableCapacityForImportantUsage { return important }
        return Int64(values.volumeAvailableCapacity ?? 0)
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
        cancellation: InstallationCancellationState
    ) throws -> GenerativeModelInstallResult {
        try completeWithoutCommit(cancellation)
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
        // Every entry is checked with lstat, hidden names included. Only the
        // layout's files are ever copied, but a link or special file anywhere
        // in the tree means it is not a bundle this installer produced.
        do {
            try DurableFileSystem.walkTree(at: root) { entry in
                try cancellationCheck()
                switch entry.kind {
                case .symbolicLink:
                    throw GenerativeModelInstallError.symbolicLink(entry.relativePath)
                case .special:
                    throw GenerativeModelInstallError.unsupportedFileType(entry.relativePath)
                case .regularFile, .directory:
                    break
                }
            }
        } catch let error as GenerativeModelInstallError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GenerativeModelInstallError.installationFailed(
                "无法检查模型目录：\(DurableFileSystem.describe(error))"
            )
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
        do {
            try DurableFileSystem.rename(source, to: destination, flags: flags)
        } catch let error as POSIXError {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(error.code.rawValue),
                userInfo: [NSLocalizedDescriptionKey: "\(action)失败：\(DurableFileSystem.describe(error))"]
            )
        }
    }

    /// Orders every staged file and folder before the exchange. Barriers are
    /// enough here: the full syncs of the staging folder and its parent that
    /// precede the swap flush them to stable storage.
    private static func synchronizeTree(
        at root: URL,
        cancellationCheck: CancellationCheck
    ) throws {
        var files: [URL] = []
        var directories: [URL] = []
        do {
            try DurableFileSystem.walkTree(at: root) { entry in
                try cancellationCheck()
                let url = root.appendingPathComponent(entry.relativePath)
                switch entry.kind {
                case .regularFile: files.append(url)
                case .directory: directories.append(url)
                case .symbolicLink, .special: break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw GenerativeModelInstallError.installationFailed(
                "无法遍历模型暂存目录以持久化写入：\(DurableFileSystem.describe(error))"
            )
        }
        for file in files {
            try cancellationCheck()
            try synchronizePath(at: file, level: .barrier)
        }
        for directory in directories.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
            try cancellationCheck()
            try synchronizePath(at: directory, level: .barrier)
        }
        try synchronizePath(at: root, level: .barrier)
    }

    private static func synchronizeDirectory(at directory: URL) throws {
        try synchronizePath(at: directory, level: .full)
    }

    private static func synchronizePath(at url: URL, level: DurableFileSystem.SyncLevel) throws {
        do {
            try DurableFileSystem.synchronize(url, level: level)
        } catch {
            throw GenerativeModelInstallError.installationFailed(
                "无法持久化路径 \(url.path)：\(DurableFileSystem.describe(error))"
            )
        }
    }

    /// Copies exactly the layout's files into a new staging folder, cloning on
    /// APFS. Each path component is opened without following links, so the
    /// copy can never pick up a link swapped in after validation.
    private static func copyBundle(
        _ layout: BundleLayout,
        from source: URL,
        to staging: URL,
        cancellationCheck: CancellationCheck
    ) throws {
        do {
            try DurableFileSystem.copyRegularFiles(
                layout.relativePaths,
                from: source,
                into: staging,
                cancellationCheck: cancellationCheck
            )
        } catch let failure as DurableFileSystem.CopyFailure {
            switch failure.code {
            case ELOOP:
                throw GenerativeModelInstallError.symbolicLink(failure.relativePath)
            case EFTYPE:
                throw GenerativeModelInstallError.unsupportedFileType(failure.relativePath)
            case ENOENT, ENOTDIR:
                throw GenerativeModelInstallError.incompleteBundle(failure.relativePath)
            default:
                throw GenerativeModelInstallError.installationFailed(
                    "无法复制 \(failure.relativePath)：\(String(cString: strerror(failure.code)))"
                )
            }
        }
    }

    /// Source and destination links, intermediate links and their targets can be in
    /// different backups. Walk their parents by file identity, including
    /// relative link targets. If a path has disappeared, skip this cleanup.
    private static func protectedDirectories(for paths: [URL]) -> [(dev_t, ino_t)]? {
        var pending = paths.map(\.path)
        var visited = Set<String>()
        var directories: [(dev_t, ino_t)] = []
        while var path = pending.popLast() {
            while let slash = path.lastIndex(of: "/"), visited.insert(path).inserted {
                let parent = String(path[..<slash])
                var status = stat()
                guard Darwin.lstat(path, &status) == 0 else { return nil }
                if status.st_mode & S_IFMT == S_IFLNK {
                    guard FileManager.default.fileExists(atPath: path),
                          let link = try? FileManager.default.destinationOfSymbolicLink(atPath: path) else { return nil }
                    pending.append(link.hasPrefix("/") ? link : parent + "/" + link)
                } else if status.st_mode & S_IFMT == S_IFDIR {
                    directories.append((status.st_dev, status.st_ino))
                }
                path = parent
            }
        }
        return directories
    }

    /// After successful verification, under the destination lock, retain the
    /// just-created backup (or the newest by timestamp) and all required paths.
    /// Unknown names, links and failed removals are left alone.
    @discardableResult
    private static func pruneSupersededBackups(
        in parent: URL, keeping preserved: URL?, protecting paths: [URL] = []
    ) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent.path),
              let ancestors = protectedDirectories(for: paths) else { return [] }
        let backups: [(url: URL, timestamp: TimeInterval, protected: Bool)] = names.compactMap { name in
            guard let timestamp = backupTimestamp(fromName: name) else { return nil }
            let url = parent.appendingPathComponent(name, isDirectory: true)
            var status = stat()
            guard Darwin.lstat(url.path, &status) == 0, status.st_mode & S_IFMT == S_IFDIR else { return nil }
            return (url, timestamp, ancestors.contains { $0 == (status.st_dev, status.st_ino) })
        }
        let preservedPath = preserved?.standardizedFileURL.path
        let kept: String?
        if let preservedPath, backups.contains(where: { $0.url.standardizedFileURL.path == preservedPath }) {
            kept = preservedPath
        } else {
            kept = backups.max {
                ($0.timestamp, $0.url.lastPathComponent) < ($1.timestamp, $1.url.lastPathComponent)
            }?.url.standardizedFileURL.path
        }
        var removed: [URL] = []
        for backup in backups where !backup.protected && backup.url.standardizedFileURL.path != kept {
            do {
                try FileManager.default.removeItem(at: backup.url)
                removed.append(backup.url)
            } catch {
                continue
            }
        }
        if !removed.isEmpty {
            try? synchronizeDirectory(at: parent)
        }
        return removed
    }

    /// `<epoch seconds>-<UUID>` from this installer, or `YYYYMMDD-HHMMSS` in
    /// local time from `install-generative-models.sh`.
    private static func backupTimestamp(fromName name: String) -> TimeInterval? {
        guard name.hasPrefix(backupPrefix) else { return nil }
        let suffix = name.dropFirst(backupPrefix.count)
        guard let dash = suffix.firstIndex(of: "-") else { return nil }
        let head = suffix[..<dash]
        let tail = suffix[suffix.index(after: dash)...]
        let isDigits: (Substring) -> Bool = { !$0.isEmpty && $0.allSatisfy { ("0"..."9").contains($0) } }
        guard isDigits(head) else { return nil }
        if UUID(uuidString: String(tail)) != nil {
            return TimeInterval(String(head))
        }
        guard head.count == 8, tail.count == 6, isDigits(tail) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMddHHmmss"
        return formatter.date(from: String(head + tail))?.timeIntervalSince1970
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
        do {
            try DurableFileSystem.writeAtomically(contents, to: marker, temporaryPrefix: ".jgv-vosr-marker-")
        } catch {
            try? FileManager.default.removeItem(at: marker)
            throw GenerativeModelInstallError.installationFailed(
                "无法创建模型交换恢复标记：\(DurableFileSystem.describe(error))"
            )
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

        let destinationEntries: [String]
        if manager.fileExists(atPath: destination.path) {
            // The URL enumerator can reject a directory symlink with ENOTDIR.
            // Follow the root as bundle validation does, keeping the original path for the swap.
            destinationEntries = try manager.contentsOfDirectory(atPath: destination.path)
        } else {
            destinationEntries = []
        }
        let markers = destinationEntries.compactMap { name -> (URL, String)? in
            guard let identifier = transactionID(fromMarkerName: name) else { return nil }
            return (destination.appendingPathComponent(name), identifier)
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
        layout: BundleLayout,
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
            try copyBundle(
                layout,
                from: source,
                to: staging,
                cancellationCheck: { try cancellation.checkCancellation() }
            )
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
                                "新模型内容已通过校验，但备份目录持久化失败，已原子恢复旧模型。"
                                    + "新模型保留在 \(backupURL.path)："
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
            let destinationLock = try Self.acquireDestinationLock(for: destination)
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
            let destinationLock = try Self.acquireDestinationLock(for: destination)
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
            layout: try .regularFiles(in: source),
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
            layout: try .regularFiles(in: source),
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
            layout: try .regularFiles(in: source),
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
            layout: try .regularFiles(in: source),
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
            layout: try .regularFiles(in: source),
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
                layout: try .regularFiles(in: source),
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
            cancellation: cancellation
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
            layout: try .regularFiles(in: source),
            cancellation: cancellation,
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: hooks
        )
        return CancellationTestOutcome(
            result: result,
            cancellationWasAccepted: observation.value
        )
    }

    /// Runs the complete production `install` path, including the destination
    /// lock, ZIP inspection, quota-enforced extraction, validation, and
    /// pruning, but expands archives under `extractionParent` and optionally
    /// substitutes free space or validation for tiny model fixtures.
    package func installForTest(
        from source: URL,
        destination: URL,
        extractionParent: URL,
        availableCapacity: (@Sendable (URL) throws -> Int64)? = nil,
        validateFixture: (@Sendable (URL) throws -> Void)? = nil
    ) async throws -> GenerativeModelInstallResult {
        let policy = ArchiveExtractionPolicy(
            extractionParent: extractionParent,
            quotaPollNanoseconds: 10_000_000,
            availableCapacity: availableCapacity ?? { try GenerativeModelInstaller.availableCapacity(at: $0) }
        )
        return try await withExclusiveInstallation { [self] cancellation in
            let destinationLock = try Self.acquireDestinationLock(for: destination)
            defer { destinationLock.release() }
            var operations = InstallationFileOperations.system
            if let validateFixture {
                operations.validateBundle = { root, check in
                    try check()
                    try validateFixture(root)
                }
            }
            return try await performInstall(
                from: source,
                destination: destination,
                cancellation: cancellation,
                progress: { _ in },
                operations: operations,
                archivePolicy: policy
            )
        }
    }

    package static func inspectArchiveForTest(at source: URL) throws -> (entryCount: Int, declaredBytes: Int64) {
        let summary = try inspectArchive(at: source)
        return (summary.entryCount, summary.declaredBytes)
    }

    package static var productionBundleRelativePathsForTest: [String] {
        BundleLayout.production.relativePaths
    }

    /// Stages with the production layout (only the 20 expected files) while
    /// replacing the expensive SHA-256 validator, so fixtures with extra
    /// hidden files, folders, or links can prove what is actually copied.
    package static func installPreparedBundleWithProductionLayoutForTest(
        from source: URL,
        to destination: URL
    ) throws -> GenerativeModelInstallResult {
        try installValidatedBundle(
            from: source,
            to: destination,
            layout: .production,
            cancellation: InstallationCancellationState(),
            validator: { _, cancellationCheck in try cancellationCheck() },
            hooks: .none
        )
    }

    @discardableResult
    package static func pruneSupersededBackupsForTest(in parent: URL, keeping preserved: URL?) -> [URL] {
        pruneSupersededBackups(in: parent, keeping: preserved)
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
