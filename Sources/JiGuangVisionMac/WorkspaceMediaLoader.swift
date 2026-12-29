import AVFoundation
import Darwin
import Foundation
import ImageIO
#if canImport(JiGuangVisionCore)
import JiGuangVisionCore
#endif
import UniformTypeIdentifiers

struct WorkspaceMedia: @unchecked Sendable {
    let image: CGImage
    let pixelWidth: Int
    let pixelHeight: Int
    let isVideo: Bool
    let hasAlpha: Bool
    let sourceRevision: WorkspaceSourceRevision
    /// Length of a video, when it is known.
    var duration: Double?
    /// When the first picture of a video appears in its file, in seconds.
    /// Sound often starts a little earlier.
    var firstPicture = 0.0
    /// When this picture appears, in seconds from the first one.
    var time = 0.0
    var dimensions: String { "\(pixelWidth) × \(pixelHeight)" }
}

enum WorkspaceMediaError: LocalizedError {
    case sourceChanged
    var errorDescription: String? {
        "素材在加载预览期间发生变化。请等待保存完成后重新加载；队列和处理设置不受影响。"
    }
}

/// Shared identity for decoded pixels, advice, and local comparisons. Always
/// consult the file system, not a retained URL's cached resource attributes.
struct WorkspaceSourceRevision: Hashable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ url: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        var metadata = stat()
        let result = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { errno = EINVAL; return -1 }
            return Darwin.fstatat(AT_FDCWD, path, &metadata, 0)
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw CocoaError(.fileReadUnknown) }
        device = metadata.st_dev; inode = metadata.st_ino; size = metadata.st_size
        modifiedSeconds = metadata.st_mtimespec.tv_sec; modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
        changedSeconds = metadata.st_ctimespec.tv_sec; changedNanoseconds = metadata.st_ctimespec.tv_nsec
    }

    static func read(_ url: URL) async -> Self? {
        await Task.detached(priority: .utility) { try? Self(url) }.value
    }
}

private final class MediaCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var callback: (@Sendable () -> Void)?
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
    func install(_ action: (@Sendable () -> Void)?) {
        lock.lock(); callback = action; let value = cancelled; lock.unlock()
        if value { action?() }
    }
    func cancel() {
        lock.lock(); cancelled = true; let action = callback; lock.unlock()
        action?()
    }
}

/// Bounded decoding shared by the canvas and visible queue rows. Never decodes on the main actor.
final class WorkspaceMediaLoader: @unchecked Sendable {
    static let shared = WorkspaceMediaLoader()
    private let workers: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "JiGuang.WorkspacePreview"
        queue.maxConcurrentOperationCount = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let lock = NSLock()
    private struct CacheKey: Hashable {
        let path: String
        let limit: Int
    }
    private struct Entry { let media: WorkspaceMedia; let cost: Int; var accessed: UInt64 }
    private var cache: [CacheKey: Entry] = [:]
    private var cost = 0
    private var clock: UInt64 = 0
    private let budget = 96 * 1024 * 1024
    private var cacheGeneration: UInt64 = 0
    private var cacheIsConstrained = false
    private var activeDecodes = 0
    private var peakDecodes = 0
    private var completedDecodes = 0
    private var pressureSource: DispatchSourceMemoryPressure?
    private var memoryPressureHandler: (@Sendable () -> Void)?
    /// The app can release other caches without coupling this loader to Core.
    var onMemoryPressure: (@Sendable () -> Void)? {
        get { lock.withLock { memoryPressureHandler } }
        set { lock.withLock { memoryPressureHandler = newValue } }
    }
    var cachedByteCount: Int { lock.withLock { cost } }

    struct Diagnostics: Sendable {
        let activeDecodes: Int
        let peakDecodes: Int
        let completedDecodes: Int
        let cachedBytes: Int
    }
    var diagnostics: Diagnostics {
        lock.withLock {
            Diagnostics(activeDecodes: activeDecodes, peakDecodes: peakDecodes,
                        completedDecodes: completedDecodes, cachedBytes: cost)
        }
    }

