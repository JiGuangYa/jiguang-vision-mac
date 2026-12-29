import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os

public struct EncodedImageOutput: Sendable {
    public let url: URL
    public let format: ImageOutputFormat
    public let fellBackToPNGForTransparency: Bool
    /// Nil for PNG requests. PNG always retains alpha, so no scan is necessary.
    public let sourceHasTransparentPixels: Bool?
}

/// ImageIO encoder shared by every image route. Metadata is attached during
/// encoding for HEIC and AVIF, whose post-write metadata merge silently drops
/// capture fields. PNG, JPEG and TIFF use the same metadata dictionary too so
/// orientation and ICC remain consistent.
public enum ImageOutputEncoder {
    public static func encode(
        stagedPNG: URL,
        into workDirectory: URL,
        format: ImageOutputFormat,
        quality: ImageOutputQuality,
        compression: ImageCompression = .init()
    ) throws -> EncodedImageOutput {
        try encode(stagedPNG: stagedPNG, into: workDirectory, format: format, quality: quality,
                   metadataSource: nil, preserveMetadata: false, preserveLocation: false,
                   colorSpace: nil, compression: compression)
    }

    public static func encode(
        stagedPNG: URL,
        into workDirectory: URL,
        format: ImageOutputFormat,
        quality: ImageOutputQuality,
        metadataSource: URL?,
        preserveMetadata: Bool,
        preserveLocation: Bool,
        colorSpace: CGColorSpace?,
        compression: ImageCompression = .init()
    ) throws -> EncodedImageOutput {
        let original = preserveMetadata ? metadataSource.flatMap(ImageMetadata.Capture.init(at:)) : nil
        let capture = original.flatMap {
            ImageMetadata.hasPreservableMetadata($0.properties, preserveLocation: preserveLocation) ? $0 : nil
        }
        return try encode(stagedPNG: stagedPNG, into: workDirectory, format: format, quality: quality,
                          capture: capture, preserveLocation: preserveLocation, colorSpace: colorSpace, compression: compression)
    }

    static func encode(
        stagedPNG: URL, into workDirectory: URL, format requestedFormat: ImageOutputFormat,
        quality: ImageOutputQuality, capture: ImageMetadata.Capture?,
        preserveLocation: Bool, colorSpace: CGColorSpace?, compression: ImageCompression = .init()
    ) throws -> EncodedImageOutput {
        if let issue = compression.validationIssue(for: requestedFormat) { throw ProcessorError.invalidOptions(issue) }
        if requestedFormat == .png && capture == nil && colorSpace == nil {
            return EncodedImageOutput(url: stagedPNG, format: .png, fellBackToPNGForTransparency: false, sourceHasTransparentPixels: nil)
        }
        return try autoreleasepool {
            let (_, image) = try decodedImage(at: stagedPNG)
            let sourceHasTransparency = requestedFormat == .png ? nil : try containsTransparentPixels(image)
            let fallback = requestedFormat == .jpeg && sourceHasTransparency == true
            let format: ImageOutputFormat = fallback ? .png : requestedFormat
            if fallback && capture == nil && colorSpace == nil {
                return EncodedImageOutput(url: stagedPNG, format: .png, fellBackToPNGForTransparency: true,
                                          sourceHasTransparentPixels: true)
            }
            let output = workDirectory.appendingPathComponent("encoded-\(UUID().uuidString)")
                .appendingPathExtension(format.fileExtension)
            let targetSpace = colorSpace ?? image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let outputImage: CGImage
            if format == .tiff {
                outputImage = try make16BitImage(image, colorSpace: targetSpace, hasAlpha: sourceHasTransparency == true)
            } else {
                // The super-resolution engine may attach an sRGB chunk to
                // bytes that are actually in the remembered working space.
                // Re-tag the bytes without ICC conversion.
                if let colorSpace {
                    outputImage = ImageMetadata.retaggedImage(image, as: colorSpace)
                } else if format == .png {
                    outputImage = image
                } else if let srgb = CGColorSpace(name: CGColorSpace.sRGB) {
                    // Preserve v1.10.0's ordinary sRGB encoding path for
                    // grayscale, indexed and unprofiled sources.
                    outputImage = ImageMetadata.retaggedImage(image, as: srgb)
                } else {
                    outputImage = image
                }
            }
            try write(outputImage, to: output, format: format, quality: quality,
                      capture: capture, preserveLocation: preserveLocation, compression: compression)
            return EncodedImageOutput(url: output, format: format, fellBackToPNGForTransparency: fallback,
                                      sourceHasTransparentPixels: sourceHasTransparency)
        }
    }

