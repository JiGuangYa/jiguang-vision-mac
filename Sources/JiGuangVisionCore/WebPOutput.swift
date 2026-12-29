import CoreGraphics
import Foundation
import ImageIO

/// FFmpeg's WebP muxer writes the pixels, but discards the working ICC
/// profile and capture tags. Package just its still-image payload with the
/// same sanitized metadata used for PNG. Never copy tags from the input.
enum WebPOutput {
    private static let malformed = ProcessorError.outputValidationFailed("WebP 文件不完整或压缩方式不符")

    static func finish(
        _ url: URL, width: Int, height: Int, hasAlpha: Bool, lossless: Bool, space: CGColorSpace,
        capture: ImageMetadata.Capture?, preserveLocation: Bool, check: () throws -> Void
    ) throws {
        let bytes = try contents(url)
        let frame = try payload(bytes, width: width, height: height)
        guard lossless == frame.lossless, !hasAlpha || frame.alpha else { throw malformed }
        guard let icc = space.copyICCData() as Data?, !icc.isEmpty else {
            throw ProcessorError.outputValidationFailed("无法嵌入 WebP 色彩配置")
        }
        var flags: UInt8 = 0x20
        if hasAlpha || frame.alpha { flags |= 0x10 }
        var tags = Data()
        if let capture {
            let (exif, xmp) = try metadata(capture, preserveLocation: preserveLocation, width: width, height: height)
            if !exif.isEmpty { flags |= 0x08; tags.append(chunk("EXIF", exif)) }
            if !xmp.isEmpty { flags |= 0x04; tags.append(chunk("XMP ", xmp)) }
        }
        var extended = Data([flags, 0, 0, 0])
        extended.append(little(width - 1, count: 3))
        extended.append(little(height - 1, count: 3))
        let header = chunk("VP8X", extended) + chunk("ICCP", icc)
        let size = 4 + header.count + frame.range.count + tags.count
        guard size <= UInt32.max else { throw malformed }
        let temp = url.appendingPathExtension("tmp")
        try (Data("RIFF".utf8) + little(size) + Data("WEBP".utf8) + header).write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = try FileHandle(forWritingTo: temp)
        defer { try? file.close() }
        try file.seekToEnd()
        for start in stride(from: frame.range.lowerBound, to: frame.range.upperBound, by: 1 << 20) {
            try check()
            try file.write(contentsOf: bytes[start..<min(frame.range.upperBound, start + (1 << 20))])
        }
        try file.write(contentsOf: tags)
        try file.close()
        try check()
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
    }

    static func validate(_ url: URL, width: Int, height: Int) throws {
        _ = try payload(contents(url), width: width, height: height)
    }

    private static func contents(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= Int(UInt32.max) + 8 else { throw malformed }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }

