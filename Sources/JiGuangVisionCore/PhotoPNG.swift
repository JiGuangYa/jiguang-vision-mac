import CoreGraphics
import Foundation
import zlib
import os

/// Lossless, bounded parallel PNG for large opaque RGB8 camera outputs.
/// Each group of rows starts on a byte boundary with an empty dictionary.
/// A single zlib wrapper and combined Adler checksum cover the whole image.
package enum PhotoPNG {
    private static let failed = ProcessorError.outputValidationFailed("无法完成无损 PNG 压缩")
    private static let signature = Data([137, 80, 78, 71, 13, 10, 26, 10])
    private struct Band: Sendable {
        var bytes: Data
        let checksum: uLong
        let count: Int
    }

    static func writeIfSupported(
        _ frame: CoreMLUpscaleImage, image: CGImage, to output: URL, features: ImageMetadata.Input,
        preserveLocation: Bool, check: @escaping @Sendable () throws -> Void
    ) throws -> Bool {
        try check()
        guard !frame.hasAlpha, frame.rgba.count >= 16 * 1024 * 1024,
              (1...65535).contains(frame.width), (1...65535).contains(frame.height),
              frame.rgba.count == frame.width * frame.height * 4,
              image.width == frame.width, image.height == frame.height,
              let metadata = header(image, features: features, preserveLocation: preserveLocation)
        else { return false }
        try check()
        try metadata.write(to: output, options: .withoutOverwriting)
        var complete = false
        defer { if !complete { try? FileManager.default.removeItem(at: output) } }
        let file = try FileHandle(forWritingTo: output)
        defer { if !complete { try? file.close() } }
        try file.seekToEnd()
        let rows = max(1, (2 * 1024 * 1024) / (frame.width * 3 + 1))
        let bands = (frame.height + rows - 1) / rows
        let workers = QueueExecutionPolicy.current.concurrency(min(6, ProcessInfo.processInfo.activeProcessorCount / 2))
        var checksum: uLong = 1
        try file.write(contentsOf: chunk(0x49444154, Data([0x78, 0x01])))
        for first in stride(from: 0, to: bands, by: workers) {
            try check()
            let count = min(workers, bands - first)
            QueueExecutionPolicy.observe?(.compress, count)
            let results = (0..<count).map { _ in OSAllocatedUnfairLock<Result<Band, Error>?>(initialState: nil) }
            DispatchQueue.concurrentPerform(iterations: count) { offset in
                let index = first + offset
                let result = Result {
                    try encode(frame, from: index * rows, to: min(frame.height, (index + 1) * rows),
                               last: index + 1 == bands)
                }
                results[offset].withLock { $0 = result }
            }
            for result in results {
                try check()
                guard let value = result.withLock({ $0 }) else { throw failed }
                let band = try value.get()
                checksum = adler32_combine(checksum, band.checksum, numericCast(band.count))
                try file.write(contentsOf: chunk(0x49444154, band.bytes))
            }
        }
        try file.write(contentsOf: chunk(0x49444154, word(UInt32(checksum))))
        try file.write(contentsOf: chunk(0x49454e44, Data()))
        try file.close()
        complete = true
        return true
    }

    private static func encode(_ frame: CoreMLUpscaleImage, from first: Int, to end: Int, last: Bool) throws -> Band {
        let stride = frame.width * 3 + 1
        var raw = Data(count: (end - first) * stride)
        raw.withUnsafeMutableBytes { destination in
            frame.rgba.withUnsafeBytes { source in
                let input = source.bindMemory(to: UInt8.self).baseAddress!
                let output = destination.bindMemory(to: UInt8.self).baseAddress!
                for y in first..<end {
                    let src = input + y * frame.width * 4
                    let dst = output + (y - first) * stride
                    dst[0] = 1 // SUB predictor, exactly reversible including wraparound.
                    dst[1] = src[0]
                    dst[2] = src[1]
                    dst[3] = src[2]
                    for x in 1..<frame.width {
                        let i = x * 4, j = x * 3
                        dst[j + 1] = src[i] &- src[i - 4]
                        dst[j + 2] = src[i + 1] &- src[i - 3]
                        dst[j + 3] = src[i + 2] &- src[i - 2]
                    }
                }
            }
        }
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_BEST_SPEED, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw failed }
        defer { deflateEnd(&stream) }
        var compressed = Data(count: Int(deflateBound(&stream, uLong(raw.count))) + 32)
        let checksum = try raw.withUnsafeBytes { source in
            try compressed.withUnsafeMutableBytes { destination in
                let ptr = source.bindMemory(to: UInt8.self).baseAddress!
                stream.next_in = UnsafeMutablePointer(mutating: ptr)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress!
                stream.avail_out = uInt(destination.count)
                let status = deflate(&stream, last ? Z_FINISH : Z_SYNC_FLUSH)
                guard status == (last ? Z_STREAM_END : Z_OK), stream.avail_in == 0, stream.avail_out > 0
                else { throw failed }
                return adler32(1, ptr, uInt(source.count))
            }
        }
        compressed.count = Int(stream.total_out)
        return Band(bytes: compressed, checksum: checksum, count: raw.count)
    }

    private static func word(_ n: UInt32) -> Data {
        withUnsafeBytes(of: n.bigEndian) { Data($0) }
    }

    private static func chunk(_ type: UInt32, _ body: Data) -> Data {
        var bytes = word(UInt32(body.count))
        bytes.append(word(type))
        bytes.append(body)
        let crc = bytes.withUnsafeBytes {
            crc32(0, $0.bindMemory(to: UInt8.self).baseAddress! + 4, uInt(body.count + 4))
        }
        bytes.append(word(UInt32(crc)))
        return bytes
    }

    /// ImageIO remains the only metadata writer (including privacy filtering,
    /// IPTC, XMP and ICC). Ask it for a tiny RGB template, discard its raster,
    /// then reconcile IHDR and the writer's own EXIF dimension tags. Unknown
    /// layouts fall back to normal ImageIO encoding without touching output.
    private static func header(
        _ image: CGImage, features: ImageMetadata.Input, preserveLocation: Bool
    ) -> Data? {
        guard let sample = image.cropping(to: CGRect(x: 0, y: 0, width: 1, height: 1)),
              let data = ImageOutputEncoder.pngTemplate(sample, capture: features.capture, preserveLocation: preserveLocation),
              data.starts(with: signature) else { return nil }
        var metadata = signature
        var pos = signature.count
        var sawImage = false, sawEXIF = false
        while pos <= data.count - 12 {
            let (size, type) = data.withUnsafeBytes { bytes in
                (Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: pos, as: UInt32.self))),
                 UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: pos + 4, as: UInt32.self)))
            }
            guard size <= data.count - pos - 12, pos != 8 || type == 0x49484452,
                  data.withUnsafeBytes({ bytes in
                      crc32(0, bytes.bindMemory(to: UInt8.self).baseAddress! + pos + 4, uInt(size + 4)) ==
                          UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: pos + 8 + size, as: UInt32.self))
                  }) else { return nil }
            var payload = data.subdata(in: (pos + 8)..<(pos + size + 8))
            switch type {
            case 0x49484452: // IHDR
                guard pos == 8, size == 13, payload.suffix(5) == Data([8, 2, 0, 0, 0]) else { return nil }
                payload.replaceSubrange(0..<8, with: word(UInt32(image.width)) + word(UInt32(image.height)))
            case 0x65584966: // eXIf
                guard !sawEXIF, updateDimensions(&payload, width: image.width, height: image.height) else { return nil }
                sawEXIF = true
            case 0x49444154: // IDAT
                sawImage = true
                pos += size + 12
                continue
            case 0x49454e44: return sawImage && size == 0 && pos + 12 == data.count ? metadata : nil
            default:
                guard data[pos + 4] & 0x20 != 0 else { return nil }
            }
            metadata.append(chunk(type, payload))
            pos += size + 12
        }
        return nil
    }

    /// Only single SHORT/LONG values stored inline in IFD0 and ExifIFD may
    /// change. Preserve all offsets and the endian order emitted by ImageIO.
    package static func updateDimensions(_ data: inout Data, width: Int, height: Int) -> Bool {
        guard data.startIndex == 0, data.count >= 8, (1...65535).contains(width), (1...65535).contains(height)
        else { return false }
        let little = data[0] == 0x49
        guard (little || data[0] == 0x4d), data[0] == data[1] else { return false }
        func number(_ pos: Int, _ bytes: Int) -> Int {
            var n = 0
            for i in 0..<bytes {
                n |= Int(data[pos + i]) << (8 * (little ? i : bytes - 1 - i))
            }
            return n
        }
        guard number(2, 2) == 42 else { return false }
        var offset = number(4, 4)
        for level in 0..<2 {
            guard offset >= 8, offset <= data.count - 6 else { return false }
            let count = number(offset, 2)
            guard count <= (data.count - offset - 6) / 12 else { return false }
            let next = offset + 2 + 12 * count
            guard number(next, 4) == 0 else { return false }
            var subdirectory = 0
            for index in 0..<count {
                let entry = offset + 2 + 12 * index
                let tag = number(entry, 2)
                if tag == 0x8769 {
                    guard level == 0, subdirectory == 0, number(entry + 2, 2) == 4, number(entry + 4, 4) == 1
                    else { return false }
                    subdirectory = number(entry + 8, 4)
                    guard subdirectory >= next + 4 else { return false }
                }
                guard [0x100, 0x101, 0xa002, 0xa003].contains(tag) else { continue }
                let kind = number(entry + 2, 2)
                guard (kind == 3 || kind == 4), number(entry + 4, 4) == 1 else { return false }
                let length = kind == 3 ? 2 : 4
                let value = (tag == 0x100 || tag == 0xa002) ? width : height
                for i in 0..<length {
                    data[entry + 8 + i] = UInt8(truncatingIfNeeded: value >> (8 * (little ? i : length - 1 - i)))
                }
            }
            if subdirectory == 0 { return true }
            offset = subdirectory
        }
        return false
    }
}
