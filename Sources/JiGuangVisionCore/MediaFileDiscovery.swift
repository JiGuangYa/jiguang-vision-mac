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

public struct MediaFileExclusionResult: Sendable, Equatable {
    public let kept: [URL]
    public let removed: [URL]

    public init(kept: [URL], removed: [URL]) {
        self.kept = kept
        self.removed = removed
    }
}

public enum MediaFileDiscovery {
    /// Output folders created by current and legacy releases. A folder scan
    /// must never feed the app's own results back into a new processing queue.
    public static let generatedOutputDirectoryNames: Set<String> = [
        "JiGuang Vision Output",
        "SnowLeopard Output",
    ]

    /// Recursively discovers supported regular files without following hidden or
    /// package descendants, generated output folders, or caller-provided output
    /// subtrees. This function is synchronous by design so callers can run it on
    /// a utility task and cancel through Swift task cancellation.
    public static func discover(
        in directories: [URL],
        mode: TaskMode,
        excludingSubtrees excludedSubtrees: [URL] = []
    ) throws -> MediaFileDiscoveryResult {
        try discover(in: directories, mode: mode, excludingSubtrees: excludedSubtrees,
                     descendingInto: { _ in true }, unreadable: { _ in })
    }

    /// Automatic discovery must check volume and directory identity before
    /// descent and expose unreadable entries without blocking other inputs.
    package static func discover(
        in directories: [URL], mode: TaskMode, excludingSubtrees excludedSubtrees: [URL],
        descendingInto: (URL) -> Bool, unreadable: @escaping (URL) -> Void
    ) throws -> MediaFileDiscoveryResult {
        let fileManager = FileManager.default
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let excludedRoots = excludedSubtrees.map { canonicalDirectoryURL($0) }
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
                unreadable(directory)
                skippedEntryCount += 1
                continue
            }
            guard !shouldSkipDirectory(directory, excludedRoots: excludedRoots) else {
                skippedEntryCount += 1
                continue
            }

            guard let enumerator = fileManager.enumerator(
                at: directory,
                includingPropertiesForKeys: resourceKeys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { url, _ in
                    unreadable(url)
                    skippedEntryCount += 1
                    return true
                }
            ) else {
                unreadable(directory)
                skippedEntryCount += 1
                continue
            }

            for case let url as URL in enumerator {
                try Task.checkCancellation()
                examinedEntryCount += 1
                let standardized = url.standardizedFileURL
                guard let values = try? standardized.resourceValues(forKeys: Set(resourceKeys)) else {
                    unreadable(standardized)
                    enumerator.skipDescendants()
                    skippedEntryCount += 1
                    continue
                }

                if values.isDirectory == true,
                   (!descendingInto(standardized) || shouldSkipDirectory(standardized, excludedRoots: excludedRoots)) {
                    enumerator.skipDescendants()
                    skippedEntryCount += 1
                    continue
                }

                guard SupportedMedia.accepts(standardized, for: mode) else { continue }
                guard
                      values.isRegularFile == true,
                      values.isSymbolicLink != true else {
                    skippedEntryCount += 1
                    continue
                }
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

    /// Returns whether a file or directory resolves inside any excluded root.
    /// Resolving symlinks keeps a differently named alias from bypassing the
    /// same output-subtree boundary used during recursive discovery.
    public static func isInsideExcludedSubtree(
        _ candidate: URL,
        excludedSubtrees: [URL]
    ) -> Bool {
        guard !excludedSubtrees.isEmpty else { return false }
        let canonicalCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoots = excludedSubtrees.map(canonicalDirectoryURL)
        return canonicalRoots.contains {
            isSameOrDescendant(canonicalCandidate, of: $0)
        }
    }

    /// Applies a newly selected output boundary only to inputs that came from
    /// folder discovery. Explicitly selected files remain intentional even if
    /// they live inside that output tree.
    public static func excludingDiscoveredInputs(
        _ inputs: [URL],
        discoveredPaths: Set<String>,
        excludedSubtrees: [URL]
    ) -> MediaFileExclusionResult {
        guard !inputs.isEmpty, !discoveredPaths.isEmpty, !excludedSubtrees.isEmpty else {
            return MediaFileExclusionResult(kept: inputs, removed: [])
        }
        let canonicalRoots = excludedSubtrees.map(canonicalDirectoryURL)
        var kept: [URL] = []
        var removed: [URL] = []
        kept.reserveCapacity(inputs.count)
        for input in inputs {
            let standardized = input.standardizedFileURL
            guard discoveredPaths.contains(standardized.path) else {
                kept.append(input)
                continue
            }
            let canonical = standardized.resolvingSymlinksInPath()
            if canonicalRoots.contains(where: { isSameOrDescendant(canonical, of: $0) }) {
                removed.append(input)
            } else {
                kept.append(input)
            }
        }
        return MediaFileExclusionResult(kept: kept, removed: removed)
    }

    private static func shouldSkipDirectory(_ directory: URL, excludedRoots: [URL]) -> Bool {
        let canonical = canonicalDirectoryURL(directory)
        if generatedOutputDirectoryNames.contains(where: {
            $0.caseInsensitiveCompare(directory.lastPathComponent) == .orderedSame
                || $0.caseInsensitiveCompare(canonical.lastPathComponent) == .orderedSame
        }) { return true }
        guard !excludedRoots.isEmpty else { return false }
        return excludedRoots.contains { isSameOrDescendant(canonical, of: $0) }
    }

    private static func isSameOrDescendant(_ candidate: URL, of root: URL) -> Bool {
        let candidateComponents = candidate.standardizedFileURL.pathComponents
        let rootComponents = root.standardizedFileURL.pathComponents
        guard candidateComponents.count >= rootComponents.count else { return false }
        return candidateComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }

    private static func canonicalDirectoryURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }
}
