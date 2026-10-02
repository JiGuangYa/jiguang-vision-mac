import Foundation
import ImageIO
import UniformTypeIdentifiers

private actor RequestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@main
struct WorkspaceRecommendationTests {
    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("advice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("current.png")
        let context = CGContext(data: nil, width: 2400, height: 1600, bitsPerComponent: 8, bytesPerRow: 9600,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.65, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1600))
        context.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1))
        context.fillEllipse(in: CGRect(x: 450, y: 300, width: 1100, height: 1100))
        let destination = CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let original = try Data(contentsOf: source)
        let service = WorkspaceRecommendationService()
        let initialRevision = try WorkspaceSourceRevision(source)
        let initial = await service.analyze(source, expectsImages: true)
        precondition(initial?.sourceRevision == initialRevision && initial?.decision != nil)

        // Cancellation before entering the service must not schedule Vision.
        let gate = RequestGate()
        let countBeforeCancellation = service.diagnostics.completed
        let preCancelled = (0..<24).map { _ in Task {
            await gate.wait()
            return await service.analyze(source, expectsImages: true)
        } }
        for task in preCancelled { task.cancel() }
        await gate.open()
        for task in preCancelled { let result = await task.value; precondition(result == nil) }
        precondition(service.diagnostics.completed == countBeforeCancellation)

        // Observe an actual running classifier, then supersede it. The Core
        // detached work drains, but no result escapes and no next worker overlaps.
        func waitForActive() async throws {
            for _ in 0..<10_000 {
                if service.diagnostics.active == 1 { return }
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            throw NSError(domain: "RecommendationTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No active Vision worker observed"])
        }
        let active = Task { await service.analyze(source, expectsImages: true) }
        try await waitForActive()
        active.cancel()
        let queued = (0..<24).map { _ in Task { await service.analyze(source, expectsImages: true) } }
        try await Task.sleep(nanoseconds: 2_000_000)
        for task in queued { task.cancel() }
        let cancelledResult = await active.value
        precondition(cancelledResult == nil, "Cancelled active analysis must not publish")
        for task in queued { let result = await task.value; precondition(result == nil) }
        precondition(service.diagnostics.active == 0 && service.diagnostics.peak == 1)

        let burst = (0..<12).map { _ in Task { await service.analyze(source, expectsImages: true) } }
        for task in burst {
            let result = await task.value
            precondition(result?.sourceRevision == initialRevision && result?.decision != nil)
        }
        precondition(service.diagnostics.peak == 1 && service.diagnostics.active == 0)

        // The same bytes atomically replaced are still a different source version.
        let mutating = Task { await service.analyze(source, expectsImages: true) }
        try await waitForActive()
        try original.write(to: source, options: .atomic)
        let changedDuringAnalysis = await mutating.value
        precondition(changedDuringAnalysis == nil, "Analysis of a superseded source must not publish")
        let revised = await service.analyze(source, expectsImages: true)
        let revisedStamp = try WorkspaceSourceRevision(source)
        precondition(revised?.sourceRevision == revisedStamp && revisedStamp != initialRevision)
        precondition(revised?.decision != nil)

        try Data("invalid image".utf8).write(to: source)
        let corrupt = await service.analyze(source, expectsImages: true)
        precondition(corrupt?.decision == nil, "Corrupt input must not reuse prior advice")
        try FileManager.default.removeItem(at: source)
        let missing = await service.analyze(source, expectsImages: true)
        precondition(missing == nil)
        try original.write(to: source)
        let repaired = await service.analyze(source, expectsImages: true)
        precondition(repaired?.decision != nil && service.diagnostics.active == 0 && service.diagnostics.peak == 1)
        print("Workspace recommendation tests passed: real Vision, source identity, 24 pre-cancellations, active cancellation/drain, 24 cancelled queued requests, 12 concurrent requests with peak worker 1, in-flight source mutation, corrupt/missing input and repair.")
    }
}
