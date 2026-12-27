import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// VNRequest.cancel is the cross-thread cancellation API. All other request
/// configuration and result access stays on the performing thread.
private final class TextRequestCancellationMonitor: @unchecked Sendable {
    let request: VNRecognizeTextRequest
    let check: @Sendable () throws -> Void
    init(request: VNRecognizeTextRequest, check: @escaping @Sendable () throws -> Void) {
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
        [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && y >= 0 &&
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
    public let manualRegionCount: Int
    public let aiStrength: Double
    public var summary: String {
        "AI 强度 \(Int((aiStrength * 100).rounded()))% · 自动文字区 \(automaticRegionCount) · 手动保护区 \(manualRegionCount)" +
            (automaticRegionCount == 0 ? "；自动检测可能漏检，可手动框选。" : "；文字区保留原图插值，不重画文字。")
    }
}

public enum PhotoFidelityProcessor {
    public static let maximumPixels = 96_000_000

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
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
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
        let monitor = TextRequestCancellationMonitor(request: request, check: checkCancellation)
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { monitor.poll() }; timer.resume()
        defer { timer.cancel() }
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) }
        catch { try checkCancellation(); throw error }
        try checkCancellation()
        return (request.results ?? []).prefix(256).map { observation in
            let box = observation.boundingBox
            let paddingX = max(3 / Double(image.width), box.height * 0.12)
            let paddingY = max(3 / Double(image.height), box.height * 0.20)
            let x = max(0, box.minX - paddingX), y = max(0, 1 - box.maxY - paddingY)
            return ImageProtectionRectangle(x: x, y: y,
                width: min(1 - x, box.width + paddingX * 2),
                height: min(1 - y, box.height + paddingY * 2))
        }.filter(\.isValid)
    }

    public static func orientedImage(at url: URL) throws -> CGImage {
        let size = try ImageQualityAuditor.orientedPixelSize(at: url)
        try validateSize(width: size.width, height: size.height)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else {
            throw ProcessorError.invalidMedia("无法解码保真处理素材：\(url.lastPathComponent)")
        }
        return image
    }

    /// One image at a time, in the existing staging directory and before commit.
    public static func process(input: URL, selectionInput: URL, aiOutput: URL, output: URL,
                               options: ProcessingOptions,
                               checkCancellation: @escaping @Sendable () throws -> Void = { try Task.checkCancellation() }) throws -> PhotoFidelityReport {
        try checkCancellation()
        if let issue = options.validationIssue(for: .imageUpscale) { throw ProcessorError.invalidMedia(issue) }
        let size = try ImageQualityAuditor.orientedPixelSize(at: aiOutput)
        try validateSize(width: size.width, height: size.height)
        let manual = options.imageProtectionSelections.first { $0.input.standardizedFileURL == selectionInput.standardizedFileURL }
        if let manual, !manual.rectangles.isEmpty,
           try sourceSHA256(selectionInput, checkCancellation: checkCancellation) != manual.sourceSHA256 {
            throw ProcessorError.invalidMedia("源图片已改变，旧文字保护框未应用。请重新框选。")
        }
        let source = try orientedImage(at: input)
        try checkCancellation()
        let automatic = options.protectImageText ? try detectText(in: source, checkCancellation: checkCancellation) : []
        try checkCancellation()
        let ai = try orientedImage(at: aiOutput)
        let result = try (options.imageOutputFormat == .tiff
            ? compose16Bit(source: source, ai: ai, strength: options.imageAIStrength,
                          rectangles: automatic + (manual?.rectangles ?? []),
                          colorSpace: ImageMetadata.workingColorSpace(at: selectionInput, preference: options.imageColorSpace),
                          checkCancellation: checkCancellation)
            : compose(source: source, ai: ai, strength: options.imageAIStrength,
                      rectangles: automatic + (manual?.rectangles ?? []),
                      colorSpace: ImageMetadata.workingColorSpace(at: selectionInput, preference: options.imageColorSpace),
                      checkCancellation: checkCancellation))
        try checkCancellation()
        guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法写入保真图片")
        }
        CGImageDestinationAddImage(destination, result, [kCGImagePropertyOrientation: 1] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("保真图片写入失败") }
        try checkCancellation()
        return PhotoFidelityReport(automaticRegionCount: automatic.count, manualRegionCount: manual?.rectangles.count ?? 0,
                                   aiStrength: options.imageAIStrength)
    }

    public static func validateSize(width: Int, height: Int) throws {
        let (count, overflow) = width.multipliedReportingOverflow(by: height)
        guard width > 0, height > 0, !overflow, count <= maximumPixels else {
            throw ProcessorError.invalidMedia("保真融合图片超过 96 MP 内存预算，请降低倍率。")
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
        guard (2...4).contains(scale) else { throw ProcessorError.invalidMedia("原图插值倍率必须为 2–4") }
        try checkCancellation()
        let image = try orientedImage(at: input)
        let width = image.width * scale, height = image.height * scale
        try validateSize(width: width, height: height)
        let space = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard [8, 16].contains(bitsPerComponent), let space,
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent,
                 bytesPerRow: width * 4 * (bitsPerComponent / 8), space: space,
                 bitmapInfo: (bitsPerComponent == 16 ? CGBitmapInfo.byteOrder16Big.rawValue : CGBitmapInfo.byteOrder32Big.rawValue) | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ProcessorError.invalidMedia("无法分配原图插值画布")
        }
        canvas.interpolationQuality = .high
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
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
                                     rectangles: [ImageProtectionRectangle],
                                     colorSpace: CGColorSpace? = nil,
                                     checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> CGImage {
        guard strength.isFinite, (0...1).contains(strength), rectangles.allSatisfy(\.isValid) else {
            throw ProcessorError.invalidMedia("无效的 AI 强度或文字保护框")
        }
        let width = ai.width, height = ai.height
        try validateSize(width: width, height: height)
        // CGContext exposes 16-bit samples in host-endian memory. The blend
        // loop reads UInt16 directly, so use little-endian on Apple Silicon.
        let format = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let workingSpace = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space = workingSpace,
              let baseline = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                       bytesPerRow: width * 8, space: space, bitmapInfo: format),
              let detail = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                     bytesPerRow: width * 8, space: space, bitmapInfo: format) else {
            throw ProcessorError.invalidMedia("无法分配 16 位保真融合画布")
        }
        baseline.interpolationQuality = .high
        detail.interpolationQuality = .high
        let drawableSource = ImageMetadata.retaggedImage(source, as: space)
        let drawableAI = ImageMetadata.retaggedImage(ai, as: space)
        baseline.draw(drawableSource, in: CGRect(x: 0, y: 0, width: width, height: height))
        detail.draw(drawableAI, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let baseData = baseline.data, let aiData = detail.data else { throw ProcessorError.invalidMedia("无法读取 16 位保真画布") }
        let baseBytes = baseData.assumingMemoryBound(to: UInt16.self)
        let aiBytes = aiData.assumingMemoryBound(to: UInt16.self)
        var mask = [UInt16](repeating: 0, count: width * height)
        for box in rectangles {
            let x0 = max(0, Int(floor(box.x * Double(width)))), y0 = max(0, Int(floor(box.y * Double(height))))
            let x1 = min(width, Int(ceil((box.x + box.width) * Double(width)))), y1 = min(height, Int(ceil((box.y + box.height) * Double(height))))
            for y in max(0, y0 - 4)..<min(height, y1 + 4) {
                try checkCancellation()
                for x in max(0, x0 - 4)..<min(width, x1 + 4) {
                    let distance = max(0, max(max(x0 - x, x - x1 + 1), max(y0 - y, y - y1 + 1)))
                    mask[y * width + x] = max(mask[y * width + x], UInt16(max(0, 65_535 - distance * 13_107)))
                }
            }
        }
        let globalWeight = Int((strength * 4096).rounded())
        let batchRows = 256
        var batchStart = 0
        while batchStart < height {
            try checkCancellation()
            let end = min(height, batchStart + batchRows)
            for y in batchStart..<end {
                for x in 0..<width {
                    let pixel = y * width + x, offset = pixel * 4
                    let weight = globalWeight * (65_535 - Int(mask[pixel])) / 65_535
                    if weight == 0 { continue }
                    let sourceAlpha = Int(baseBytes[offset + 3]), detailAlpha = Int(aiBytes[offset + 3])
                    for channel in 0..<3 {
                        let adjusted = detailAlpha == 0 ? sourceAlpha == 0 ? 0 : Int(baseBytes[offset + channel]) :
                            min(sourceAlpha, (Int(aiBytes[offset + channel]) * sourceAlpha + detailAlpha / 2) / detailAlpha)
                        baseBytes[offset + channel] = UInt16((Int(baseBytes[offset + channel]) * (4096 - weight) + adjusted * weight + 2048) / 4096)
                    }
                }
            }
            batchStart = end
        }
        guard let result = baseline.makeImage() else { throw ProcessorError.invalidMedia("无法生成 16 位保真结果") }
        return result
    }

    public static func compose(source: CGImage, ai: CGImage, strength: Double,
                               rectangles: [ImageProtectionRectangle],
                               colorSpace: CGColorSpace? = nil,
                               checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> CGImage {
        guard strength.isFinite, (0...1).contains(strength), rectangles.allSatisfy(\.isValid) else {
            throw ProcessorError.invalidMedia("无效的 AI 强度或文字保护框")
        }
        let width = ai.width, height = ai.height
        try validateSize(width: width, height: height)
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let workingSpace = colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)
        guard let space = workingSpace,
              let baseline = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                       bytesPerRow: width * 4, space: space, bitmapInfo: format),
              let detail = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space, bitmapInfo: format) else {
            throw ProcessorError.invalidMedia("无法分配保真融合画布")
        }
        baseline.interpolationQuality = .high
        let drawableSource = ImageMetadata.retaggedImage(source, as: space)
        let drawableAI = ImageMetadata.retaggedImage(ai, as: space)
        baseline.draw(drawableSource, in: CGRect(x: 0, y: 0, width: width, height: height))
        detail.draw(drawableAI, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let baseData = baseline.data, let aiData = detail.data else { throw ProcessorError.invalidMedia("无法读取保真画布") }
        let baseBytes = baseData.assumingMemoryBound(to: UInt8.self)
        let aiBytes = aiData.assumingMemoryBound(to: UInt8.self)
        var mask = [UInt8](repeating: 0, count: width * height)
        // Fully preserve each requested box. Feather only OUTSIDE its boundary.
        for box in rectangles {
            let x0 = max(0, Int(floor(box.x * Double(width)))), y0 = max(0, Int(floor(box.y * Double(height))))
            let x1 = min(width, Int(ceil((box.x + box.width) * Double(width))))
            let y1 = min(height, Int(ceil((box.y + box.height) * Double(height))))
            for y in max(0, y0 - 4)..<min(height, y1 + 4) {
                try checkCancellation()
                for x in max(0, x0 - 4)..<min(width, x1 + 4) {
                    let distance = max(0, max(max(x0 - x, x - x1 + 1), max(y0 - y, y - y1 + 1)))
                    let value = UInt8(max(0, 255 - distance * 51))
                    mask[y * width + x] = max(mask[y * width + x], value)
                }
            }
        }
        let globalWeight = Int((strength * 4096).rounded())
        if globalWeight > 0 {
            // Rows are blended in parallel bands. Cancellation is checked on
            // the calling thread between batches, where its closure is valid.
            let batchRows = 256
            let bandCount = max(1, ProcessInfo.processInfo.activeProcessorCount)
            try mask.withUnsafeBufferPointer { maskBytes in
                let buffers = BlendBuffers(mask: maskBytes, base: baseBytes, detail: aiBytes)
                var batchStart = 0
                while batchStart < height {
                    try checkCancellation()
                    let batchEnd = min(height, batchStart + batchRows)
                    let bandRows = (batchEnd - batchStart + bandCount - 1) / bandCount
                    let firstRow = batchStart
                    DispatchQueue.concurrentPerform(iterations: (batchEnd - batchStart + bandRows - 1) / bandRows) { band in
                        let start = firstRow + band * bandRows
                        blendRows(start..<min(batchEnd, start + bandRows), width: width, globalWeight: globalWeight, buffers: buffers)
                    }
                    batchStart = batchEnd
                }
            }
        }
        guard let result = baseline.makeImage() else { throw ProcessorError.invalidMedia("无法生成保真结果") }
        return result
    }

    /// The canvases shared by the parallel blend; each band writes its own rows.
    private struct BlendBuffers: @unchecked Sendable {
        let mask: UnsafeBufferPointer<UInt8>
        let base: UnsafeMutablePointer<UInt8>
        let detail: UnsafeMutablePointer<UInt8>
    }

    private static func blendRows(_ rows: Range<Int>, width: Int, globalWeight: Int, buffers: BlendBuffers) {
        let mask = buffers.mask, base = buffers.base, detail = buffers.detail
        for y in rows {
            for x in 0..<width {
                let pixel = y * width + x, offset = pixel * 4
                let weight = globalWeight * (255 - Int(mask[pixel])) / 255
                if weight == 0 { continue }
                let sourceAlpha = Int(base[offset + 3]), detailAlpha = Int(detail[offset + 3])
                // Keep original transparency, including when the model altered alpha.
                for channel in 0..<3 {
                    let adjusted = detailAlpha == 0 ? Int(base[offset + channel]) :
                        min(sourceAlpha, (Int(detail[offset + channel]) * sourceAlpha + detailAlpha / 2) / detailAlpha)
                    base[offset + channel] = UInt8((Int(base[offset + channel]) * (4096 - weight) + adjusted * weight + 2048) / 4096)
                }
            }
        }
    }
}
