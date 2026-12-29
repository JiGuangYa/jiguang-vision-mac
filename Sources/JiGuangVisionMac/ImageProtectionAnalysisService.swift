import Foundation
import JiGuangVisionCore

struct ProtectionEditorMedia: @unchecked Sendable {
    let media: WorkspaceMedia
    let hash: String
    let automatic: [ImageProtectionRectangle]
    let faces: [ImageProtectionRectangle]
    let detectionFailed: Bool
}

private final class ProtectionAnalysisCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}

/// Opening and cancelling sheets rapidly must not accumulate detached Vision
/// requests. Drain the physical request before starting its replacement.
final class ImageProtectionAnalysisService: @unchecked Sendable {
    static let shared = ImageProtectionAnalysisService()
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    private var active = 0
    private var peak = 0
    struct Diagnostics: Sendable { let active: Int; let peak: Int }
    var diagnostics: Diagnostics { lock.withLock { Diagnostics(active: active, peak: peak) } }

    func load(_ input: URL, automatic: Bool, faces: Bool = false) async throws -> ProtectionEditorMedia {
        try Task.checkCancellation()
        let cancellation = ProtectionAnalysisCancellation()
        let task = enqueue(input, automatic: automatic, faces: faces, cancellation: cancellation)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            cancellation.cancel(); task.cancel()
        }
    }

    private func enqueue(_ input: URL, automatic: Bool, faces: Bool,
                         cancellation: ProtectionAnalysisCancellation) -> Task<ProtectionEditorMedia, Error> {
        lock.withLock {
            let previous = tail
            let task = Task.detached(priority: .userInitiated) { [self] in
                await previous?.value
                try cancellation.check()
                lock.withLock { active += 1; peak = max(peak, active) }
                defer { lock.withLock { active -= 1 } }
                let before = try WorkspaceSourceRevision(input)
                let hash = try PhotoFidelityProcessor.sourceSHA256(input, checkCancellation: { try cancellation.check() })
                let media = try await WorkspaceMediaLoader.shared.load(input, maximumPixel: 2048)
                try cancellation.check()
                var boxes: [ImageProtectionRectangle] = [], failed = false
                if automatic {
                    do {
                        boxes = try autoreleasepool {
                            try PhotoFidelityProcessor.detectText(in: media.image, checkCancellation: { try cancellation.check() })
                        }
                    } catch {
                        try cancellation.check()
                        failed = true
                    }
                }
                var detectedFaces: [ImageProtectionRectangle] = []
                if faces {
                    do {
                        detectedFaces = try autoreleasepool {
                            try PhotoFidelityProcessor.detectFaces(in: media.image, checkCancellation: { try cancellation.check() })
                        }
                    } catch {
                        try cancellation.check()
                        failed = true
                    }
                }
                try cancellation.check()
                guard before == media.sourceRevision, before == (try WorkspaceSourceRevision(input)) else {
                    throw WorkspaceMediaError.sourceChanged
                }
                return ProtectionEditorMedia(media: media, hash: hash, automatic: boxes, faces: detectedFaces, detectionFailed: failed)
            }
            tail = Task { _ = try? await task.value }
            return task
        }
    }
}
