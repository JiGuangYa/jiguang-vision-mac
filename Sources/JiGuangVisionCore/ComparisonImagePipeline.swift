import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// ImageIO supplies immutable pixels, shared by the views that display them.
public final class ComparisonRaster: @unchecked Sendable {
    public let image: CGImage
    public let pixelSize: ComparisonPixelSize

    public init(image: CGImage, pixelSize: ComparisonPixelSize) {
        self.image = image
        self.pixelSize = pixelSize
    }
}

extension ComparisonPixelSize {
    public static func read(from source: CGImageSource) -> Self? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation)
            ? Self(width: height, height: width) : Self(width: width, height: height)
    }
}

extension ComparisonRaster {
    /// The given region, as fractions of the image, sharing this raster's
    /// pixels. Lets a fill-cropped result line up with its source.
    public func cropped(to region: CGRect?) -> ComparisonRaster {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let region, region != unit, region.origin.x.isFinite, region.origin.y.isFinite,
              region.width.isFinite, region.height.isFinite, region.size.width > 0, region.size.height > 0 else { return self }
        let kept = region.intersection(unit)
        guard !kept.isNull, kept.width > 0, kept.height > 0 else { return self }
        // Round only arithmetic drift around integer edges. For a reduced
        // overview true fractional pixels must still be covered outwards.
        func edge(_ value: CGFloat, _ dimension: Int, _ rule: FloatingPointRoundingRule) -> CGFloat {
            photoPixelEdge(value * CGFloat(dimension), dimension: dimension).rounded(rule)
        }
        let left = edge(kept.minX, image.width, .down), top = edge(kept.minY, image.height, .down)
        let pixels = CGRect(x: left, y: top, width: edge(kept.maxX, image.width, .up) - left,
                            height: edge(kept.maxY, image.height, .up) - top)
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !pixels.isEmpty, let cropped = image.cropping(to: pixels) else { return self }
        return ComparisonRaster(image: cropped, pixelSize: ComparisonPixelSize(
            width: max(1, Int((kept.width * CGFloat(pixelSize.width)).rounded())),
            height: max(1, Int((kept.height * CGFloat(pixelSize.height)).rounded()))
        ))
    }
}