    private static func payload(
        _ bytes: Data, width: Int, height: Int
    ) throws -> (range: Range<Int>, lossless: Bool, alpha: Bool) {
        guard bytes.count >= 20, bytes.starts(with: "RIFF".utf8),
              bytes[8..<12].elementsEqual("WEBP".utf8),
              (1...ImageCompression.webPMaximumDimension).contains(width),
              (1...ImageCompression.webPMaximumDimension).contains(height),
              bytes.count == 8 + word(bytes, at: 4, littleEndian: true) else { throw malformed }
        var start = 12
        var alpha: Range<Int>?
        var frame: Range<Int>?
        var flags: UInt8?
        var found: UInt8 = 0
        var lossless = false
        while start < bytes.count {
            try Task.checkCancellation()
            guard start <= bytes.count - 8 else { throw malformed }
            let length = word(bytes, at: start + 4, littleEndian: true)
            let body = start + 8, end = body + length + length % 2
            guard length > 0, end <= bytes.count, length.isMultiple(of: 2) || bytes[end - 1] == 0 else { throw malformed }
            let type = String(decoding: bytes[start..<(start + 4)], as: UTF8.self)
            switch type {
            case "VP8X":
                guard start == 12, length == 10, bytes[body] & 0xc3 == 0,
                      bytes[(body + 1)..<(body + 4)].allSatisfy({ $0 == 0 }),
                      bytes[(body + 4)..<(body + 7)].elementsEqual(little(width - 1, count: 3)),
                      bytes[(body + 7)..<end].elementsEqual(little(height - 1, count: 3)) else { throw malformed }
                flags = bytes[body]
            case "ICCP", "EXIF", "XMP ":
                let bit: UInt8 = type == "ICCP" ? 0x20 : type == "EXIF" ? 0x08 : 0x04
                guard flags != nil, found & bit == 0, (type == "ICCP") == (frame == nil) else { throw malformed }
                found |= bit
            case "ALPH":
                guard flags != nil, alpha == nil, frame == nil else { throw malformed }
                found |= 0x10
                alpha = start..<end
            case "VP8 ", "VP8L":
                lossless = type == "VP8L"
                guard frame == nil, length >= 5,
                      alpha == nil || (!lossless && alpha?.upperBound == start) else { throw malformed }
                if lossless {
                    let header = word(bytes, at: body + 1, littleEndian: true)
                    guard bytes[body] == 0x2f, header >> 29 == 0,
                          (header & 0x3fff) + 1 == width, ((header >> 14) & 0x3fff) + 1 == height else { throw malformed }
                    if header & (1 << 28) != 0 { found |= 0x10 }
                } else {
                    guard length >= 10, bytes[body] & 1 == 0,
                          bytes[(body + 3)..<(body + 6)].elementsEqual([0x9d, 0x01, 0x2a]) else { throw malformed }
                    let dimensions = word(bytes, at: body + 6, littleEndian: true)
                    guard dimensions & 0x3fff == width, (dimensions >> 16) & 0x3fff == height else { throw malformed }
                }
                frame = (alpha?.lowerBound ?? start)..<end
            default: throw malformed // No animations or unknown pixel layouts.
            }
            start = end
        }
        guard let frame, flags == nil || flags == found else { throw malformed }
        return (frame, lossless, found & 0x10 != 0)
    }

    /// Use ImageIO's own PNG metadata writer for the EXIF TIFF block and
    /// uncompressed XMP packet, correcting the 1×1 template dimensions.
    private static func metadata(
        _ capture: ImageMetadata.Capture, preserveLocation: Bool, width: Int, height: Int
    ) throws -> (Data, Data) {
        let failed = ProcessorError.outputValidationFailed("无法写入 WebP 拍摄信息，请关闭“保留拍摄信息”后重试")
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let sample = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                     space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage(),
              let png = ImageOutputEncoder.pngTemplate(sample, capture: capture, preserveLocation: preserveLocation)
        else { throw failed }
        var pos = 8
        var exif = Data(), xmp = Data()
        let prefix = Data("XML:com.adobe.xmp\0\0\0\0\0".utf8)
        while pos <= png.count - 12 {
            let length = word(png, at: pos, littleEndian: false)
            guard length <= png.count - pos - 12 else { throw failed }
            let payload = png[(pos + 8)..<(pos + 8 + length)]
            let type = png[(pos + 4)..<(pos + 8)]
            if type.elementsEqual("eXIf".utf8) {
                exif = Data(payload)
                guard PhotoPNG.updateDimensions(&exif, width: width, height: height) else { throw failed }
            } else if type.elementsEqual("iTXt".utf8), payload.starts(with: prefix) {
                xmp = Data(payload.dropFirst(prefix.count))
            }
            pos += 12 + length
        }
        return (exif, xmp)
    }

    private static func word(_ data: Data, at offset: Int, littleEndian: Bool) -> Int {
        let n = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) }
        return Int(littleEndian ? UInt32(littleEndian: n) : UInt32(bigEndian: n))
    }

    private static func little(_ n: Int, count: Int = 4) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: n >> ($0 * 8)) })
    }

    private static func chunk(_ type: String, _ data: Data) -> Data {
        Data(type.utf8) + little(data.count) + data + (data.count % 2 == 0 ? Data() : Data([0]))
    }
}
