import Foundation

public enum RunningQueueError: LocalizedError, Equatable {
    /// The batch has already taken its last item.
    case sealed
    case alreadyStarted
    case notInQueue

    public var errorDescription: String? {
        switch self {
        case .sealed: "当前批次即将结束，不再接受调整。"
        case .alreadyStarted: "这个素材已经开始处理，不能移动或移除。"
        case .notInQueue: "这个素材不在等待处理的队列里。"
        }
    }
}

/// The only owner of a running batch: which inputs wait, which have started,
/// and the recovery record of both. The processor takes work from it and the
/// app edits it, so a removed input can never be processed and an accepted one
/// can never be forgotten.
///
/// `editLock` makes "check, write the recovery journal, change memory" one
/// step. `stateLock` only guards memory, so reading the queue for display does
/// not wait for the disk.
public final class RunningQueue: @unchecked Sendable {
    private let editLock = NSLock()
    private let stateLock = NSLock()
    private let store: ProcessingSessionStore
    private var currentSession: PendingProcessingSession
    private var unstarted: [URL]
    private var unstartedPaths: Set<String>
    private var active: [URL] = []
    private var sealed = false
    private var draining = false
    private let onCommit: (@Sendable (ProcessingHistoryEntry) -> Void)?
    private var waveClock: ProcessingTimeEstimate?
    private var waveRecipe: QueueRecipe?
    private var grouped = false
    private var paused = false

    /// `session` must already be saved in `store`.
    public init(session: PendingProcessingSession, store: ProcessingSessionStore,
                onCommit: (@Sendable (ProcessingHistoryEntry) -> Void)? = nil) {
        self.onCommit = onCommit
        self.store = store
        currentSession = session
        var paths = Set<String>()
        unstarted = session.remainingInputs.map(\.standardizedFileURL).filter { paths.insert($0.path).inserted }
        unstartedPaths = paths
    }

    public var session: PendingProcessingSession { stateLock.withLock { currentSession } }
    /// Taken by the processor and not finished yet.
    public var activeInputs: [URL] { stateLock.withLock { active } }
    /// In the order they will be processed.
    public var unstartedInputs: [URL] { stateLock.withLock { unstarted } }
    /// Inputs that still have to finish, started or not.
    public var openCount: Int { stateLock.withLock { unstarted.count + active.count } }
    public var isSealed: Bool { stateLock.withLock { sealed } }

    public func isEditable(_ input: URL) -> Bool {
        let path = input.standardizedFileURL.path
        return stateLock.withLock {
            !sealed && unstartedPaths.contains(path) && currentSession.publishedRanges(for: input).isEmpty
        }
    }

    // MARK: Edits

    public func append(_ inputs: [URL]) throws -> (added: [URL], duplicates: [URL]) {
        try editLock.withLock {
            guard !isSealed else { throw RunningQueueError.sealed }
            var candidate = session
            let normalized = inputs.map(\.standardizedFileURL)
            let added = candidate.appendPendingInputs(normalized)
            var unique = Set(added)
            let duplicates = normalized.filter { unique.remove($0) == nil }
            guard !added.isEmpty else { return (added, duplicates) }
            let next = try commit(.append(added))
            stateLock.withLock {
                currentSession = next
                unstarted += added
                unstartedPaths.formUnion(added.map(\.path))
            }
            return (added, duplicates)
        }
    }

    public func remove(_ input: URL) throws {
        try remove([input])
    }

    public func remove(_ inputs: [URL]) throws {
        guard !inputs.isEmpty else { return }
        try editLock.withLock {
            let items = try inputs.map { try editableItem($0).item }
            let paths = Set(items.map(\.path))
            let next = try commit(.remove(items))
            stateLock.withLock {
                currentSession = next
                unstarted.removeAll { paths.contains($0.path) }
                unstartedPaths.subtract(paths)
            }
        }
    }

