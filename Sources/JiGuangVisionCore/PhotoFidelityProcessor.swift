import Accelerate
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// VNRequest.cancel is the cross-thread cancellation API. All other request
/// configuration and result access stays on the performing thread.
private final class VisionRequestCancellationMonitor: @unchecked Sendable {
    let request: VNRequest
    let check: @Sendable () throws -> Void
    init(request: VNRequest, check: @escaping @Sendable () throws -> Void) {
        self.request = request; self.check = check
    }
    func poll() { do { try check() } catch { request.cancel() } }
}

/// Normalized coordinates in the EXIF-oriented image, with a top-left origin.
public struct ImageProtectionRectangle: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double, id: UUID = UUID()) {
        self.id = id; self.x = x; self.y = y; self.width = width; self.height = height
    }

    public var isValid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && x < 1 && y >= 0 && y < 1 &&
            width > 0 && height > 0 && x + width <= 1.000001 && y + height <= 1.000001
    }
}

/// A manual region can never silently carry over to a different source version.
public struct ImageProtectionSelection: Codable, Equatable, Sendable {
    public let input: URL
    public let sourceSHA256: String
    public var rectangles: [ImageProtectionRectangle]

    public init(input: URL, sourceSHA256: String, rectangles: [ImageProtectionRectangle]) {
        self.input = input.standardizedFileURL
        self.sourceSHA256 = sourceSHA256
        self.rectangles = rectangles
    }
}

public struct PhotoFidelityReport: Sendable {
    public let automaticRegionCount: Int
    public let faceRegionCount: Int
    public let manualRegionCount: Int
    public let aiStrength: Double
    public var summary: String {
        "AI 强度 \(Int((aiStrength * 100).rounded()))% · 自动文字区 \(automaticRegionCount) · 自动人脸区 \(faceRegionCount) · 手动保护区 \(manualRegionCount)" +
            (automaticRegionCount + faceRegionCount == 0 ? "；自动检测可能漏检，可手动框选。" : "；保护区保留原图插值。")
    }
}

public enum PhotoFidelityProcessor {
    public static let featherRange = 0...64
    // Retain the established 96 MP path on small machines. The scheduler
    // already isolates larger results. Only admit the extra pixels when a
    // conservative 16-bit working set fits one quarter of physical memory:
    // source, AI, destination and an encoder/decoder scratch image at 8 B/px
    // each, plus 512 MiB for model, strip, Vision and framework overhead.
    private static let standardPixels = 96_000_000
    public static let maximumPixels = pixelLimit(physicalMemory: ProcessInfo.processInfo.physicalMemory)

    package static func pixelLimit(physicalMemory: UInt64) -> Int {
        let budget = physicalMemory / 4
        let overhead: UInt64 = 512 * 1_024 * 1_024
        guard budget > overhead else { return standardPixels }
        return max(standardPixels, min(100_000_000, Int((budget - overhead) / 32)))
    }

