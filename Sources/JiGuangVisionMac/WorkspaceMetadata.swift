import Foundation
import JiGuangVisionCore

/// A path can be overwritten in place or atomically replaced by an editor.
private struct SourceKey: Hashable, Sendable {
    let url: URL
    let revision: WorkspaceSourceRevision
}

/// Actor-local LRU. The video cache also limits the total number of timestamps
/// retained for variable-frame-rate inputs.
private struct SourceCache<Value> {
    private struct Entry {
        let value: Value
        let cost: Int
        var lastUse: UInt64
    }
    private var entries: [SourceKey: Entry] = [:]
    private var clock: UInt64 = 0
    private var cost = 0
    private let capacity: Int
    private let costLimit: Int

    init(capacity: Int, costLimit: Int = .max) {
        self.capacity = capacity
        self.costLimit = costLimit
    }

    mutating func removeAll() {
        entries.removeAll()
        cost = 0
    }

    mutating func value(for key: SourceKey) -> Value? {
        guard let entry = entries[key] else { return nil }
        clock &+= 1
        entries[key]?.lastUse = clock
        return entry.value
    }

    mutating func insert(_ value: Value, for key: SourceKey, cost newCost: Int = 0) {
        guard newCost <= costLimit else { return }
        cost -= entries.removeValue(forKey: key)?.cost ?? 0
        while entries.count >= capacity || cost + newCost > costLimit,
              let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse }) {
            cost -= oldest.value.cost
            entries[oldest.key] = nil
        }
        clock &+= 1
        entries[key] = Entry(value: value, cost: newCost, lastUse: clock)
        cost += newCost
    }
}

actor WorkspaceImageMetadata {
    static let shared = WorkspaceImageMetadata()

    /// Keep just the UI metadata, not the per-frame delay and offset arrays.
    struct Animation: Equatable, Sendable {
        let format: AnimatedImage.Format
        let frameCount: Int
    }
    private enum Picture { case still, animated(Animation) }
    private var pictures = SourceCache<Picture>(capacity: 512)

    // Observe actual lookups in the isolated GUI test. Never log source names.
    private let smokeCounts = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"]
        .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0).appendingPathComponent("image-cache-counts") }
    private var reads = 0
    private var hits = 0

    private func recordLookup(hit: Bool) {
        guard let smokeCounts else { return }
        if hit { hits += 1 } else { reads += 1 }
        try? Data("\(reads) \(hits)".utf8).write(to: smokeCounts, options: .atomic)
    }

    func purge() { pictures.removeAll() }

    func animation(for url: URL, revision: WorkspaceSourceRevision? = nil) -> Animation? {
        guard AnimatedImage.fileExtensions.contains(url.pathExtension.lowercased()),
              let revision = revision ?? (try? WorkspaceSourceRevision(url)) else { return nil }
        let key = SourceKey(url: url, revision: revision)
        if let cached = pictures.value(for: key) {
            recordLookup(hit: true)
            if case .animated(let animation) = cached { return animation }
            return nil
        }
        let animation = (try? AnimatedImage.read(url)).map { Animation(format: $0.format, frameCount: $0.frameCount) }
        recordLookup(hit: false)
        guard (try? WorkspaceSourceRevision(url)) == revision else { return nil }
        pictures.insert(animation.map(Picture.animated) ?? .still, for: key)
        return animation
    }

    func findAnimations(in files: [URL]) -> [URL: Animation] {
        var found: [URL: Animation] = [:]
        for url in files {
            if Task.isCancelled { break }
            if let animation = animation(for: url) { found[url] = animation }
        }
        return found
    }

    private func pixelSize(for url: URL) async -> ComparisonPixelSize? {
        let loader = WorkspaceMediaLoader.shared
        if let media = loader.cachedMedia(for: url) ?? loader.cachedMedia(for: url, maximumPixel: 256),
           media.pixelWidth > 0, media.pixelHeight > 0 {
            return ComparisonPixelSize(width: media.pixelWidth, height: media.pixelHeight)
        }
        return await ComparisonImagePipeline.shared.cachedPixelSize(at: url)
    }

    func sourceSizes(for files: [URL]) async throws -> [URL: ComparisonPixelSize] {
        var sizes: [URL: ComparisonPixelSize] = [:]
        for url in files {
            try Task.checkCancellation()
            sizes[url] = await pixelSize(for: url)
        }
        return sizes
    }

    func workloads(for files: [URL]) async -> [ImageWorkload] {
        var workloads: [ImageWorkload] = []
        for url in files {
            if Task.isCancelled { break }
            guard let size = await pixelSize(for: url) else { continue }
            let frames = animation(for: url)?.frameCount ?? 1
            workloads.append(ImageWorkload(width: size.width, height: size.height, frameCount: frames))
        }
        return workloads
    }
}