    init() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        pressureSource = source
        source.setEventHandler { [weak self] in
            guard let self, let events = self.pressureSource?.data else { return }
            self.setCacheConstrained(events.contains(.warning) || events.contains(.critical))
            if events.contains(.warning) || events.contains(.critical) {
                self.onMemoryPressure?()
            }
        }
        source.resume()
    }

    deinit { pressureSource?.cancel() }

    /// Pressure suppresses new cache inserts until the OS reports normal memory.
    /// The generation also invalidates decodes already in flight when purged.
    func setCacheConstrained(_ constrained: Bool) {
        lock.withLock {
            cacheIsConstrained = constrained
            cacheGeneration &+= 1
            cache.removeAll(keepingCapacity: false)
            cost = 0
        }
    }

    /// The picture of a video shown `time` seconds after its first one. It is
    /// only passed by on the way to another moment, so it is not cached.
    func still(_ url: URL, of video: WorkspaceMedia, at time: Double) async throws -> WorkspaceMedia {
        try await load(url, moment: Moment(firstPicture: video.firstPicture, time: max(0, time)))
    }

    private struct Moment { let firstPicture: Double; let time: Double }

    /// A miss never stats the file on the caller. A hit only needs one fresh
    /// stat (outside the cache lock), never an ImageIO or AVFoundation decode.
    func cachedMedia(for url: URL, maximumPixel: Int = 2048) -> WorkspaceMedia? {
        let key = CacheKey(path: url.standardizedFileURL.path, limit: min(2048, max(1, maximumPixel)))
        guard lock.withLock({ cache[key] != nil }), let revision = try? WorkspaceSourceRevision(url) else { return nil }
        return cached(key, revision: revision)
    }

    func load(_ url: URL, maximumPixel: Int = 2048, retry: Bool = false) async throws -> WorkspaceMedia {
        try await load(url, maximumPixel: maximumPixel, retry: retry, moment: nil)
    }

    private func load(_ url: URL, maximumPixel: Int = 2048, retry: Bool = false, moment: Moment?) async throws -> WorkspaceMedia {
        let limit = min(2048, max(1, maximumPixel))
        let cancellation = MediaCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let operation = BlockOperation {
                    do {
                        try cancellation.check()
                        let key = CacheKey(path: url.standardizedFileURL.path, limit: limit)
                        let revision = try WorkspaceSourceRevision(url)
                        if !retry, moment == nil, let media = self.cached(key, revision: revision) {
                            try cancellation.check()
                            continuation.resume(returning: media)
                            return
                        }
                        let generation = self.beginDecode()
                        defer { self.endDecode() }
                        let type = UTType(filenameExtension: url.pathExtension)
                        let media = type?.conforms(to: .movie) == true
                            ? try Self.video(url, moment: moment, limit: limit, revision: revision, cancellation: cancellation)
                            : try Self.picture(url, limit: limit, revision: revision, cancellation: cancellation)
                        try cancellation.check()
                        guard try WorkspaceSourceRevision(url) == revision else { throw WorkspaceMediaError.sourceChanged }
                        if moment == nil { self.insert(media, key: key, generation: generation) }
                        continuation.resume(returning: media)
                    } catch { continuation.resume(throwing: error) }
                }
                operation.queuePriority = limit > 256 ? .veryHigh : .normal
                // Queued operations must run even after cancellation to resume their continuations.
                self.workers.addOperation(operation)
            }
        } onCancel: { cancellation.cancel() }
    }

    private func cached(_ key: CacheKey, revision: WorkspaceSourceRevision) -> WorkspaceMedia? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = cache[key], entry.media.sourceRevision == revision else { return nil }
        clock += 1; entry.accessed = clock; cache[key] = entry
        return entry.media
    }
    private func beginDecode() -> UInt64 {
        lock.withLock {
            activeDecodes += 1
            peakDecodes = max(peakDecodes, activeDecodes)
            return cacheGeneration
        }
    }
    private func endDecode() {
        lock.withLock { activeDecodes -= 1; completedDecodes += 1 }
    }
    private func insert(_ media: WorkspaceMedia, key: CacheKey, generation: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard !cacheIsConstrained, generation == cacheGeneration else { return }
        let bytes = media.image.bytesPerRow * media.image.height
        guard bytes <= budget else { return }
        // Retain both preview sizes for this version, not abandoned versions
        // of an edited source that would needlessly displace other queue rows.
        for stale in cache.keys.filter({ $0.path == key.path && cache[$0]?.media.sourceRevision != media.sourceRevision }) {
            if let old = cache.removeValue(forKey: stale) { cost -= old.cost }
        }
        if let old = cache.removeValue(forKey: key) { cost -= old.cost }
        while cost + bytes > budget, let oldest = cache.min(by: { $0.value.accessed < $1.value.accessed }) {
            cost -= oldest.value.cost; cache.removeValue(forKey: oldest.key)
        }
        clock += 1; cache[key] = Entry(media: media, cost: bytes, accessed: clock); cost += bytes
    }
    private static func picture(_ url: URL, limit: Int, revision: WorkspaceSourceRevision,
                                cancellation: MediaCancellation? = nil) throws -> WorkspaceMedia {
        if CameraRAW.isCandidate(url) {
            let frame = try CameraRAW.render(at: url, maximumPixelDimension: limit) { try cancellation?.check() }
            return WorkspaceMedia(image: frame.image, pixelWidth: frame.width, pixelHeight: frame.height,
                                  isVideo: false, hasAlpha: false, sourceRevision: revision)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? image.width
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? image.height
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let alpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        return WorkspaceMedia(image: image, pixelWidth: rotated ? height : width, pixelHeight: rotated ? width : height, isVideo: false, hasAlpha: alpha, sourceRevision: revision)
    }
    private final class VideoResult: @unchecked Sendable {
        let lock = NSLock()
        var image: CGImage?
        var error: Error?
        var size = CGSize.zero
        var duration: Double?
        var firstPicture = 0.0
        var time = 0.0
    }
    private static func video(_ url: URL, moment: Moment?, limit: Int, revision: WorkspaceSourceRevision, cancellation: MediaCancellation) throws -> WorkspaceMedia {
        let result = VideoResult()
        let ready = DispatchSemaphore(value: 0)
        let task = Task {
            defer { ready.signal() }
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: limit, height: limit)
            defer { generator.cancelAllCGImageGeneration() }
            do {
                try Task.checkCancellation()
                if let track = try await asset.loadTracks(withMediaType: .video).first {
                    let size = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let bounds = CGRect(origin: .zero, size: size).applying(transform)
                    let (shown, segments) = try await track.load(.timeRange, .segments)
                    // Pictures that start later than the sound follow an empty
                    // segment, which `timeRange` includes.
                    let start = segments.first { !$0.isEmpty }?.timeMapping.target.start ?? shown.start
                    result.lock.withLock {
                        result.size = CGSize(width: abs(bounds.width), height: abs(bounds.height))
                        if start.isNumeric { result.firstPicture = start.seconds }
                        if start.isNumeric, shown.end.isNumeric { result.duration = (shown.end - start).seconds }
                    }
                }
                try Task.checkCancellation()
                // With any tolerance the nearest key frame is returned, which
                // may be seconds away.
                generator.requestedTimeToleranceBefore = .zero
                generator.requestedTimeToleranceAfter = .zero
                func picture(at seconds: Double) async throws -> (image: CGImage, actualTime: CMTime) {
                    try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 90_000))
                }
                if let moment {
                    let (image, actual) = try await picture(at: moment.firstPicture + moment.time)
                    result.lock.withLock { result.image = image; result.time = max(0, actual.seconds - moment.firstPicture) }
                    return
                }
                let start = result.lock.withLock { result.firstPicture }
                do {
                    // Transport streams have no empty segment. The time of
                    // the picture itself tells when it appears.
                    let (image, actual) = try await picture(at: start)
                    result.lock.withLock {
                        result.image = image
                        if actual.isNumeric, actual.seconds > start {
                            result.firstPicture = actual.seconds
                            result.duration = result.duration.map { max(0, $0 - (actual.seconds - start)) }
                        }
                    }
                } catch {
                    try Task.checkCancellation()
                    generator.requestedTimeToleranceBefore = .positiveInfinity
                    generator.requestedTimeToleranceAfter = .positiveInfinity
                    let image = try await generator.image(at: .zero).image
                    result.lock.withLock { result.image = image }
                }
            } catch { result.lock.withLock { result.error = error } }
        }
        cancellation.install { task.cancel() }
        defer { cancellation.install(nil) }
        while ready.wait(timeout: .now() + 0.1) == .timedOut {
            do { try cancellation.check() } catch { task.cancel() }
        }
        try cancellation.check()
        if let image = result.image {
            return WorkspaceMedia(image: image, pixelWidth: Int(result.size.width), pixelHeight: Int(result.size.height), isVideo: true, hasAlpha: false, sourceRevision: revision,
                                  duration: result.duration, firstPicture: result.firstPicture, time: result.time)
        }
        // AVFoundation cannot open Matroska and some other inputs FFmpeg can.
        if let media = try picture(of: url, moment: moment, limit: limit, revision: revision, cancellation: cancellation) { return media }
        throw result.error ?? CocoaError(.fileReadCorruptFile)
    }

    /// Set once at launch. This file is also compiled on its own for tests, so
    /// it does not know the app's tool locator.
    nonisolated(unsafe) static var locateFFmpeg: @Sendable () -> URL? = { nil }

    /// A picture of a video, decoded by the app's own FFmpeg.
    private static func picture(of url: URL, moment: Moment?, limit: Int, revision: WorkspaceSourceRevision, cancellation: MediaCancellation) throws -> WorkspaceMedia? {
        guard let ffmpeg = locateFFmpeg() else { return nil }
        let frame = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-preview-\(UUID().uuidString).png")
        // FFmpeg's own report holds the length and the times. A file, unlike a
        // pipe, cannot fill up and block it.
        let report = frame.appendingPathExtension("txt")
        FileManager.default.createFile(atPath: report.path, contents: nil)
        defer {
            try? FileManager.default.removeItem(at: frame)
            try? FileManager.default.removeItem(at: report)
        }
        let seek = moment.map { ["-ss", String(format: "%.6f", $0.firstPicture + $0.time)] } ?? []
        let process = Process()
        process.executableURL = ffmpeg
        process.arguments = ["-hide_banner", "-nostats", "-nostdin"] + seek
            + ["-i", url.path, "-map", "0:V:0", "-vf", "showinfo", "-frames:v", "1", frame.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: report)
        try process.run()
        while process.isRunning {
            do { try cancellation.check() } catch { process.terminate(); throw error }
            Thread.sleep(forTimeInterval: 0.02)
        }
        guard process.terminationStatus == 0,
              let still = try? picture(frame, limit: limit, revision: revision) else { return nil }
        let log = (try? String(decoding: Data(contentsOf: report), as: UTF8.self)) ?? ""
        // Counted from where reading began: the start of the file or `-ss`.
        let shown = max(0, seconds(after: "pts_time:", in: log) ?? 0)
        let firstPicture = moment?.firstPicture ?? shown
        return WorkspaceMedia(image: still.image, pixelWidth: still.pixelWidth, pixelHeight: still.pixelHeight,
                              isVideo: true, hasAlpha: false, sourceRevision: revision,
                              duration: seconds(after: "Duration: ", in: log).map { max(0, $0 - firstPicture) },
                              firstPicture: firstPicture, time: moment.map { $0.time + shown } ?? 0)
    }

    /// Reads `12.5` or `00:00:12.50` behind `label`; `N/A` gives `nil`.
    private static func seconds(after label: String, in log: String) -> Double? {
        guard let range = log.range(of: label) else { return nil }
        let parts = log[range.upperBound...].prefix { "0123456789.:".contains($0) }.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        return parts.reduce(0) { $0 * 60 + ($1 ?? 0) }
    }
}
