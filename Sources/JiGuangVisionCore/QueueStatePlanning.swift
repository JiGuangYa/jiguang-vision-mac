import Foundation

public struct MediaQueueState: Sendable, Codable, Equatable {
    public let files: [URL]
    public let folderDiscoveredInputPaths: Set<String>
    public let browsingURL: URL?
    public let locks: QueuePresetLocks

    public init(files: [URL] = [], folderDiscoveredInputPaths: Set<String> = [], browsingURL: URL? = nil,
                locks: QueuePresetLocks = QueuePresetLocks()) {
        self.files = files
        self.folderDiscoveredInputPaths = folderDiscoveredInputPaths
        self.browsingURL = browsingURL
        self.locks = locks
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
            browsingURL: browsingURL.flatMap { files.contains($0) ? $0 : nil } ?? files.first,
            locks: locks.keeping(files)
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

    /// Route the other media family to its own queue. An explicit drop
    /// upgrades a file previously found by a folder scan.
    @discardableResult
    public mutating func park(_ urls: [URL], fromFolder: Bool, whileProcessing mode: TaskMode) -> Int {
        let target: TaskMode = mode.expectsImages ? .videoUpscale : .imageUpscale
        let queue = mode.expectsImages ? videos : images
        var seen = Set(queue.files.map(\.standardizedFileURL))
        var discovered = queue.folderDiscoveredInputPaths
        var added: [URL] = []
        for url in urls.map(\.standardizedFileURL) where SupportedMedia.accepts(url, for: target) {
            if !fromFolder { discovered.remove(url.path) }
            guard seen.insert(url).inserted else { continue }
            if fromFolder { discovered.insert(url.path) }
            added.append(url)
        }
        let updated = MediaQueueState(files: queue.files + added, folderDiscoveredInputPaths: discovered,
                                      browsingURL: queue.browsingURL ?? added.first, locks: queue.locks)
        if mode.expectsImages { videos = updated } else { images = updated }
        return added.count
    }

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

public struct FailedRetryPlan: Sendable, Codable, Equatable {
    private var queue: MediaQueueState
    public private(set) var inputs: [URL]

    public init?(queue: MediaQueueState, failures: [BatchProcessingFailure], mode: TaskMode) {
        guard let retryInputs = BatchProcessingFailure.retryableInputs(failures, for: mode) else { return nil }
        let failedPaths = Set(retryInputs.map { $0.standardizedFileURL.path })
        inputs = queue.files.filter { failedPaths.contains($0.standardizedFileURL.path) }
        guard !inputs.isEmpty else { return nil }
        self.queue = queue
    }

    public var coversQueue: Bool { inputs.count == queue.files.count }

    /// A running retry only exposes its own waiting rows. Mirror those edits
    /// in their slots in the full queue, leaving deferred rows in place.
    mutating func apply(_ edit: QueueEdit) {
        var files = queue.files
        var locks = queue.locks
        switch edit {
        case .append(let added):
            files += added
            inputs += added
        case .remove(let removed):
            let paths = Set(removed.map(\.standardizedFileURL))
            files.removeAll { paths.contains($0.standardizedFileURL) }
            inputs.removeAll { paths.contains($0.standardizedFileURL) }
            locks.assign(nil, to: removed)
        case .order(let order):
            let paths = Set(order.map(\.standardizedFileURL))
            func reordering(_ source: [URL]) -> [URL] {
                var iterator = order.makeIterator()
                return source.map { paths.contains($0.standardizedFileURL) ? iterator.next() ?? $0 : $0 }
            }
            files = reordering(files)
            inputs = reordering(inputs)
        case .assign(let preset, let items):
            locks.assign(preset, to: items)
        }
        queue = MediaQueueState(files: files,
            folderDiscoveredInputPaths: queue.folderDiscoveredInputPaths.intersection(files.map { $0.standardizedFileURL.path }),
            browsingURL: queue.browsingURL.flatMap { files.contains($0) ? $0 : nil } ?? files.first, locks: locks)
    }

    /// Only the retry inputs belong to the run and its recovery record.
    /// Keep the other files in their original positions even after a pause.
    public func remainingQueue(after failures: [BatchProcessingFailure]) -> MediaQueueState {
        var finished = Set(inputs.map { $0.standardizedFileURL.path })
        finished.subtract(failures.map { $0.input.standardizedFileURL.path })
        let kept = queue.keeping(queue.files.filter { !finished.contains($0.standardizedFileURL.path) })
        // Inputs appended to the running retry may themselves have failed.
        let known = Set(queue.files.map(\.standardizedFileURL))
        let appended = failures.map(\.input).filter { !known.contains($0.standardizedFileURL) }
        return MediaQueueState(files: kept.files + appended, folderDiscoveredInputPaths: kept.folderDiscoveredInputPaths,
                               browsingURL: kept.browsingURL ?? appended.first, locks: kept.locks)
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
              session.mode == mode, session.options == options,
              session.queueRevision == queueRevision, session.retryPlan == retryPlan,
              session.presetLocks.keeping(remainingInputs) == presetLocks.keeping(session.remainingInputs) else { return nil }
        return session
    }
}
