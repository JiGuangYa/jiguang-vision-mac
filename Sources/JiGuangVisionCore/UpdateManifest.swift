import Foundation

/// `update.json` on the update server: the newest build and its signed archive, which sits next to it.
public struct UpdateManifest: Codable, Sendable, Equatable {
    public let version: String
    public let build: Int
    public let minimumSystemVersion: String
    public let archive: String
    public let length: Int64
    /// Ed25519 signature of the archive, Base64.
    public let signature: String
    public let notes: String?

    public init(
        version: String,
        build: Int,
        minimumSystemVersion: String,
        archive: String,
        length: Int64,
        signature: String,
        notes: String? = nil
    ) {
        self.version = version
        self.build = build
        self.minimumSystemVersion = minimumSystemVersion
        self.archive = archive
        self.length = length
        self.signature = signature
        self.notes = notes
    }

    /// The archive must be a plain file name, so a manifest can only point next to itself.
    public func archiveURL(relativeTo feedURL: URL) -> URL? {
        guard !archive.isEmpty, !archive.hasPrefix("."), !archive.contains("/"), archive.hasSuffix(".zip") else {
            return nil
        }
        return feedURL.deletingLastPathComponent().appendingPathComponent(archive)
    }

    public var runsOnThisSystem: Bool {
        let parts = minimumSystemVersion.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...3).contains(parts.count), parts.allSatisfy({ ($0 ?? -1) >= 0 }) else { return false }
        let version = OperatingSystemVersion(
            majorVersion: parts[0] ?? 0,
            minorVersion: parts.count > 1 ? parts[1] ?? 0 : 0,
            patchVersion: parts.count > 2 ? parts[2] ?? 0 : 0
        )
        return ProcessInfo.processInfo.isOperatingSystemAtLeast(version)
    }
}
