import Foundation

public struct MediaQueueState: Sendable {
    public let files: [URL]
    public let folderDiscoveredInputPaths: Set<String>
    public let browsingURL: URL?

    public init(files: [URL] = [], folderDiscoveredInputPaths: Set<String> = [], browsingURL: URL? = nil) {
        self.files = files
        self.folderDiscoveredInputPaths = folderDiscoveredInputPaths
        self.browsingURL = browsingURL
    }

    public func supported(in mode: TaskMode) -> Self {
        keeping(files.filter { SupportedMedia.accepts($0, for: mode) })
    }

    package func browsingURLAfterRetry(reconciled: URL?) -> URL? {
        // A pause narrows the visible queue to the retry inputs. Its cursor
        // is only a fallback when the plan has no selection to restore.
        browsingURL ?? reconciled
    }

    fileprivate func keeping(_ files: [URL]) -> Self {
        let paths = Set(files.map { $0.standardizedFileURL.path })
        return Self(
            files: files,
            folderDiscoveredInputPaths: folderDiscoveredInputPaths.intersection(paths),
            browsingURL: browsingURL.flatMap { files.contains($0) ? $0 : nil } ?? files.first
        )
    }

    fileprivate func excludingDiscoveredInputs(in directory: URL) -> Self {
        let filtered = MediaFileDiscovery.excludingDiscoveredInputs(
            files, discoveredPaths: folderDiscoveredInputPaths, excludedSubtrees: [directory]
        )
        return filtered.removed.isEmpty ? self : keeping(filtered.kept)
    }
}

public struct ParkedMediaQueues: Sendable {
    private var images = MediaQueueState()
    private var videos = MediaQueueState()

    public init() {}

    public var files: [URL] { images.files + videos.files }

    public mutating func swap(outgoing: MediaQueueState, from mode: TaskMode) -> MediaQueueState {
        // Move the incoming queue out of its slot. A stale parked copy would
        // count the active files twice on the next output-directory change.
        if mode.expectsImages {
            images = outgoing
            defer { videos = MediaQueueState() }
            return videos
        }
        videos = outgoing
        defer { images = MediaQueueState() }
        return images
    }

    public mutating func applyOutputBoundary(
        _ directory: URL, current: MediaQueueState
    ) -> (queue: MediaQueueState, removedCount: Int) {
        let previousCount = current.files.count + images.files.count + videos.files.count
        let queue = current.excludingDiscoveredInputs(in: directory)
        images = images.excludingDiscoveredInputs(in: directory)
        videos = videos.excludingDiscoveredInputs(in: directory)
        return (queue, previousCount - queue.files.count - images.files.count - videos.files.count)
    }
}

public struct FailedRetryPlan: Sendable {
    private let queue: MediaQueueState
    public let inputs: [URL]

    public init?(queue: MediaQueueState, failures: [BatchProcessingFailure], mode: TaskMode) {
        guard let retryInputs = BatchProcessingFailure.retryableInputs(failures, for: mode) else { return nil }
        let failedPaths = Set(retryInputs.map { $0.standardizedFileURL.path })
        inputs = queue.files.filter { failedPaths.contains($0.standardizedFileURL.path) }
        guard !inputs.isEmpty else { return nil }
        self.queue = queue
    }

    public var coversQueue: Bool { inputs.count == queue.files.count }

    /// Only the retry inputs belong to the run and its recovery record.
    /// Keep the other files in their original positions even after a pause.
    public func remainingQueue(after failures: [BatchProcessingFailure]) -> MediaQueueState {
        var finished = Set(inputs.map { $0.standardizedFileURL.path })
        finished.subtract(failures.map { $0.input.standardizedFileURL.path })
        return queue.keeping(queue.files.filter { !finished.contains($0.standardizedFileURL.path) })
    }
}

extension ProcessingOptions {
    /// Callers without an input list still validate the entire recipe.
    public func hasDisplaySizingConflict(for inputs: [URL]?) -> Bool {
        if imageAIStrength != 1 || protectImageText || protectImageFaces { return true }
        let protected = Set(imageProtectionSelections.compactMap {
            $0.rectangles.isEmpty ? nil : $0.input.standardizedFileURL
        })
        guard !protected.isEmpty else { return false }
        guard let inputs else { return true }
        return inputs.contains { protected.contains($0.standardizedFileURL) }
    }

    /// MediaProcessor validates its options again without the queue. Only
    /// omit unrelated boxes from this execution copy, never from the recipe.
    /// Ranges of files that take no part are left out in the same way.
    public func processingOptions(for inputs: [URL]) -> Self {
        var copy = self
        let files = Set(inputs.map(\.standardizedFileURL))
        copy.videoRangeSelections.removeAll { !files.contains($0.input.standardizedFileURL) }
        if imageOutputSizing != .scale, !imageProtectionSelections.isEmpty,
           !hasDisplaySizingConflict(for: inputs) {
            copy.imageProtectionSelections = []
        }
        return copy
    }
}

public enum RecoveryCardAction: Sendable {
    case restore
    case reload

    public static func available(isPrepared: Bool, preflightFailed: Bool) -> Self? {
        guard isPrepared else { return .restore }
        return preflightFailed ? .reload : nil
    }
}

extension PendingProcessingSession {
    public func refreshed(from session: Self?) -> Self? {
        guard let session, session.identifier == identifier,
              session.mode == mode, session.options == options else { return nil }
        return session
    }
}