    public func assign(_ preset: ProcessingPreset?, to inputs: [URL]) throws {
        guard !inputs.isEmpty else { return }
        try editLock.withLock {
            let items = try inputs.map { try editableItem($0).item }
            let snapshot = session
            var locks = snapshot.presetLocks
            locks.assign(preset, to: items)
            _ = try locks.recipes(for: items, mode: snapshot.mode, options: snapshot.options)
            let next = try commit(.assign(locks[items[0]], items))
            stateLock.withLock { currentSession = next }
        }
    }

    /// Call with editLock held. Publish only after the whole change is durable.
    private func commit(_ edit: QueueEdit) throws -> PendingProcessingSession {
        var next = session
        guard next.queueRevision < .max else { throw RunningQueueError.sealed }
        let revision = next.queueRevision + 1
        next.apply(edit, revision: revision)
        try store.appendEdit(edit, revision: revision, to: next.identifier)
        return next
    }

    /// `index` is the wanted position among `unstartedInputs`.
    public func move(_ input: URL, to index: Int) throws {
        try editLock.withLock {
            let (item, waiting) = try editableItem(input)
            var order = waiting.filter { $0.path != item.path }
            order.insert(item, at: min(max(0, index), order.count))
            guard order != waiting else { return }
            try reorder(order)
        }
    }

    /// Moves several waiting inputs together, keeping their relative order.
    /// `index` counts the waiting inputs that stay in front of them.
    @discardableResult
    public func move(_ inputs: [URL], after index: Int) throws -> [URL] {
        try editLock.withLock {
            let items = try inputs.map { try editableItem($0).item }
            let moving = Set(items.map(\.path)), waiting = unstartedInputs
            var order = waiting.filter { !moving.contains($0.path) }
            order.insert(contentsOf: waiting.filter { moving.contains($0.path) }, at: min(max(0, index), order.count))
            if order != waiting { try reorder(order) }
            return order
        }
    }

    /// Call with `editLock` held.
    private func reorder(_ order: [URL]) throws {
        let waiting = Set(order.map(\.path))
        var iterator = order.makeIterator()
        // Started and failed inputs keep their place in the recovery record.
        let remaining = session.remainingInputs.map { waiting.contains($0.standardizedFileURL.path) ? iterator.next() ?? $0 : $0 }
        let next = try commit(.order(remaining))
        stateLock.withLock {
            currentSession = next
            unstarted = order
        }
    }

    /// Call with `editLock` held.
    private func editableItem(_ input: URL) throws -> (item: URL, waiting: [URL]) {
        let item = input.standardizedFileURL
        return try stateLock.withLock {
            guard !sealed else { throw RunningQueueError.sealed }
            guard !active.contains(where: { $0.path == item.path }) else { throw RunningQueueError.alreadyStarted }
            guard unstartedPaths.contains(item.path) else { throw RunningQueueError.notInQueue }
            guard currentSession.publishedRanges(for: item).isEmpty else { throw RunningQueueError.alreadyStarted }
            return (item, unstarted)
        }
    }

    // MARK: Processing

    /// A second consumer could otherwise claim subsequent waves, overwriting
    /// the first wave's timer and bypassing its concurrency and ordering limits.
    package func beginDraining() throws {
        try editLock.withLock {
            try stateLock.withLock {
                guard !sealed, !draining else { throw RunningQueueError.sealed }
                draining = true
            }
        }
    }

    public func setTimingPaused(_ value: Bool) {
        stateLock.withLock {
            paused = value
            waveClock?.setPaused(value, at: ProcessInfo.processInfo.systemUptime)
        }
    }

    /// Called with stateLock held. A restored rename and a normal completion
    /// must enqueue the very same history entry, including its UUID.
    private func historyEntry(input: URL, output: URL) -> ProcessingHistoryEntry? {
        guard onCommit != nil, let waveClock else { return nil }
        if let intent = currentSession.videoIntent, intent.input == input.standardizedFileURL,
           intent.output == output.standardizedFileURL { return intent.history }
        let elapsed = waveClock.elapsed(at: ProcessInfo.processInfo.systemUptime)
        return ProcessingHistoryEntry(input: input, output: output, elapsed: elapsed,
                                      grouped: grouped, session: currentSession, executed: waveRecipe)
    }

