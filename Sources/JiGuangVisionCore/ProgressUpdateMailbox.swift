import Foundation

/// Collects progress callbacks produced faster than the UI can reasonably
/// render them. Consecutive stage updates describe replaceable presentation
/// state, while logs and lifecycle events remain ordered and lossless.
public final class ProgressUpdateMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pendingUpdates: [ProgressUpdate] = []
    private var drainIsScheduled = false

    public init() {}

    /// Returns true only for the callback that must schedule the next drain.
    /// Further submissions join that drain instead of creating more tasks.
    @discardableResult
    public func submit(_ update: ProgressUpdate) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        // A resize or quality stage can arrive before the UI drains the only
        // cost sample for an image. Only a newer sample for the same model
        // can replace one already queued.
        if update.kind.isReplaceableStage,
           let previous = pendingUpdates.last, previous.kind.isReplaceableStage,
           previous.aiCostSample == nil || previous.aiCostSample?.key == update.aiCostSample?.key {
            pendingUpdates[pendingUpdates.count - 1] = update
        } else {
            pendingUpdates.append(update)
        }

        guard !drainIsScheduled else { return false }
        drainIsScheduled = true
        return true
    }

    /// Draining and clearing the scheduled flag are one atomic operation. An
    /// update arriving immediately afterwards schedules a fresh drain, so no
    /// callback can be stranded by a race at the boundary.
    public func drain() -> [ProgressUpdate] {
        lock.lock()
        defer { lock.unlock() }
        let updates = pendingUpdates
        pendingUpdates.removeAll(keepingCapacity: true)
        drainIsScheduled = false
        return updates
    }

    public var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pendingUpdates.count
    }
}

private extension ProgressUpdate.Kind {
    var isReplaceableStage: Bool {
        if case .stage = self { return true }
        return false
    }
}