public actor ComparisonImagePipeline {
    public static let shared = ComparisonImagePipeline()

    private struct Request {
        let id = UUID()
        let generation: UInt64
        let url: URL
        let dimension: Int
        var waiters: [UUID: CheckedContinuation<ComparisonRaster?, Never>] = [:]
        var worker: Task<ComparisonRaster?, Never>?
    }

    private var generation: UInt64 = 0
    private let cache = NSCache<NSString, ComparisonRaster>()
    private final class Dimensions {
        let size: ComparisonPixelSize
        init(_ size: ComparisonPixelSize) { self.size = size }
    }
    private let dimensions = NSCache<NSString, Dimensions>()
    private var liveRasters: [String: WeakComparisonRaster] = [:]
    private var decodesSinceSweep = 0
    private let concurrencyLimit: Int
    private let decoder: @Sendable (URL, Int) -> ComparisonRaster?
    private var requests: [String: Request] = [:]
    private var pending: [String] = []
    private var active = Set<UUID>()

    public init(
        maximumConcurrentDecodes: Int = 2,
        cacheCostLimit: Int = 256 * 1_024 * 1_024,
        decoder: @escaping @Sendable (URL, Int) -> ComparisonRaster? = { url, dimension in
            ComparisonImagePipeline.decode(url: url, maximumPixelDimension: dimension)
        }
    ) {
        concurrencyLimit = max(maximumConcurrentDecodes, 1)
        self.decoder = decoder
        // The displayed image stays with its view. The bounded cache retains
        // nearby resolutions and yields under system memory pressure.
        cache.totalCostLimit = max(cacheCostLimit, 0)
        cache.countLimit = 48
        dimensions.countLimit = 128
    }

    public func purge() {
        generation &+= 1
        cache.removeAllObjects()
        dimensions.removeAllObjects()
        liveRasters = liveRasters.filter { $0.value.raster != nil }
    }

    public nonisolated static func pixelSize(at url: URL) -> ComparisonPixelSize? {
        if CameraRAW.isCandidate(url) {
            guard let size = try? ImageQualityAuditor.orientedPixelSize(at: url) else { return nil }
            return ComparisonPixelSize(width: size.width, height: size.height)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        return ComparisonPixelSize.read(from: source)
    }

    public func raster(at url: URL, maximumPixelDimension: Int) async -> ComparisonRaster? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let fileKey = fileIdentity(for: url)
        let requested = min(max(maximumPixelDimension, 1), ComparisonResolution.maximumPixelDimension)
        // ImageIO does not enlarge a source past its native dimensions. Use one
        // key for all requests that resolve to the same full-resolution image.
        let size = sourceSize(at: url, fileKey: fileKey)
        let dimension = min(requested, size.map { max($0.width, $0.height) } ?? requested)
        let key = "\(fileKey)|\(dimension)"
        if let cached = cache.object(forKey: key as NSString) ?? liveRasters[key]?.raster {
            return cached
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: nil); return }
                if requests[key] == nil {
                    requests[key] = Request(generation: generation, url: url, dimension: dimension)
                    pending.append(key)
                }
                requests[key]?.waiters[waiterID] = continuation
                startPendingDecodes()
            }
        } onCancel: {
            Task { await self.cancel(key: key, waiterID: waiterID) }
        }
    }

    private func cancel(key: String, waiterID: UUID) {
        guard var request = requests[key], let waiter = request.waiters.removeValue(forKey: waiterID) else { return }
        waiter.resume(returning: nil)
        if request.waiters.isEmpty {
            request.worker?.cancel()
            requests[key] = nil
            pending.removeAll { $0 == key }
            // ImageIO decoding is synchronous. Its slot remains occupied until
            // it returns, even after all consumers have cancelled.
        } else {
            requests[key] = request
        }
    }

    private func startPendingDecodes() {
        while active.count < concurrencyLimit, !pending.isEmpty {
            let key = pending.removeFirst()
            guard var request = requests[key] else { continue }
            let id = request.id
            let url = request.url
            let dimension = request.dimension
            let decoder = decoder
            active.insert(id)
            let worker = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil as ComparisonRaster? }
                let raster = autoreleasepool { decoder(url, dimension) }
                return Task.isCancelled ? nil : raster
            }
            request.worker = worker
            requests[key] = request
            Task {
                let raster = await worker.value
                finish(key: key, id: id, raster: raster)
            }
        }
    }

    private func finish(key: String, id: UUID, raster: ComparisonRaster?) {
        active.remove(id)
        if let request = requests[key], request.id == id {
            requests[key] = nil
            if let raster {
                // Views may still display an image that is too large to cache
                // or has been evicted. Reuse it without extending its lifetime.
                liveRasters[key] = WeakComparisonRaster(raster)
                decodesSinceSweep += 1
                if decodesSinceSweep == 64 {
                    liveRasters = liveRasters.filter { $0.value.raster != nil }
                    decodesSinceSweep = 0
                }
                let cost = Self.decodedCost(of: raster.image)
                // NSCache's totalCostLimit is advisory; never add a single
                // full-resolution image larger than the entire cache budget.
                if request.generation == generation, cost <= cache.totalCostLimit {
                    cache.setObject(raster, forKey: key as NSString, cost: cost)
                }
            }
            for waiter in request.waiters.values { waiter.resume(returning: raster) }
        }
        startPendingDecodes()
    }

    private func fileIdentity(for url: URL) -> String {
        // A same-size replacement can preserve the old modification time.
        let path = url.standardizedFileURL.path
        var info = stat()
        guard stat(path, &info) == 0 else { return "\(path)|missing" }
        return "\(path)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)"
            + "|\(info.st_mtimespec.tv_sec)|\(info.st_mtimespec.tv_nsec)|\(info.st_ctimespec.tv_sec)|\(info.st_ctimespec.tv_nsec)"
    }

    /// Shares the header cache between size-only work and raster requests.
    public func cachedPixelSize(at url: URL) -> ComparisonPixelSize? {
        sourceSize(at: url, fileKey: fileIdentity(for: url))
    }

    private func sourceSize(at url: URL, fileKey: String) -> ComparisonPixelSize? {
        if let cached = dimensions.object(forKey: fileKey as NSString) { return cached.size }
        // Read only the header, on this actor rather than the UI actor. Do not
        // retain an ImageIO source or decoded pixels in the metadata cache.
        let size = autoreleasepool { Self.pixelSize(at: url) }
        if let size { dimensions.setObject(Dimensions(size), forKey: fileKey as NSString) }
        return size
    }

    public nonisolated static func decode(
        url: URL,
        maximumPixelDimension: Int
    ) -> ComparisonRaster? {
        if CameraRAW.isCandidate(url) {
            guard let frame = try? CameraRAW.render(at: url, maximumPixelDimension: maximumPixelDimension) else { return nil }
            return ComparisonRaster(image: frame.image, pixelSize: ComparisonPixelSize(width: frame.width, height: frame.height))
        }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else {
            return nil
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let pixelSize = ComparisonPixelSize.read(from: source),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return ComparisonRaster(image: image, pixelSize: pixelSize)
    }

    private nonisolated static func decodedCost(of image: CGImage) -> Int {
        let (bytes, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        return overflow ? Int.max : bytes
    }
}

private final class WeakComparisonRaster {
    weak var raster: ComparisonRaster?

    init(_ raster: ComparisonRaster) { self.raster = raster }
}
