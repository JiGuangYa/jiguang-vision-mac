import CoreImage
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Identifying an input by suffix is only for intake. The actual decoder must
/// recognize the camera data independently of the file name and preview IFD.
public enum CameraRAW {
    public static let extensions: Set<String> = ["dng", "nef", "cr3", "arw", "raf", "orf", "rw2"]

    public static func isCandidate(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    public static var imageContentTypes: [UTType] {
        [.image, .rawImage] + extensions.sorted().compactMap { UTType(filenameExtension: $0) }
    }

    static let workingSpace = CGColorSpace(name: CGColorSpace.displayP3)!

    enum Failure: LocalizedError {
        case unreadable(URL)
        case tooLarge
        case changed

        var errorDescription: String? {
            switch self {
            case .unreadable(let url):
                return "无法解码相机 RAW 原图（\(url.lastPathComponent)）。文件可能损坏，或此 Mac 不支持该机型或压缩方式。请重新复制原片、更新 macOS，或用相机软件导出 16 位 TIFF 后再试。"
            case .tooLarge:
                return "相机 RAW 原图超出本机显影尺寸限制，请用相机软件裁切或缩小后再试。"
            case .changed:
                return "相机 RAW 原图在读取期间发生变化，请等待复制或保存完成后重试。"
            }
        }
    }

    struct Revision: Equatable, Sendable {
        private let device: dev_t
        private let inode: ino_t
        private let size: off_t
        private let modified, changed: Int
        private let modifiedNs, changedNs: Int

        init(_ url: URL) throws {
            var file = stat()
            guard url.isFileURL, stat(url.path, &file) == 0,
                  file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), file.st_size > 0 else {
                throw Failure.unreadable(url)
            }
            device = file.st_dev
            inode = file.st_ino
            size = file.st_size
            modified = file.st_mtimespec.tv_sec
            modifiedNs = file.st_mtimespec.tv_nsec
            changed = file.st_ctimespec.tv_sec
            changedNs = file.st_ctimespec.tv_nsec
        }
    }

    /// The filter is local to an inspection or decode. Never retain its
    /// decoder, mappings or pixel buffers in a batch's metadata or UI cache.
    struct Negative {
        let properties: [CFString: Any]
        let filter: CIRAWFilter
        let orientation: Int
        let width: Int
        let height: Int
        let revision: Revision

        var orientedSize: (width: Int, height: Int) {
            (5...8).contains(orientation) ? (height, width) : (width, height)
        }

        init(_ url: URL) throws {
            self = try autoreleasepool { try Negative(validating: url) }
        }

        private init(validating url: URL) throws {
            try Task.checkCancellation()
            revision = try Revision(url)
            let isDNG = url.pathExtension.lowercased() == "dng"
            if isDNG { try CameraRAWDNG.validate(url) }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let identifier = CGImageSourceGetType(source) as String?,
                  let type = UTType(identifier), type.conforms(to: .rawImage),
                  isDNG || identifier != "com.adobe.raw-image",
                  CGImageSourceGetStatus(source) == .statusComplete,
                  var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let filter = CIRAWFilter(imageURL: url), filter.decoderVersion != .none,
                  filter.supportedDecoderVersions.contains(filter.decoderVersion) else {
                throw Failure.unreadable(url)
            }
            let size = filter.nativeSize
            guard let width = Int(exactly: size.width), let height = Int(exactly: size.height),
                  width > 0, height > 0, (1...8).contains(filter.orientation.rawValue) else { throw Failure.unreadable(url) }
            // Bound the worst-case demosaic + working RGBA16 allocation before
            // asking Core Image to produce pixels, even for a hostile header.
            guard max(width, height) <= 32_768, width * height <= 100_000_000 else {
                throw Failure.tooLarge
            }
            self.filter = filter
            self.width = width
            self.height = height
            orientation = Int(filter.orientation.rawValue)
            properties[kCGImagePropertyPixelWidth] = width
            properties[kCGImagePropertyPixelHeight] = height
            properties[kCGImagePropertyOrientation] = orientation
            self.properties = properties
            guard try revision == Revision(url) else { throw Failure.changed }
        }
    }

