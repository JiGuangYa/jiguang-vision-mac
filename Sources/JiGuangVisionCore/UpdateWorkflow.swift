import Foundation

public enum UpdatePromptDecision: Sendable, Equatable {
    case ignore
    case upToDate
    case presentReady
    case promptAvailable(UpdateManifest)

    public static func decide(
        manifest: UpdateManifest, currentBuild: Int, readyBuild: Int?,
        skippedBuild: Int?, deferredBuild: Int?, userInitiated: Bool
    ) -> Self {
        guard manifest.runsOnThisSystem, manifest.build > max(currentBuild, readyBuild ?? 0) else {
            guard userInitiated else { return .ignore }
            if let readyBuild, readyBuild > currentBuild { return .presentReady }
            return .upToDate
        }
        if !userInitiated, skippedBuild == manifest.build || deferredBuild == manifest.build {
            return .ignore
        }
        return .promptAvailable(manifest)
    }
}

public struct UpdateReleaseNotes: Sendable, Equatable {
    public enum Item: Sendable, Equatable {
        case bullet(String)
        case paragraph(String)
    }

    public let items: [Item]

    public init(manifest: UpdateManifest) {
        self.init(notes: manifest.notes, version: manifest.version)
    }

    public init(notes: String?, version: String) {
        var lines = (notes ?? "").split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let titles = ["JiGuang Vision \(version)", "v\(version)"]
        if let first = lines.first, titles.contains(where: { first.caseInsensitiveCompare($0) == .orderedSame }) {
            lines.removeFirst()
        }
        if lines.isEmpty { lines = ["包含功能改进与问题修复。"] }
        items = lines.map { line in
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                return .bullet(line.dropFirst(2).trimmingCharacters(in: .whitespaces))
            }
            return .paragraph(line)
        }
    }

    public var plainText: String {
        items.map { item in
            switch item {
            case .bullet(let text): "• \(text)"
            case .paragraph(let text): text
            }
        }.joined(separator: "\n")
    }
}

public struct UpdateDownloadProgress: Sendable, Equatable {
    public let bytesWritten: Int64
    public let totalBytes: Int64?
    public let retryAttempt: Int?
    public let retryDelaySeconds: Int?
    var measurement: Measurement?

    public init(
        bytesWritten: Int64, expectedBytes: Int64? = nil, manifestLength: Int64? = nil,
        retryAttempt: Int? = nil, retryDelaySeconds: Int? = nil
    ) {
        self.bytesWritten = bytesWritten
        if let expectedBytes, expectedBytes > 0 {
            totalBytes = expectedBytes
        } else if let manifestLength, manifestLength > 0 {
            totalBytes = manifestLength
        } else {
            totalBytes = nil
        }
        self.retryAttempt = retryAttempt
        self.retryDelaySeconds = retryDelaySeconds
    }

    public var fraction: Double? {
        guard let totalBytes else { return nil }
        return min(max(Double(bytesWritten) / Double(totalBytes), 0), 1)
    }

    public var percentageText: String? {
        fraction.map { "\(Int(($0 * 100).rounded()))%" }
    }

    public static func formattedBytes(_ count: Int64) -> String {
        max(count, 0).formatted(.byteCount(style: .file, spellsOutZero: false).locale(Locale(identifier: "zh_CN")))
    }

    public var byteCountText: String {
        let written = Self.formattedBytes(bytesWritten)
        guard let totalBytes else { return written }
        return "\(written) / \(Self.formattedBytes(totalBytes))"
    }

    public var retryMessage: String? {
        guard let retryAttempt, let retryDelaySeconds else { return nil }
        return "网络中断，将在 \(retryDelaySeconds) 秒后自动重试（第 \(retryAttempt)/4 次）…"
    }
}
