import Foundation

public struct MediaFileDiscoveryResult: Sendable, Equatable {
    public let files: [URL]
    public let examinedEntryCount: Int
    public let skippedEntryCount: Int

    public init(files: [URL], examinedEntryCount: Int, skippedEntryCount: Int) {
        self.files = files
        self.examinedEntryCount = examinedEntryCount
        self.skippedEntryCount = skippedEntryCount
    }
}

public enum MediaFileDiscovery {
    /// Recursively discovers supported regular files without following hidden or
    /// package descendants. This function is synchronous by design so callers can
    /// run it on a utility task and cancel through Swift task cancellation.
    public static func discover(
        in directories: [URL],
        mode: TaskMode
    ) throws -> MediaFileDiscoveryResult {
        let fileManager = FileManager.default
        let resourceKeys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        var files: [URL] = []
        var seenFiles = Set<URL>()
        var seenDirectories = Set<URL>()
        var examinedEntryCount = 0
        var skippedEntryCount = 0

        for suppliedDirectory in directories {
            try Task.checkCancellation()
            let directory = suppliedDirectory.standardizedFileURL
            guard seenDirectories.insert(directory).inserted else { continue }

            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: directory.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                skippedEntryCount += 1
                continue
            }

            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: resourceKeys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in
                    skippedEntryCount += 1
                    return true
                }
            ) else {
                skippedEntryCount += 1
                continue
            }

            for case let url as URL in enumerator {
                try Task.checkCancellation()
                examinedEntryCount += 1
                guard SupportedMedia.accepts(url, for: mode) else { continue }
                guard let values = try? url.resourceValues(forKeys: Set(resourceKeys)),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true else {
                    skippedEntryCount += 1
                    continue
                }
                let standardized = url.standardizedFileURL
                if seenFiles.insert(standardized).inserted {
                    files.append(standardized)
                }
            }
        }

        files.sort { lhs, rhs in
            lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
        return MediaFileDiscoveryResult(
            files: files,
            examinedEntryCount: examinedEntryCount,
            skippedEntryCount: skippedEntryCount
        )
    }
}