    package func prepareVideoPublication(input: URL, staged: URL, output: URL, job: String?) throws {
        try editLock.withLock {
            let (id, index, history) = try stateLock.withLock {
                guard !sealed, !currentSession.mode.expectsImages, active == [input.standardizedFileURL] else {
                    throw RunningQueueError.sealed
                }
                return (currentSession.identifier, currentSession.publishedRanges(for: input).count,
                        historyEntry(input: input, output: output))
            }
            let intent = try VideoPublicationIntent(staged: staged, output: output, input: input,
                                                    index: index, job: job, history: history)
            try store.appendVideoPublication(intent, to: id)
            stateLock.withLock { currentSession.prepareVideoPublication(intent) }
        }
    }

    /// Durable acknowledgement for a processing checkpoint: the change is in
    /// the recovery journal before memory shows it.
    public func record(_ change: ProcessingSessionChange) throws {
        switch change {
        case .completed, .workDirectory: break
        case .appendedInputs, .reorderedInputs, .removedInput:
            throw ProcessorError.invalidOptions("请通过运行队列调整素材")
        }
        var entry: ProcessingHistoryEntry?
        // The rename already succeeded, including when the journal write
        // below fails and the GUI must repair the complete snapshot.
        defer { if let entry { onCommit?(entry) } }
        try editLock.withLock {
            if onCommit != nil, case .completed(let input, let output) = change {
                entry = stateLock.withLock { historyEntry(input: input, output: output) }
            }
            if let entry {
                try store.appendCompletion(change, history: entry, to: session.identifier)
            } else {
                try store.append([change], to: session.identifier)
            }
            stateLock.withLock {
                switch change {
                case .completed(let input, let output):
                    currentSession.markCompleted(input: input, output: output)
                    if !grouped, waveClock != nil, currentSession.nextVideoRange(for: input) != nil {
                        let now = ProcessInfo.processInfo.systemUptime
                        waveClock = ProcessingTimeEstimate(start: now, estimatedSeconds: nil)
                        waveClock?.setPaused(paused, at: now)
                    }
                case .workDirectory(let directory): currentSession.registerWorkDirectory(directory)
                case .appendedInputs, .reorderedInputs, .removedInput: break
                }
            }
        }
    }

    var planningSnapshot: (waiting: [URL], locks: QueuePresetLocks, revision: UInt64) {
        stateLock.withLock { (unstarted, currentSession.presetLocks, currentSession.queueRevision) }
    }

    /// Hands out the first `count` waiting inputs if they are still the ones
    /// the caller planned for. Returns nil when an edit changed them in the
    /// meantime, and an empty list, sealing the queue, when nothing waits.
    package func claim(_ planned: [URL], revision: UInt64, recipe: QueueRecipe? = nil) -> [URL]? {
        editLock.withLock {
            stateLock.withLock {
                guard !sealed else { return [] }
                guard revision == currentSession.queueRevision else { return nil }
                guard !unstarted.isEmpty else { sealed = true; return [] }
                guard !planned.isEmpty, planned.count <= unstarted.count,
                      zip(planned, unstarted).allSatisfy({ $0 == $1 }) else { return nil }
                unstarted.removeFirst(planned.count)
                unstartedPaths.subtract(planned.map(\.path))
                active += planned
                if onCommit != nil {
                    let now = ProcessInfo.processInfo.systemUptime
                    waveClock = ProcessingTimeEstimate(start: now, estimatedSeconds: nil)
                    waveRecipe = recipe
                    waveClock?.setPaused(paused, at: now)
                    grouped = planned.count > 1
                }
                return planned
            }
        }
    }

    /// Finished either way. A failed input stays in the recovery record.
    func finish(_ input: URL) {
        let path = input.standardizedFileURL.path
        stateLock.withLock { active.removeAll { $0.path == path } }
    }

    /// No more edits: the batch ended early.
    package func seal() {
        editLock.withLock {
            stateLock.withLock {
                sealed = true
                active.removeAll()
                waveRecipe = nil
                waveClock = nil
            }
        }
    }
}
