import Foundation
import JiGuangVisionCore

/// Share the inspector's automatic scan with the queue estimate. A waiter
/// leaving an old input cancels the scan when nobody still needs its result.
actor VideoGeometryInspection {
    static let shared = VideoGeometryInspection()

    private struct Key: Equatable {
        let input: URL
        let revision: WorkspaceSourceRevision
        let settings: VideoGeometry
        let ffmpeg: URL
    }

    private struct Scan {
        let key: Key
        let task: Task<VideoGeometryPlan?, Error>
        var waiters: Set<UUID>
    }

    private var scans: [Scan] = []
    private var recent: [(Key, VideoGeometryPlan)] = []

    func plan(input: URL, probe: MediaProbe, settings: VideoGeometry, ffmpeg: URL) async throws -> VideoGeometryPlan? {
        guard settings != .init() else { return nil }
        try Task.checkCancellation()
        guard settings.crop == .automatic else { return try VideoGeometryPlan(probe: probe, geometry: settings) }
        let key = try Key(input: input, revision: WorkspaceSourceRevision(input), settings: settings, ffmpeg: ffmpeg)
        if let hit = recent.last(where: { $0.0 == key }) { return hit.1 }
        let id = UUID()
        let task: Task<VideoGeometryPlan?, Error>
        if let index = scans.firstIndex(where: { $0.key == key }) {
            task = scans[index].task
            scans[index].waiters.insert(id)
        } else {
            task = Task.detached(priority: .utility) {
                try await MediaProcessor().resolveVideoGeometry(input, probe: probe, settings: settings, ffmpeg: ffmpeg)
            }
            scans.append(Scan(key: key, task: task, waiters: [id]))
        }
        defer { leave(id) }
        let plan = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { await self.leave(id) }
        }
        try Task.checkCancellation()
        guard try WorkspaceSourceRevision(input) == key.revision else { throw WorkspaceMediaError.sourceChanged }
        if let plan, !recent.contains(where: { $0.0 == key }) {
            if recent.count >= 32 { recent.removeFirst() }
            recent.append((key, plan))
        }
        return plan
    }

    private func leave(_ id: UUID) {
        guard let index = scans.firstIndex(where: { $0.waiters.contains(id) }) else { return }
        scans[index].waiters.remove(id)
        if scans[index].waiters.isEmpty { scans.remove(at: index).task.cancel() }
    }
}
