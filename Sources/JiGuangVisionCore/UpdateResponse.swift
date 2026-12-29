import Foundation

extension UpdateManifest {
    // A feed is a small JSON document. Bound both the network read and the
    // strings rendered outside the scrolling release notes area.
    package static let maximumFeedBytes = 1_048_576

    package static func decodeFeed(_ data: Data, relativeTo feed: URL) throws -> Self {
        guard data.count <= maximumFeedBytes else { throw URLError(.badServerResponse) }
        let manifest = try JSONDecoder().decode(Self.self, from: data)
        let components = manifest.minimumSystemVersion.split(separator: ".", omittingEmptySubsequences: false)
        guard manifest.build > 0, manifest.length > 0,
              !manifest.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              manifest.version.utf8.count <= 80,
              manifest.version.rangeOfCharacter(from: .controlCharacters) == nil,
              (1...3).contains(components.count), components.allSatisfy({ (Int($0) ?? -1) >= 0 }),
              manifest.archiveURL(relativeTo: feed) != nil,
              manifest.archive.rangeOfCharacter(from: .controlCharacters) == nil,
              !manifest.archive.contains("\\") else {
            throw URLError(.badServerResponse)
        }
        return manifest
    }
}

extension UpdateDownloadPolicy {
    /// The system can restart a resume task from zero (200). A 206 has to
    /// describe the remaining suffix of this archive, not an arbitrary slice.
    package static func archiveOffset(
        response: HTTPURLResponse, resuming: Bool, manifestLength: Int64, requestedRange: String?
    ) throws -> Int64 {
        guard manifestLength > 0, acceptsStatusCode(response.statusCode, resuming: resuming) else {
            throw URLError(.badServerResponse)
        }
        let range = response.value(forHTTPHeaderField: "Content-Range")
        if response.statusCode == 200 {
            guard range == nil else { throw URLError(.badServerResponse) }
            return 0
        }
        guard let range, range.lowercased().hasPrefix("bytes ") else { throw URLError(.badServerResponse) }
        let parts = range.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1] == "*" || Int64(parts[1]) == manifestLength else {
            throw URLError(.badServerResponse)
        }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let offset = Int64(bounds[0]), offset > 0, offset < manifestLength,
              Int64(bounds[1]) == manifestLength - 1,
              requestedRange == nil || requestedRange?.lowercased() == "bytes=\(offset)-" else {
            throw URLError(.badServerResponse)
        }
        return offset
    }
}
