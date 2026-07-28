import CryptoKit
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

    public init(installedURL: URL, backupURL: URL?, wasAlreadyInstalled: Bool) {
        self.installedURL = installedURL
        self.backupURL = backupURL
        self.wasAlreadyInstalled = wasAlreadyInstalled
    }
}

public enum GenerativeModelInstallError: LocalizedError, Equatable {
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
        runner.cancel()
    }

    public func install(
        from source: URL,
        destination: URL = GenerativeModelInstaller.defaultDestinationURL,
        progress: @escaping ProgressHandler
    ) async throws -> GenerativeModelInstallResult {
        try Task.checkCancellation()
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
            try Task.checkCancellation()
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

        try Task.checkCancellation()
        guard let bundleRoot = Self.resolveBundleRoot(in: searchRoot) else {
            throw GenerativeModelInstallError.bundleNotFound
        }
        progress(.init(fraction: 0.28, stage: "校验模型", detail: "核对 16 个 Core ML 文件的大小与 SHA-256"))
        try await Task.detached(priority: .userInitiated) {
            try Self.validateBundle(at: bundleRoot)
        }.value
        try Task.checkCancellation()

        if bundleRoot.standardizedFileURL == destination.standardizedFileURL {
            progress(.init(fraction: 1, stage: "模型已安装", detail: "现有模型与所选模型包完全一致"))
            return GenerativeModelInstallResult(installedURL: destination, backupURL: nil, wasAlreadyInstalled: true)
        }
        let destinationIsValid = await Task.detached(priority: .userInitiated) {
            (try? Self.validateBundle(at: destination)) != nil
        }.value
        if destinationIsValid {
            progress(.init(fraction: 1, stage: "模型已安装", detail: "现有模型与所选模型包完全一致"))
            return GenerativeModelInstallResult(installedURL: destination, backupURL: nil, wasAlreadyInstalled: true)
        }

        progress(.init(fraction: 0.55, stage: "检查安装空间", detail: "为原子替换保留安全余量"))
        let requiredBytes = Self.artifacts.reduce(Int64(256_000_000)) { $0 + $1.bytes }
        let destinationParent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: destinationParent, withIntermediateDirectories: true)
        let available = try destinationParent.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard available >= requiredBytes else {
            throw GenerativeModelInstallError.insufficientDiskSpace(required: requiredBytes, available: available)
        }

        progress(.init(fraction: 0.62, stage: "安装 Core ML 模型", detail: "复制到 Application Support 暂存目录"))
        let result = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try Self.installValidatedBundle(from: bundleRoot, to: destination)
        }.value
        progress(.init(fraction: 0.94, stage: "安装后复核", detail: "再次验证完整模型包"))
        try await Task.detached(priority: .userInitiated) {
            try Self.validateBundle(at: destination)
        }.value
        progress(.init(fraction: 1, stage: "模型安装完成", detail: destination.path))
        return result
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
            if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
                throw GenerativeModelInstallError.symbolicLink(url.path.replacingOccurrences(of: root.path + "/", with: ""))
            }
        }
        for notice in requiredNotices {
            let url = root.appendingPathComponent(notice)
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else {
                throw GenerativeModelInstallError.incompleteBundle(notice)
            }
        }
        for artifact in artifacts {
            try Task.checkCancellation()
            let url = root.appendingPathComponent(artifact.relativePath)
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, Int64(values?.fileSize ?? -1) == artifact.bytes else {
                throw GenerativeModelInstallError.incompleteBundle(artifact.relativePath)
            }
            guard try sha256(of: url) == artifact.sha256 else {
                throw GenerativeModelInstallError.checksumMismatch(artifact.relativePath)
            }
        }
    }

    private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: 4 * 1_024 * 1_024), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func installValidatedBundle(from source: URL, to destination: URL) throws -> GenerativeModelInstallResult {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".vosr-coreml-stage-\(UUID().uuidString)", isDirectory: true)
        var backup: URL?
        defer { if manager.fileExists(atPath: staging.path) { try? manager.removeItem(at: staging) } }
        do {
            try manager.copyItem(at: source, to: staging)
            try validateBundle(at: staging)
            if manager.fileExists(atPath: destination.path) {
                let backupURL = parent.appendingPathComponent(
                    "vosr-coreml.previous.\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))",
                    isDirectory: true
                )
                try manager.moveItem(at: destination, to: backupURL)
                backup = backupURL
            }
            do {
                try manager.moveItem(at: staging, to: destination)
            } catch {
                if let backup, !manager.fileExists(atPath: destination.path) {
                    try? manager.moveItem(at: backup, to: destination)
                }
                throw error
            }
            return GenerativeModelInstallResult(installedURL: destination, backupURL: backup, wasAlreadyInstalled: false)
        } catch let error as GenerativeModelInstallError {
            throw error
        } catch {
            throw GenerativeModelInstallError.installationFailed(error.localizedDescription)
        }
    }
}