    public static func sourceSHA256(_ url: URL,
                                    checkCancellation: @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> String {
        try checkCancellation()
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(handle.fileDescriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG else {
            throw ProcessorError.invalidMedia("保护区域的源文件不可读取")
        }
        var hash = SHA256()
        while let data = try autoreleasepool(invoking: { try handle.read(upToCount: 1_048_576) }), !data.isEmpty {
            try checkCancellation()
            hash.update(data: data)
        }
        var after = stat(), current = stat()
        let resolved = url.withUnsafeFileSystemRepresentation { path in
            path.map { fstatat(AT_FDCWD, $0, &current, 0) } ?? -1
        }
        guard fstat(handle.fileDescriptor, &after) == 0, resolved == 0,
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              current.st_dev == after.st_dev, current.st_ino == after.st_ino,
              current.st_size == after.st_size,
              current.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw ProcessorError.invalidMedia("源文件在读取期间发生变化，请重新框选。")
        }
        try checkCancellation()
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func detectText(in image: CGImage,
                                  checkCancellation: @escaping @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> [ImageProtectionRectangle] {
        try checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = 0.002
        let supported = try request.supportedRecognitionLanguages()
        request.recognitionLanguages = ["ja-JP", "en-US", "zh-Hans", "zh-Hant", "ko-KR"].filter { supported.contains($0) }
        // Only geometry is used. Recognized strings are neither rendered nor saved.
        try performVision(request, image: image, checkCancellation: checkCancellation)
        return (request.results ?? []).prefix(256).compactMap { observation in
            let box = observation.boundingBox
            let paddingX = max(3 / Double(image.width), box.height * 0.12)
            let paddingY = max(3 / Double(image.height), box.height * 0.20)
            return protectionRect(box, paddingX: paddingX, paddingY: paddingY)
        }
    }

    public static func detectFaces(
        in image: CGImage,
        checkCancellation: @escaping @Sendable () throws -> Void = { try Task.checkCancellation() }
    ) throws -> [ImageProtectionRectangle] {
        try checkCancellation()
        let request = VNDetectFaceRectanglesRequest()
        try performVision(request, image: image, checkCancellation: checkCancellation)
        return (request.results ?? []).prefix(256).compactMap { face in
            faceProtectionRect(face.boundingBox)
        }
    }

    package static func faceProtectionRect(_ boundingBox: CGRect) -> ImageProtectionRectangle? {
        protectionRect(boundingBox, paddingX: boundingBox.width * 0.1, paddingY: boundingBox.height * 0.14)
    }

    private static func protectionRect(_ boundingBox: CGRect, paddingX: CGFloat, paddingY: CGFloat) -> ImageProtectionRectangle? {
        // Vision uses an upright image and a lower-left origin. Leave a small
        // margin for the jaw/forehead, clipping each edge independently.
        guard boundingBox.origin.x.isFinite, boundingBox.origin.y.isFinite,
              boundingBox.size.width.isFinite, boundingBox.size.height.isFinite,
              boundingBox.size.width > 0, boundingBox.size.height > 0 else { return nil }
        let padded = boundingBox.insetBy(dx: -paddingX, dy: -paddingY)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !padded.isNull, !padded.isEmpty else { return nil }
        let region = ImageProtectionRectangle(x: padded.minX, y: max(0, 1 - padded.maxY),
                                               width: padded.width, height: padded.height)
        return region.isValid ? region : nil
    }

    private static func performVision(_ request: VNRequest, image: CGImage,
                                      checkCancellation: @escaping @Sendable () throws -> Void) throws {
        try checkCancellation()
        let monitor = VisionRequestCancellationMonitor(request: request, check: checkCancellation)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { monitor.poll() }; timer.resume()
        defer { timer.cancel() }
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { try checkCancellation(); throw ProcessorError.invalidMedia("保护区检测失败，请关闭自动检测并手动框选。") }
        try checkCancellation()
    }

    /// For four byte-wide RGB components, Quartz's default layout is
    /// component order (RGBA or ARGB). Drawing it into an explicit-order
    /// context can retain a converted copy for every distinct input. Make
    /// that layout explicit on a header sharing the exact same provider.
    /// Never reinterpret a little-endian, high-depth or packed source.
    private static func explicitByteOrder(_ image: CGImage) -> CGImage {
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.bitmapInfo.intersection(.byteOrderMask).isEmpty,
              let space = image.colorSpace, space.model == .rgb,
              let provider = image.dataProvider else { return image }
        return CGImage(width: image.width, height: image.height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: image.bytesPerRow, space: space, bitmapInfo: image.bitmapInfo.union(.byteOrder32Big),
            provider: provider, decode: image.decode, shouldInterpolate: image.shouldInterpolate,
            intent: image.renderingIntent) ?? image
    }

    /// Cross-depth Quartz draws can keep one converted surface per image.
    /// Convert only at source resolution, before interpolation. For a 1:1
    /// draw vImage writes directly into the destination, with no scratch.
    static func drawSource(_ source: CGImage, into canvas: CGContext, space: CGColorSpace,
                                   checkCancellation: () throws -> Void) throws {
        let image = explicitByteOrder(source)
        let rect = CGRect(x: 0, y: 0, width: canvas.width, height: canvas.height)
        let bits = canvas.bitsPerComponent
        guard image.bitsPerComponent != bits else {
            canvas.draw(image, in: rect)
            return
        }
        try validateSize(width: image.width, height: image.height)
        let rowBytes = image.width * (bits / 2)
        let byteCount = rowBytes * image.height
        let format = canvas.bitmapInfo
        func convert(to pixels: UnsafeMutableRawPointer) throws {
            var description = vImage_CGImageFormat(bitsPerComponent: UInt32(bits), bitsPerPixel: UInt32(bits * 4),
                colorSpace: Unmanaged.passUnretained(space), bitmapInfo: format, version: 0, decode: nil,
                renderingIntent: .defaultIntent)
            var buffer = vImage_Buffer(data: pixels, height: UInt(image.height), width: UInt(image.width), rowBytes: rowBytes)
            let status = vImageBuffer_InitWithCGImage(&buffer, &description, nil, image, vImage_Flags(kvImageNoAllocate))
            guard status == kvImageNoError else { throw ProcessorError.invalidMedia("无法转换原图的保真位深，请检查图片格式。") }
        }
        if image.width == canvas.width, image.height == canvas.height, rowBytes == canvas.bytesPerRow, let data = canvas.data {
            try convert(to: data)
            return
        }
        guard let pixels = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              pixels != MAP_FAILED else { throw ProcessorError.invalidMedia("无法分配原图位深转换缓冲区") }
        guard let provider = CGDataProvider(dataInfo: nil, data: pixels, size: byteCount, releaseData: { _, data, size in
            munmap(UnsafeMutableRawPointer(mutating: data), size)
        }) else {
            munmap(pixels, byteCount)
            throw ProcessorError.invalidMedia("无法创建原图位深转换缓冲区")
        }
        try withExtendedLifetime(provider) { try convert(to: pixels) }
        try checkCancellation()
        guard let converted = CGImage(width: image.width, height: image.height, bitsPerComponent: bits,
            bitsPerPixel: bits * 4, bytesPerRow: rowBytes, space: space, bitmapInfo: format, provider: provider,
            decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw ProcessorError.invalidMedia("无法读取原图位深转换结果")
        }
        canvas.draw(converted, in: rect)
    }

    public static func orientedImage(at url: URL) throws -> CGImage {
        let size = try ImageQualityAuditor.orientedPixelSize(at: url)
        try validateSize(width: size.width, height: size.height)
        if CameraRAW.isCandidate(url) { return try CameraRAW.render(at: url).image }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ProcessorError.invalidMedia("无法打开保真处理素材")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let depth = (properties?[kCGImagePropertyDepth] as? NSNumber)?.intValue ?? 8
        if orientation == 1 || depth > 8 {
            guard let full = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                throw ProcessorError.invalidMedia("无法解码保真处理素材：\(url.lastPathComponent)")
            }
            guard (2...8).contains(orientation) else { return explicitByteOrder(full) }
            // ImageIO's thumbnail transform can quantize 16-bit channels.
            // Apply the EXIF transform directly on an integer 16-bit canvas.
            return try orientHighDepth(full, orientation: orientation)
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else {
            throw ProcessorError.invalidMedia("无法解码保真处理素材：\(url.lastPathComponent)")
        }
        return explicitByteOrder(image)
    }

    private static func orientHighDepth(_ image: CGImage, orientation: Int) throws -> CGImage {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let swapped = (5...8).contains(orientation)
        let width = swapped ? image.height : image.width
        let height = swapped ? image.width : image.height
        try validateSize(width: width, height: height)
        let transform: CGAffineTransform
        // Quartz uses a lower-left origin. Use edge coordinates so pixel
        // centers stay on the grid even with odd dimensions or mirroring.
        switch orientation {
        case 2: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: w, ty: 0)
        case 3: transform = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 4: transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: h)
        case 5: transform = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: h, ty: w)
        case 6: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        case 7: transform = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        default: return image
        }
        let space = image.colorSpace?.model == .rgb ? image.colorSpace : CGColorSpace(name: CGColorSpace.sRGB)
        let format = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space, let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
            bytesPerRow: width * 8, space: space, bitmapInfo: format) else {
            throw ProcessorError.invalidMedia("无法分配 16 位原图旋转画布")
        }
        canvas.concatenate(transform)
        canvas.interpolationQuality = .none
        canvas.setBlendMode(.copy)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let result = canvas.makeImage() else { throw ProcessorError.invalidMedia("16 位原图旋转失败") }
        return result
    }

    /// One image at a time, in the existing staging directory and before commit.
    public static func process(input: URL, selectionInput: URL, frozenInput: URL? = nil, aiOutput: URL, output: URL,
                               options: ProcessingOptions, colorSpace: CGColorSpace? = nil,
                               checkCancellation: @escaping @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> PhotoFidelityReport {
        try checkCancellation()
        if let issue = options.validationIssue(for: .imageUpscale) { throw ProcessorError.invalidMedia(issue) }
        let size = try ImageQualityAuditor.orientedPixelSize(at: aiOutput)
        try validateSize(width: size.width, height: size.height)
        // selectionInput identifies the recipe only. The user may have moved
        // or replaced it while the model was running.
        let snapshot = frozenInput ?? input
        let manual = options.imageProtectionSelections.first { $0.input.standardizedFileURL == selectionInput.standardizedFileURL }
        if let manual, !manual.rectangles.isEmpty,
           try sourceSHA256(snapshot, checkCancellation: checkCancellation) != manual.sourceSHA256 {
            throw ProcessorError.invalidMedia("源图片已改变，旧文字保护框未应用。请重新框选。")
        }
        // Drain decoder and Vision temporaries before rendering/encoding the
        // output. Only the fused image must live across the encode boundary.
        let (result, textCount, faceCount, manualCount) = try autoreleasepool {
            let highDepth = options.imageOutputFormat == .tiff
            let photo = options.photoAdjustments
            let original = highDepth || photo.isActive
            let source = try autoreleasepool { try orientedImage(at: original ? snapshot : input) }
            let crop = photo.isActive ? try photo.plan(for: source, options: options).sourceCrop : nil
            if original, frozenInput != nil {
                let prepared = try ImageQualityAuditor.orientedPixelSize(at: input)
                guard (crop?.width ?? source.width) == prepared.width, (crop?.height ?? source.height) == prepared.height else {
                    throw ProcessorError.invalidMedia("原图与推理画面尺寸不一致，无法应用保护区域。")
                }
            }
            try checkCancellation()
            let text = try autoreleasepool {
                options.protectImageText ? try detectText(in: source, checkCancellation: checkCancellation) : []
            }
            let faces = try autoreleasepool {
                options.protectImageFaces ? try detectFaces(in: source, checkCancellation: checkCancellation) : []
            }
            try checkCancellation()
            // Vision and manual boxes share the original upright image. Only
            // the visible part participates, including the feather distance.
            let visible = try photo.cropped(source, to: crop)
            func projected(_ boxes: [ImageProtectionRectangle]) -> [ImageProtectionRectangle] {
                guard let crop else { return boxes }
                return boxes.compactMap { $0.clipped(to: crop, width: source.width, height: source.height) }
            }
            let words = projected(text), people = projected(faces), selected = projected(manual?.rectangles ?? [])
            let ai = try orientedImage(at: aiOutput)
            let space = colorSpace ?? ImageMetadata.workingColorSpace(at: snapshot, preference: options.imageColorSpace)
            // At zero AI the staged image is the cleaned interpolation, if
            // requested. Reapply the original over protected regions as usual.
            let strength = options.imageAIStrength == 0 && photo.preDenoise != .off ? 1 : options.imageAIStrength
            let image = try render(source: visible, ai: ai, strength: strength, rectangles: words + people + selected,
                                   featherRadius: options.imageProtectionFeatherRadius, colorSpace: space,
                                   sixteenBit: highDepth, convertSourceColor: original, photo: photo,
                                   checkCancellation: checkCancellation)
            return (image, words.count, people.count, selected.count)
        }
        try checkCancellation()
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法写入保真图片")
        }
        CGImageDestinationAddImage(destination, result, [kCGImagePropertyOrientation: 1] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("保真图片写入失败") }
        try checkCancellation()
        return PhotoFidelityReport(automaticRegionCount: textCount, faceRegionCount: faceCount, manualRegionCount: manualCount,
                                   aiStrength: options.imageAIStrength)
    }

    public static func validateSize(width: Int, height: Int) throws {
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !overflow, count <= maximumPixels else {
            throw ProcessorError.invalidMedia("保真融合图片超过本机 \(maximumPixels / 1_000_000) MP 内存预算，请降低倍率。")
        }
        if count > standardPixels && max(width, height) > ImageTargetPlan.maximumDimension {
            throw ProcessorError.invalidMedia("大图保真融合最长边不能超过 32768 像素，请降低倍率。")
        }
    }

    public static func validateScaledSize(width: Int, height: Int, scale: Int) throws {
        let (scaledWidth, widthOverflow) = width.multipliedReportingOverflow(by: scale)
        let (scaledHeight, heightOverflow) = height.multipliedReportingOverflow(by: scale)
        guard scale > 0, !widthOverflow, !heightOverflow else {
            throw ProcessorError.invalidMedia("保真融合图片超过尺寸预算，请降低倍率。")
        }
        try validateSize(width: scaledWidth, height: scaledHeight)
    }

    public static func writeInterpolatedPNG(from input: URL, to output: URL, scale: Int,
                                            bitsPerComponent: Int = 8,
                                            colorSpace: CGColorSpace? = nil,
                                            checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws {
        // A native 1× custom model can also be bypassed at zero strength.
        guard (1...4).contains(scale) else { throw ProcessorError.invalidMedia("原图插值倍率必须为 1–4") }
        try checkCancellation()
        try autoreleasepool {
            try interpolate(input: input, output: output, scale: scale, bitsPerComponent: bitsPerComponent,
                            colorSpace: colorSpace, checkCancellation: checkCancellation)
        }
    }

    private static func interpolate(input: URL, output: URL, scale: Int, bitsPerComponent: Int,
                                    colorSpace: CGColorSpace?, checkCancellation: () throws -> Void) throws {
        let image = try autoreleasepool { try orientedImage(at: input) }
        let width = image.width * scale, height = image.height * scale
        try validateSize(width: width, height: height)
        let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard [8, 16].contains(bitsPerComponent), let space,
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent,
                 bytesPerRow: width * 4 * (bitsPerComponent / 8), space: space,
                 bitmapInfo: (bitsPerComponent == 16 ? CGBitmapInfo.byteOrder16Little.rawValue : CGBitmapInfo.byteOrder32Big.rawValue) | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ProcessorError.invalidMedia("无法分配原图插值画布")
        }
        canvas.interpolationQuality = .high
        try drawSource(image, into: canvas, space: space, checkCancellation: checkCancellation)
        try checkCancellation()
        guard let result = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法写入原图插值结果")
        }
        CGImageDestinationAddImage(destination, result, [kCGImagePropertyOrientation: 1] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("原图插值写入失败") }
        try checkCancellation()
    }

    public static func compose16Bit(source: CGImage, ai: CGImage, strength: Double,
                                    rectangles: [ImageProtectionRectangle], featherRadius: Int = 4,
                                    colorSpace: CGColorSpace? = nil,
                                    checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> CGImage {
        try render(source: source, ai: ai, strength: strength, rectangles: rectangles, featherRadius: featherRadius,
                   colorSpace: colorSpace, sixteenBit: true, checkCancellation: checkCancellation)
    }

    public static func compose(source: CGImage, ai: CGImage, strength: Double,
                               rectangles: [ImageProtectionRectangle], featherRadius: Int = 4,
                               colorSpace: CGColorSpace? = nil,
                               checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> CGImage {
        try render(source: source, ai: ai, strength: strength, rectangles: rectangles, featherRadius: featherRadius,
                   colorSpace: colorSpace, sixteenBit: false, checkCancellation: checkCancellation)
    }

    struct PixelBox: Sendable {
        let x0: Int, x1: Int, y0: Int, y1: Int

        init(_ box: ImageProtectionRectangle, width: Int, height: Int) {
            x0 = max(0, Int(floor(photoPixelEdge(box.x * Double(width), dimension: width))))
            y0 = max(0, Int(floor(photoPixelEdge(box.y * Double(height), dimension: height))))
            x1 = min(width, Int(ceil(photoPixelEdge((box.x + box.width) * Double(width), dimension: width))))
            y1 = min(height, Int(ceil(photoPixelEdge((box.y + box.height) * Double(height), dimension: height))))
        }
    }

    private static func render(source: CGImage, ai: CGImage, strength: Double, rectangles: [ImageProtectionRectangle],
                               featherRadius: Int, colorSpace: CGColorSpace?, sixteenBit: Bool,
                               convertSourceColor: Bool = false, photo: PhotoAdjustments = PhotoAdjustments(),
                               checkCancellation: () throws -> Void) throws -> CGImage {
        try checkCancellation()
        guard strength.isFinite, (0...1).contains(strength), rectangles.allSatisfy(\.isValid),
              featherRange.contains(featherRadius) else {
            throw ProcessorError.invalidMedia("无效的 AI 强度、保护框或羽化半径")
        }
        let width = ai.width, height = ai.height
        try validateSize(width: width, height: height)
        let bits = sixteenBit ? 16 : 8
        let order: CGBitmapInfo = sixteenBit ? .byteOrder16Little : .byteOrder32Big
        let format = order.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let rowBytes = width * (bits / 2)
        let byteCount = rowBytes * height // Bounded by validateSize (at most 100 MP × 8).
        // A different-sized malloc block from each previous photo can stay
        // resident in the allocator cache. An anonymous, zero-filled mapping
        // is private to this image and unmapped on its final release.
        guard let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let base = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              base != MAP_FAILED else { throw ProcessorError.invalidMedia("无法分配保真融合画布") }
        // Accessing bitmapContext.data before makeImage can force Quartz to
        // snapshot the entire bitmap. Instead hand the exact storage to the
        // returned image, with one owner on every success/error/cancel path.
        var transferred = false
        defer { if !transferred { munmap(base, byteCount) } }
        try autoreleasepool {
            guard let baseline = CGContext(data: base, width: width, height: height, bitsPerComponent: bits,
                                           bytesPerRow: rowBytes, space: space, bitmapInfo: format) else {
                throw ProcessorError.invalidMedia("无法创建保真融合画布")
            }
            baseline.interpolationQuality = .high
            let drawable = convertSourceColor ? source : ImageMetadata.retaggedImage(source, as: space)
            try drawSource(drawable, into: baseline, space: space, checkCancellation: checkCancellation)
        }
        try checkCancellation()
        let weight = Int((strength * 4096).rounded())
        let boxes = rectangles.map { PixelBox($0, width: width, height: height) }
        if weight > 0 {
            let drawable = explicitByteOrder(ImageMetadata.retaggedImage(ai, as: space))
            // Reuse one conversion strip. Clip a native-sized draw to avoid
            // creating a new provider/decoder for every CGImage crop. The
            // first memory row is at the top of this bottom-up drawing space.
            let rows = min(height, 256, max(1, 1_048_576 / width))
            // Keep the model's native depth. Expand 8-bit samples by 257
            // inside the blend instead of converting a full 16-bit image.
            let detailBits = drawable.bitsPerComponent > 8 ? 16 : 8
            let detailOrder: CGBitmapInfo = detailBits == 16 ? .byteOrder16Little : .byteOrder32Big
            let detailFormat = detailOrder.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let band = CGContext(data: nil, width: width, height: rows, bitsPerComponent: detailBits,
                                       bytesPerRow: width * (detailBits / 2), space: space, bitmapInfo: detailFormat),
                  let detail = band.data else { throw ProcessorError.invalidMedia("无法读取保真融合像素") }
            band.setBlendMode(.copy)
            band.interpolationQuality = .none
            for first in stride(from: 0, to: height, by: rows) {
                try checkCancellation()
                autoreleasepool {
                    let count = min(rows, height - first)
                    band.draw(drawable, in: CGRect(x: 0, y: first + rows - height, width: width, height: height))
                    let target = base.advanced(by: first * rowBytes)
                    withExtendedLifetime(band) {
                        if sixteenBit && detailBits == 8 {
                            blend(base: target.assumingMemoryBound(to: UInt16.self), detail: detail.assumingMemoryBound(to: UInt8.self),
                                  width: width, first: first, count: count, weight: weight, boxes: boxes, radius: featherRadius)
                        } else if !sixteenBit && detailBits == 16 {
                            blend(base: target.assumingMemoryBound(to: UInt8.self), detail: detail.assumingMemoryBound(to: UInt16.self),
                                  width: width, first: first, count: count, weight: weight, boxes: boxes, radius: featherRadius)
                        } else if sixteenBit {
                            blend(base: target.assumingMemoryBound(to: UInt16.self), detail: detail.assumingMemoryBound(to: UInt16.self),
                                  width: width, first: first, count: count, weight: weight, boxes: boxes, radius: featherRadius)
                        } else {
                            blend(base: target.assumingMemoryBound(to: UInt8.self), detail: detail.assumingMemoryBound(to: UInt8.self),
                                  width: width, first: first, count: count, weight: weight, boxes: boxes, radius: featherRadius)
                        }
                    }
                }
            }
        }
        if photo.hasFinishing {
            if sixteenBit {
                try PhotoFilters.finish(base.assumingMemoryBound(to: UInt16.self), width: width, height: height,
                                        photo: photo, boxes: boxes, radius: featherRadius, checkCancellation: checkCancellation)
            } else {
                try PhotoFilters.finish(base.assumingMemoryBound(to: UInt8.self), width: width, height: height,
                                        photo: photo, boxes: boxes, radius: featherRadius, checkCancellation: checkCancellation)
            }
        }
        try checkCancellation()
        guard let provider = CGDataProvider(dataInfo: nil, data: base, size: byteCount, releaseData: { _, pixels, length in
            munmap(UnsafeMutableRawPointer(mutating: pixels), length)
        }) else { throw ProcessorError.invalidMedia("无法交付保真融合像素") }
        transferred = true
        guard let result = CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
                                   bytesPerRow: rowBytes, space: space, bitmapInfo: CGBitmapInfo(rawValue: format),
                                   provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw ProcessorError.invalidMedia("无法生成保真结果")
        }
        return result
    }

    /// The pointers are valid for the synchronous dispatch only. Each worker
    /// owns distinct destination rows and shares read-only detail samples.
    private struct BlendBuffers<Sample, Detail>: @unchecked Sendable {
        let base: UnsafeMutablePointer<Sample>
        let detail: UnsafePointer<Detail>
    }

    private static func blend<Sample: FixedWidthInteger & UnsignedInteger & Sendable,
                              Detail: FixedWidthInteger & UnsignedInteger & Sendable>(
        base: UnsafeMutablePointer<Sample>, detail: UnsafePointer<Detail>, width: Int, first: Int,
        count: Int, weight: Int, boxes: [PixelBox], radius: Int
    ) {
        let buffers = BlendBuffers(base: base, detail: detail)
        let workers = QueueExecutionPolicy.current.concurrency(min(count, ProcessInfo.processInfo.activeProcessorCount))
        QueueExecutionPolicy.observe?(.blend, workers)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let start = worker * count / workers, end = (worker + 1) * count / workers
            blendRows(start..<end, width: width, globalWeight: weight, buffers: buffers,
                      first: first, boxes: boxes, radius: radius)
        }
    }

    static func distances(_ mask: inout [UInt8], y: Int, boxes: [PixelBox], radius: Int) {
        mask.withUnsafeMutableBufferPointer { $0.update(repeating: UInt8(radius + 1)) }
        for box in boxes {
            let dy = max(0, max(box.y0 - y, y - box.y1 + 1))
            guard dy <= radius else { continue }
            // Preserve the entire interior. Overlapping feather bands use
            // the strongest protection, both for fusion and finishing.
            for x in max(0, box.x0 - radius)..<min(mask.count, box.x1 + radius) {
                let d = max(dy, max(box.x0 - x, x - box.x1 + 1))
                mask[x] = min(mask[x], UInt8(d))
            }
        }
    }

    private static func blendRows<Sample: FixedWidthInteger & UnsignedInteger & Sendable,
                                  Detail: FixedWidthInteger & UnsignedInteger & Sendable>(
        _ rows: Range<Int>, width: Int, globalWeight: Int, buffers: BlendBuffers<Sample, Detail>,
        first: Int, boxes: [PixelBox], radius: Int
    ) {
        let base = buffers.base, detail = buffers.detail
        func modelValue(_ index: Int) -> Int {
            let value = Int(detail[index])
            if Sample.bitWidth == Detail.bitWidth { return value }
            return Sample.bitWidth == 16 ? value * 257 : (value + 128) / 257
        }
        // At most 65 distances, including the fully unprotected sentinel.
        // Keep the established integer rounding at both component depths.
        let full = Int(Sample.max)
        let outside = UInt8(radius + 1)
        let weights = boxes.isEmpty ? [] : (0...Int(outside)).map { globalWeight * (full * $0 / Int(outside)) / full }
        var mask = [UInt8](repeating: outside, count: boxes.isEmpty ? 0 : width)
        for y in rows {
            if !mask.isEmpty {
                distances(&mask, y: first + y, boxes: boxes, radius: radius)
            }
            for x in 0..<width {
                let pixel = y * width + x, offset = pixel * 4
                let weight = mask.isEmpty ? globalWeight : weights[Int(mask[x])]
                if weight == 0 { continue }
                let sourceAlpha = Int(base[offset + 3]), detailAlpha = modelValue(offset + 3)
                // Keep the original alpha and integer rounding at both depths.
                for channel in 0..<3 {
                    let original = Int(base[offset + channel])
                    let adjusted: Int
                    if detailAlpha == 0 {
                        adjusted = Sample.bitWidth == 16 && sourceAlpha == 0 ? 0 : original
                    } else if detailAlpha == sourceAlpha {
                        adjusted = min(sourceAlpha, modelValue(offset + channel))
                    } else {
                        adjusted = min(sourceAlpha, (modelValue(offset + channel) * sourceAlpha + detailAlpha / 2) / detailAlpha)
                    }
                    base[offset + channel] = Sample((original * (4096 - weight) + adjusted * weight + 2048) / 4096)
                }
            }
        }
    }
}