    /// Both newly resized pixels and completed engine PNGs use this writer.
    /// A codec rejecting metadata can retry with the same decoded pixels.
    static func write(
        _ outputImage: CGImage, to output: URL, format: ImageOutputFormat, quality: ImageOutputQuality,
        capture: ImageMetadata.Capture?, preserveLocation: Bool, compression: ImageCompression = .init()
    ) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            output as CFURL, format.typeIdentifier as CFString, 1, nil
        ) else {
            throw ProcessorError.outputValidationFailed("此 Mac 无法写入 \(format.title)")
        }
        add(outputImage, to: destination, format: format, quality: quality, capture: capture,
            preserveLocation: preserveLocation, compression: compression)
        guard CGImageDestinationFinalize(destination),
              let writtenSource = CGImageSourceCreateWithURL(output as CFURL, nil),
              CGImageSourceGetStatus(writtenSource) == .statusComplete,
              CGImageSourceGetStatusAtIndex(writtenSource, 0) == .statusComplete else {
            try? FileManager.default.removeItem(at: output)
            if capture != nil {
                return try write(outputImage, to: output, format: format, quality: quality,
                                 capture: nil, preserveLocation: false, compression: compression)
            }
            throw ProcessorError.outputValidationFailed("无法编码 \(format.title)")
        }
        if format == .tiff {
            let properties = CGImageSourceCopyPropertiesAtIndex(writtenSource, 0, nil) as? [CFString: Any]
            let directory = properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            guard directory?[kCGImagePropertyTIFFCompression] as? Int == compression.tiff.tag,
                  properties?[kCGImagePropertyDepth] as? Int == 16 else {
                try? FileManager.default.removeItem(at: output)
                throw ProcessorError.outputValidationFailed("此 Mac 未能按 \(compression.tiff.title) 写入 16 位 TIFF")
            }
        }
    }

    /// Generate the metadata template in memory. No shared pathname, no
    /// metadata-free retry that could masquerade as a successful template.
    static func pngTemplate(_ image: CGImage, capture: ImageMetadata.Capture?, preserveLocation: Bool) -> Data? {
        let bytes = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            bytes, ImageOutputFormat.png.typeIdentifier as CFString, 1, nil
        ) else { return nil }
        add(image, to: destination, format: .png, quality: .high, capture: capture, preserveLocation: preserveLocation)
        guard CGImageDestinationFinalize(destination), bytes.length <= 16 << 20 else { return nil }
        return bytes as Data
    }

    private static func add(
        _ outputImage: CGImage, to destination: CGImageDestination, format: ImageOutputFormat, quality: ImageOutputQuality,
        capture: ImageMetadata.Capture?, preserveLocation: Bool, compression: ImageCompression = .init()
    ) {
        var properties: [CFString: Any]
        if let capture {
            properties = ImageMetadata.sanitizedProperties(
                capture.properties,
                size: (outputImage.width, outputImage.height),
                preserveLocation: preserveLocation
            )
            // The source profile describes source channel values. The
            // CGImage below carries the selected working profile, so a
            // stale ProfileName here would mislabel sRGB output as P3.
            properties.removeValue(forKey: kCGImagePropertyProfileName)
        } else {
            // Keep the v1.10.0 ordinary encoding dictionary byte-for-byte
            // compatible. Dimensions are already carried by CGImage.
            properties = [kCGImagePropertyOrientation: 1]
        }
        let keywords = capture.map(keywordValues) ?? []
        if !keywords.isEmpty, var iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            iptc["Keywords" as CFString] = keywords
            properties[kCGImagePropertyIPTCDictionary] = iptc
        }
        var options = properties
        if format == .png, outputImage.bitsPerComponent == 8 {
            // Delta coding against the left pixel avoids evaluating all five
            // lossless predictors on every row of a large RGB(A) image.
            var png = options[kCGImagePropertyPNGDictionary] as? [CFString: Any] ?? [:]
            png[kCGImagePropertyPNGCompressionFilter] = IMAGEIO_PNG_FILTER_SUB
            options[kCGImagePropertyPNGDictionary] = png
        }
        if format.isLossy {
            options[kCGImageDestinationLossyCompressionQuality] = compression.fractionalQuality(quality, format: format)
        }
        if format == .tiff {
            options[kCGImagePropertyTIFFCompression] = compression.tiff.tag
            options[kCGImagePropertyDepth] = 16
            var tiff = options[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            tiff[kCGImagePropertyTIFFCompression] = compression.tiff.tag
            options[kCGImagePropertyTIFFDictionary] = tiff
        }
        if let metadata = captureMetadata(
            capture, keywords: keywords, preserveLocation: preserveLocation
        ) {
            CGImageDestinationAddImageAndMetadata(destination, outputImage, metadata, options as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, outputImage, options as CFDictionary)
        }
    }

    public static func hasTransparentPixels(at url: URL) throws -> Bool {
        try autoreleasepool {
            let (_, image) = try decodedImage(at: url)
            return try containsTransparentPixels(image)
        }
    }

    public static func validateEncoded(
        _ url: URL,
        expectedWidth: Int,
        expectedHeight: Int,
        expectsAlpha: Bool
    ) throws {
        try validateEncoded(url, expectedWidth: expectedWidth, expectedHeight: expectedHeight,
                            expectsAlpha: expectsAlpha, checkedPNG: false)
    }

    static func validateEncoded(
        _ url: URL, expectedWidth: Int, expectedHeight: Int, expectsAlpha: Bool, checkedPNG: Bool
    ) throws {
        // After a large lossy decode the system codec can return an entire
        // surface to malloc without returning its pages to the kernel. Drain
        // the source and autorelease pool first, then request one raster's
        // worth of unused pages. Never trim per video frame or small image.
        var reclaim = 0
        defer { if reclaim > 0 { _ = malloc_zone_pressure_relief(nil, reclaim) } }
        try autoreleasepool {
            let ext = url.pathExtension.lowercased()
            let expectedFormat = ext == "jpeg" ? .jpeg : ext == "tiff" ? .tiff
                : ImageOutputFormat.allCases.first { $0.fileExtension == ext }
            if expectedFormat == .jpeg || expectedFormat == .heic || expectedFormat == .avif {
                try verifyContainer(url, isHEIF: expectedFormat != .jpeg)
            } else if expectedFormat == .webp {
                try WebPOutput.validate(url, width: expectedWidth, height: expectedHeight)
            } else if expectedFormat == .png && !checkedPNG {
                _ = try StagedPNG.validate(url, checkCancellation: { try Task.checkCancellation() })
            }
            let (source, image) = try decodedImage(at: url, expectedFormat: expectedFormat,
                                                   width: expectedWidth, height: expectedHeight)
            defer { CGImageSourceRemoveCacheAtIndex(source, CGImageSourceGetPrimaryImageIndex(source)) }
            if (expectedFormat == .jpeg || expectedFormat == .heic),
               image.width > 0, image.height > 0, image.width <= Int.max / 4 / image.height,
               image.width * image.height >= 32 << 20 {
                reclaim = image.width * image.height * 4
            }
            guard image.width == expectedWidth, image.height == expectedHeight else {
                throw ProcessorError.outputValidationFailed("编码后的图片尺寸不符")
            }
            guard let expectedFormat,
                  (CGImageSourceGetType(source) as String?) == expectedFormat.typeIdentifier else {
                throw ProcessorError.outputValidationFailed("编码后的图片格式与扩展名不符")
            }
            let hasTransparency = expectsAlpha && expectedFormat.supportsAlpha
                ? try containsTransparentPixels(image) : false
            guard CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetStatusAtIndex(source, CGImageSourceGetPrimaryImageIndex(source)) == .statusComplete else {
                throw ProcessorError.outputValidationFailed("编码后的图片未完整解码")
            }
            if expectsAlpha, expectedFormat.supportsAlpha, !hasTransparency {
                throw ProcessorError.outputValidationFailed("编码后的图片丢失透明像素")
            }
            // ImageIO may expose a decoded TIFF as an 8-bit CGImage even when
            // the file stores 16-bit samples. The independent TIFF reader and
            // the destination's depth tag are authoritative for this check.
        }
    }

    private static func captureMetadata(
        _ capture: ImageMetadata.Capture?, keywords: [String], preserveLocation: Bool
    ) -> CGImageMetadata? {
        guard let capture else { return nil }
        let copied = ImageMetadata.tags(in: capture, preserveLocation: preserveLocation)
        guard copied != nil || !keywords.isEmpty else { return nil }
        let metadata = copied ?? CGImageMetadataCreateMutable()
        guard !keywords.isEmpty else { return metadata }
        guard CGImageMetadataSetValueWithPath(
            metadata, nil, "dc:subject" as CFString, keywords as CFArray
        ) else { return nil }
        return metadata
    }

    private static func keywordValues(_ capture: ImageMetadata.Capture) -> [String] {
        var values: [String] = []
        func append(_ value: String) {
            let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty,
                  !values.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame }) else { return }
            values.append(value)
        }
        if let iptc = capture.properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any],
           let item = iptc.first(where: {
               String(describing: $0.key).caseInsensitiveCompare("Keywords") == .orderedSame
           })?.value {
            appendKeywordValue(item, append: append)
        }
        if let metadata = capture.metadata,
           let tag = CGImageMetadataCopyTagWithPath(metadata, nil, "dc:subject" as CFString),
           let item = CGImageMetadataTagCopyValue(tag) {
            appendMetadataSubject(item, append: append)
        }
        // ImageIO merges XMP dc:subject over IPTC Keywords. JPEG's original
        // IPTC IIM block is still authoritative, so recover its keyword
        // datasets before writing the merged dc:subject array.
        for value in rawJPEGIPTCKeywords(at: capture.url) { append(value) }
        return values
    }

    private static func appendKeywordValue(_ value: Any, append: (String) -> Void) {
        if let values = value as? [Any] {
            values.forEach { appendKeywordValue($0, append: append) }
        } else if let values = value as? NSArray {
            values.forEach { appendKeywordValue($0, append: append) }
        } else if let value = value as? String {
            append(value)
        }
    }

    private static func appendMetadataSubject(_ value: Any, depth: Int = 0, append: (String) -> Void) {
        guard depth < 32 else { return }
        if let value = value as? String { append(value); return }
        guard let values = value as? NSArray else { return }
        for item in values {
            if let text = item as? String { append(text); continue }
            guard CFGetTypeID(item as CFTypeRef) == CGImageMetadataTagGetTypeID() else { continue }
            let tag = item as! CGImageMetadataTag
            if let value = CGImageMetadataTagCopyValue(tag) {
                appendMetadataSubject(value, depth: depth + 1, append: append)
            }
        }
    }

    private static func rawJPEGIPTCKeywords(at url: URL) -> [String] {
        guard ["jpg", "jpeg"].contains(url.pathExtension.lowercased()),
              let bytes = try? Data(contentsOf: url, options: .mappedIfSafe) else { return [] }
        guard bytes.count > 4, bytes[0] == 0xff, bytes[1] == 0xd8 else { return [] }
        var position = 2
        var result: [String] = []
        while position + 4 <= bytes.count {
            guard bytes[position] == 0xff else { position += 1; continue }
            while position < bytes.count, bytes[position] == 0xff { position += 1 }
            guard position < bytes.count else { break }
            let marker = bytes[position]; position += 1
            if marker == 0xd9 || marker == 0xda { break }
            guard position + 2 <= bytes.count else { break }
            let length = Int(bytes[position]) << 8 | Int(bytes[position + 1]); position += 2
            guard length >= 2, position + length - 2 <= bytes.count else { break }
            let payload = Array(bytes[position..<(position + length - 2)]); position += length - 2
            guard marker == 0xed,
                  payload.starts(with: Array("Photoshop 3.0\0".utf8)) else { continue }
            var cursor = "Photoshop 3.0\0".utf8.count
            while cursor + 12 <= payload.count {
                guard Array(payload[cursor..<(cursor + 4)]) == [0x38, 0x42, 0x49, 0x4d] else { break }
                let resourceID = Int(payload[cursor + 4]) << 8 | Int(payload[cursor + 5]); cursor += 6
                guard cursor < payload.count else { break }
                let nameLength = Int(payload[cursor]); cursor += 1
                guard cursor + nameLength <= payload.count else { break }
                cursor += nameLength
                if (1 + nameLength) % 2 != 0 { cursor += 1 }
                guard cursor + 4 <= payload.count else { break }
                let size = Int(payload[cursor]) << 24 | Int(payload[cursor + 1]) << 16 |
                    Int(payload[cursor + 2]) << 8 | Int(payload[cursor + 3]); cursor += 4
                guard size >= 0, cursor + size <= payload.count else { break }
                let block = Array(payload[cursor..<(cursor + size)]); cursor += size
                if size % 2 != 0 { cursor += 1 }
                guard resourceID == 0x0404 else { continue }
                var i = 0
                while i + 5 <= block.count {
                    guard block[i] == 0x1c else { i += 1; continue }
                    let record = block[i + 1], dataset = block[i + 2]
                    let count = Int(block[i + 3]) << 8 | Int(block[i + 4]); i += 5
                    guard i + count <= block.count else { break }
                    if record == 2, dataset == 25,
                       let value = String(data: Data(block[i..<(i + count)]), encoding: .utf8) {
                        // Other encodings are left to ImageIO; guessing one
                        // would add a garbled second copy of the keyword.
                        result.append(value)
                    }
                    i += count
                }
            }
        }
        return result
    }

    /// Some decoders recover an incomplete final scan or grid and still
    /// return an image. Inspect the encoder's framing before decoding pixels.
    private static func verifyContainer(_ url: URL, isHEIF: Bool) throws {
        let corrupt = ProcessorError.outputValidationFailed("编码图片的文件数据不完整")
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size >= 4 else { throw corrupt }
        guard isHEIF else {
            try file.seek(toOffset: 0)
            guard try file.read(upToCount: 2) == Data([0xff, 0xd8]) else { throw corrupt }
            try file.seek(toOffset: size - 2)
            guard try file.read(upToCount: 2) == Data([0xff, 0xd9]) else { throw corrupt }
            return
        }
        var offset: UInt64 = 0, media = false, metadata = false
        while offset < size {
            try Task.checkCancellation()
            let remaining = size - offset
            try file.seek(toOffset: offset)
            guard remaining >= 8, let header = try file.read(upToCount: 16), header.count >= 8 else { throw corrupt }
            let (length, type, headerSize) = try header.withUnsafeBytes { raw -> (UInt64, UInt32, UInt64) in
                let short = UInt32(bigEndian: raw.loadUnaligned(as: UInt32.self))
                let type = UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                guard short == 1 else { return (short == 0 ? remaining : UInt64(short), type, 8) }
                guard raw.count == 16 else { throw corrupt }
                let extended = UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
                guard extended >= 16 else { throw corrupt }
                return (extended, type, 16)
            }
            guard length >= 8, length <= remaining else { throw corrupt }
            if type == 0x6d646174 && length > headerSize { media = true } // mdat
            if type == 0x6d657461 { metadata = true } // meta
            offset += length
        }
        guard media, metadata else { throw corrupt }
    }

    private static func decodedImage(
        at url: URL, expectedFormat: ImageOutputFormat? = nil, width: Int? = nil, height: Int? = nil
    ) throws -> (CGImageSource, CGImage) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw ProcessorError.outputValidationFailed("无法完整读取编码图片")
        }
        // Use the HEIF primary item even when index zero is an auxiliary
        // image. Decode all its pixels now, with no thumbnail or size hint.
        let index = CGImageSourceGetPrimaryImageIndex(source)
        if let expectedFormat, expectedFormat.usesFFmpeg || expectedFormat == .tiff {
            // Check the header before allocating a raster. Also reject a
            // multi-page TIFF or animation masquerading as a still image.
            guard CGImageSourceGetType(source) as String? == expectedFormat.typeIdentifier,
                  CGImageSourceGetCount(source) == 1, index == 0,
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  properties[kCGImagePropertyPixelWidth] as? Int == width,
                  properties[kCGImagePropertyPixelHeight] as? Int == height else {
                throw ProcessorError.outputValidationFailed("成品格式、帧数或像素尺寸不符")
            }
            if expectedFormat == .tiff {
                let directory = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                guard properties[kCGImagePropertyDepth] as? Int == 16,
                      let compression = directory?[kCGImagePropertyTIFFCompression] as? Int,
                      TIFFCompression.allCases.contains(where: { $0.tag == compression }) else {
                    throw ProcessorError.outputValidationFailed("TIFF 位深或压缩方式不符")
                }
            }
        }
        guard index < CGImageSourceGetCount(source),
              let image = CGImageSourceCreateImageAtIndex(source, index, [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else {
            throw ProcessorError.outputValidationFailed("无法完整读取编码图片")
        }
        return (source, image)
    }

    private static func make16BitImage(_ image: CGImage, colorSpace: CGColorSpace, hasAlpha: Bool) throws -> CGImage {
        let bitmapInfo = CGBitmapInfo.byteOrder16Big.rawValue
            | (hasAlpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue
        let bytesPerRow = image.width * 8
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 16, bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else {
            throw ProcessorError.outputValidationFailed("无法分配 16 位 TIFF 画布")
        }
        context.interpolationQuality = .high
        let drawable = ImageMetadata.retaggedImage(image, as: colorSpace)
        context.draw(drawable, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let result = context.makeImage(), result.bitsPerComponent == 16 else {
            throw ProcessorError.outputValidationFailed("无法生成 16 位 TIFF")
        }
        return result
    }

    package static func containsTransparentPixels(_ image: CGImage) throws -> Bool {
        let alphaFirst: Bool
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        case .first, .premultipliedFirst: alphaFirst = true
        default: alphaFirst = false
        }

        // CoreGraphics names components in word order. Little-endian BGRA,
        // for instance, is reported as premultipliedFirst.
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        if image.bitsPerComponent == 16, image.bitsPerPixel == 64,
           image.colorSpace?.model == .rgb, image.decode == nil, !image.bitmapInfo.contains(.floatComponents),
           [.byteOrderDefault, .byteOrder16Big, .byteOrder16Little].contains(order),
           image.bytesPerRow >= image.width * 8,
           let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
           CFDataGetLength(data) / image.bytesPerRow >= image.height {
            // Do not round a nearly opaque 16-bit alpha (e.g. 65534) up
            // to 255 and subsequently discard the entire alpha channel.
            return try withExtendedLifetime(data) {
                for y in 0..<image.height {
                    if y.isMultiple(of: 64) { try Task.checkCancellation() }
                    let row = bytes + y * image.bytesPerRow + (alphaFirst ? 0 : 6)
                    for x in 0..<image.width where row[x * 8] != 255 || row[x * 8 + 1] != 255 { return true }
                }
                return false
            }
        }
        if image.bitsPerComponent == 8, image.bitsPerPixel == 32,
           image.colorSpace?.model == .rgb, image.decode == nil,
           [.byteOrderDefault, .byteOrder32Big, .byteOrder32Little].contains(order),
           image.bytesPerRow >= image.width * 4,
           let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data),
           CFDataGetLength(data) / image.bytesPerRow >= image.height {
            let alpha = alphaFirst != (order == .byteOrder32Little) ? 0 : 3
            return withExtendedLifetime(data) {
                scanAlpha(bytes, width: image.width, height: image.height, stride: image.bytesPerRow, alpha: alpha)
            }
        }
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
              ), let data = context.data else {
            throw ProcessorError.outputValidationFailed("无法解码图片像素")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return withExtendedLifetime(context) {
            scanAlpha(data.assumingMemoryBound(to: UInt8.self), width: image.width, height: image.height,
                      stride: context.bytesPerRow, alpha: 3)
        }
    }

    // The owner of this immutable memory outlives concurrentPerform.
    private struct AlphaPlane: @unchecked Sendable {
        let bytes: UnsafePointer<UInt8>
    }

    private static func scanAlpha(
        _ bytes: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int, alpha: Int
    ) -> Bool {
        let plane = AlphaPlane(bytes: bytes)
        let found = OSAllocatedUnfairLock(initialState: false)
        let bands = QueueExecutionPolicy.current.concurrency(min(height, ProcessInfo.processInfo.activeProcessorCount))
        DispatchQueue.concurrentPerform(iterations: bands) { band in
            for y in (band * height / bands)..<((band + 1) * height / bands) {
                if found.withLock({ $0 }) { return }
                let row = plane.bytes + y * stride + alpha
                for x in 0..<width where row[x * 4] != 255 {
                    found.withLock { $0 = true }
                    return
                }
            }
        }
        return found.withLock { $0 }
    }
}
