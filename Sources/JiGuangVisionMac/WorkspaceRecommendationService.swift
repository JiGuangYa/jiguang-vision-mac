import Foundation
import JiGuangVisionCore

struct WorkspaceRecommendation: Sendable {
    let sourceRevision: WorkspaceSourceRevision
    let decision: ModelRecommendationDecision?
}

/// The existing analyzer owns a detached Vision task. Cancelling its caller
/// does not stop that task, so serialize GUI requests until the physical work
/// drains. Superseded queued requests skip analysis and never publish results.
/// CLI classification policy and processing parameters remain unchanged.
final class WorkspaceRecommendationService: @unchecked Sendable {
    static let shared = WorkspaceRecommendationService()
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    private var active = 0
    private var peak = 0
    private var completed = 0
    struct Diagnostics: Sendable { let active: Int; let peak: Int; let completed: Int }
    var diagnostics: Diagnostics { lock.withLock { Diagnostics(active: active, peak: peak, completed: completed) } }

    func analyze(_ url: URL, expectsImages: Bool) async -> WorkspaceRecommendation? {
        guard !Task.isCancelled else { return nil }
        let task = enqueue(url, expectsImages: expectsImages)
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func enqueue(_ url: URL, expectsImages: Bool) -> Task<WorkspaceRecommendation?, Never> {
        lock.withLock {
            let previous = tail
            let task = Task.detached(priority: .utility) { [self] () -> WorkspaceRecommendation? in
                await previous?.value
                guard !Task.isCancelled, let revision = try? WorkspaceSourceRevision(url) else { return nil }
                lock.withLock { active += 1; peak = max(peak, active) }
                defer { lock.withLock { active -= 1; completed += 1 } }
                let decision = await VisualContentAnalyzer.analyze(urls: [url], expectsImages: expectsImages, sampleLimit: 1)
                guard !Task.isCancelled, (try? WorkspaceSourceRevision(url)) == revision else { return nil }
                return WorkspaceRecommendation(sourceRevision: revision, decision: decision)
            }
            tail = Task { _ = await task.value }
            return task
        }
    }
}