actor WorkspaceVideoMetadata {
    static let shared = WorkspaceVideoMetadata()

    struct Source: Sendable {
        let probe: MediaProbe
        let fieldOrder: VideoFieldOrder?
    }

    private var sources = SourceCache<Source>(capacity: 128, costLimit: 2_000_000)
    private var pending: [SourceKey: Task<Source, Error>] = [:]
    private var workloads = SourceCache<VideoWorkload>(capacity: 500)
    private var pendingWorkloads: [SourceKey: Task<VideoWorkload?, Never>] = [:]

    func purge() {
        sources.removeAll()
        workloads.removeAll()
    }

    /// A new view can join an already-running probe, even if the previous
    /// view was cancelled by a mode switch. Debounce only cold misses.
    func source(for url: URL, ffprobe: URL, ffmpeg: URL) async throws -> Source {
        let key = SourceKey(url: url, revision: try WorkspaceSourceRevision(url))
        if let source = sources.value(for: key) { return source }
        if let task = pending[key] { return try await task.value }
        try await Task.sleep(for: .milliseconds(250))
        try Task.checkCancellation()
        if let source = sources.value(for: key) { return source }
        if let task = pending[key] { return try await task.value }

        let task = Task.detached(priority: .utility) {
            let processor = MediaProcessor()
            let probe = try await processor.probe(url, ffprobe: ffprobe)
            let order = try await processor.detectedFieldOrder(url, probe: probe, ffmpeg: ffmpeg)
            guard try WorkspaceSourceRevision(url) == key.revision else { throw WorkspaceMediaError.sourceChanged }
            return Source(probe: probe, fieldOrder: order)
        }
        pending[key] = task
        defer { pending[key] = nil }
        let source = try await task.value
        sources.insert(source, for: key, cost: source.probe.source.timeline?.timestamps.count ?? 0)
        return source
    }

    /// Reuse the inspector probe for the current video. Keep the lighter
    /// container-only probe for the rest of a large batch.
    func workload(for url: URL, ffprobe: URL, inspectingWith ffmpeg: URL?) async -> VideoWorkload? {
        guard let revision = try? WorkspaceSourceRevision(url) else { return nil }
        let key = SourceKey(url: url, revision: revision)
        if let known = workloads.value(for: key) { return known }
        if let task = pendingWorkloads[key] { return await task.value }

        let source: Source?
        if let ffmpeg {
            source = try? await self.source(for: url, ffprobe: ffprobe, ffmpeg: ffmpeg)
        } else {
            source = sources.value(for: key)
        }
        guard !Task.isCancelled else { return nil }
        let workload: VideoWorkload?
        if let probe = source?.probe {
            workload = VideoWorkload(frameCount: probe.frameCount, width: probe.width, height: probe.height, duration: probe.duration)
        } else {
            let task = Task.detached(priority: .utility) { await VideoUpscaleEstimate.workload(for: url, ffprobe: ffprobe) }
            pendingWorkloads[key] = task
            workload = await task.value
            pendingWorkloads[key] = nil
        }
        guard (try? WorkspaceSourceRevision(url)) == revision else { return nil }
        if let workload { workloads.insert(workload, for: key) }
        return workload
    }
}