    /// Probe only the camera header. Never print coordinates or serial numbers.
    public static func information(at url: URL) throws -> String {
        let raw = try Negative(url)
        let size = raw.orientedSize
        let tiff = raw.properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = raw.properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let aux = raw.properties[kCGImagePropertyExifAuxDictionary] as? [CFString: Any]
        var fields = ["相机 RAW \(size.width)x\(size.height)", "EXIF 方向 \(raw.orientation)"]
        let camera = [tiff?[kCGImagePropertyTIFFMake], tiff?[kCGImagePropertyTIFFModel]].compactMap { $0 as? String }
        if !camera.isEmpty { fields.append(camera.joined(separator: " ")) }
        if let lens = (exif?[kCGImagePropertyExifLensModel] ?? aux?[kCGImagePropertyExifAuxLensModel]) as? String {
            fields.append("镜头 \(lens)")
        }
        if let time = exif?[kCGImagePropertyExifExposureTime] as? NSNumber { fields.append("曝光 \(time) 秒") }
        if let aperture = exif?[kCGImagePropertyExifFNumber] as? NSNumber { fields.append("光圈 f/\(aperture)") }
        if let iso = (exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first { fields.append("ISO \(iso)") }
        return fields.joined(separator: " · ")
    }

    // One demosaic at a time across the queue, workspace and comparisons.
    // Cancellation while waiting for the slot does not depend on another file.
    private static let slot = DispatchSemaphore(value: 1)
    private static let context = CIContext(options: [
        .cacheIntermediates: false,
        .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!,
        .workingFormat: CIFormat.RGBAh
    ])

    public static func render(
        at url: URL, maximumPixelDimension: Int? = nil, colorSpace: CGColorSpace? = nil,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> (image: CGImage, width: Int, height: Int) {
        try checkCancellation()
        while slot.wait(timeout: .now() + .milliseconds(30)) == .timedOut { try checkCancellation() }
        defer { slot.signal() }
        return try autoreleasepool {
            try checkCancellation()
            let raw = try Negative(url)
            let filter = raw.filter
            let size = raw.orientedSize
            let longest = max(size.width, size.height)
            let limit = max(1, min(maximumPixelDimension ?? longest, longest))
            let scale = CGFloat(limit) / CGFloat(longest)
            // No camera preview fallback. Apply the EXIF geometry once, in the
            // decoder. The source profile for subsequent RGB operations is P3.
            filter.isDraftModeEnabled = false
            filter.scaleFactor = Float(scale)
            filter.boostAmount = 0
            if filter.isLocalToneMapSupported { filter.localToneMapAmount = 0 }
            try checkCancellation()
            guard var pixels = filter.outputImage, !pixels.extent.isEmpty, !pixels.extent.isInfinite else {
                throw Failure.unreadable(url)
            }
            let width = max(1, Int((CGFloat(size.width) * scale).rounded()))
            let height = max(1, Int((CGFloat(size.height) * scale).rounded()))
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            if pixels.extent != bounds {
                guard limit < longest else { throw Failure.unreadable(url) }
                // RAW scale factors may be rounded by the camera decoder.
                pixels = pixels.transformed(by: CGAffineTransform(translationX: -pixels.extent.minX, y: -pixels.extent.minY))
                    .transformed(by: CGAffineTransform(scaleX: bounds.width / pixels.extent.width,
                                                       y: bounds.height / pixels.extent.height))
            }
            try checkCancellation()
            // The serialized renderer can reuse one device context. Drop its
            // texture cache before the model allocates a full output canvas.
            defer { context.clearCaches() }
            guard let rendered = context.createCGImage(pixels, from: bounds, format: .RGBA16,
                                                        colorSpace: colorSpace ?? workingSpace, deferred: false),
                  rendered.bitsPerComponent == 16, rendered.width == width, rendered.height == height,
                  let provider = rendered.dataProvider, let space = rendered.colorSpace else {
                throw Failure.unreadable(url)
            }
            try checkCancellation()
            guard try raw.revision == Revision(url) else { throw Failure.changed }
            if rendered.alphaInfo == .noneSkipLast { return (rendered, size.width, size.height) }
            // A camera sensor has no transparency. Dropping the unused alpha
            // flag avoids a spurious JPEG-to-PNG fallback and reuses storage.
            guard rendered.bitsPerPixel == 64, [.last, .premultipliedLast].contains(rendered.alphaInfo) else {
                throw Failure.unreadable(url)
            }
            var info = rendered.bitmapInfo
            info.subtract(.alphaInfoMask)
            info.insert(CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue))
            guard let image = CGImage(width: width, height: height, bitsPerComponent: 16, bitsPerPixel: 64,
                                      bytesPerRow: rendered.bytesPerRow, space: space, bitmapInfo: info,
                                      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
                throw Failure.unreadable(url)
            }
            return (image, size.width, size.height)
        }
    }
}
