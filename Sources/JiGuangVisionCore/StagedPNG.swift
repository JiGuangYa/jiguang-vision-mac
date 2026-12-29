import Foundation
import zlib

/// ImageIO can return a thumbnail and .statusComplete even for a truncated
/// IDAT. Validate every compressed scanline before the structural audit, but
/// don't allocate another full-resolution canvas or unfilter the pixels here.
/// Unusual PNG layouts and other image formats keep the FFmpeg decoder.
enum StagedPNG {
    static func validate(_ url: URL, checkCancellation: () throws -> Void) throws -> Bool {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { return false }
        let corrupt = ProcessorError.outputValidationFailed("PNG 数据不完整或已损坏：\(url.lastPathComponent)")
        return try data.withUnsafeBytes { bytes in
            func word(_ offset: Int) -> UInt32 {
                UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            guard bytes.count >= 33, word(8) == 13, word(12) == 0x49484452 else { throw corrupt } // IHDR
            let width = Int(word(16)), height = Int(word(20))
            let depth = Int(bytes[24]), type = bytes[25]
            guard width > 0, height > 0, width <= Int32.max, height <= Int32.max else { throw corrupt }
            guard [8, 16].contains(depth), type == 2 || type == 6,
                  bytes[26] == 0, bytes[27] == 0, bytes[28] == 0 else { return false }
            let rowBytes = 1 + width * (type == 2 ? 3 : 4) * (depth / 8)
            let (expected, overflow) = rowBytes.multipliedReportingOverflow(by: height)
            guard !overflow else { throw corrupt }

            var stream = z_stream()
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
            defer { inflateEnd(&stream) }
            let capacity = 256 * 1_024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            let source = bytes.bindMemory(to: UInt8.self).baseAddress!
            var offset = 8, decoded = 0
            var finished = false
            while bytes.count - offset >= 12 {
                try checkCancellation()
                let size = Int(word(offset))
                guard size <= Int32.max, size <= bytes.count - offset - 12,
                      crc32(0, source + offset + 4, uInt(size + 4)) == word(offset + 8 + size) else { throw corrupt }
                switch word(offset + 4) {
                case 0x49444154: // IDAT
                    stream.next_in = UnsafeMutablePointer(mutating: source + offset + 8)
                    stream.avail_in = uInt(size)
                    while stream.avail_in > 0 {
                        try checkCancellation()
                        guard !finished else { throw corrupt }
                        stream.next_out = buffer
                        stream.avail_out = uInt(capacity)
                        let status = inflate(&stream, Z_NO_FLUSH)
                        guard status == Z_OK || status == Z_STREAM_END else { throw corrupt }
                        finished = status == Z_STREAM_END
                        let count = capacity - Int(stream.avail_out)
                        guard count <= expected - decoded else { throw corrupt }
                        let first = (rowBytes - decoded % rowBytes) % rowBytes
                        for filter in stride(from: first, to: count, by: rowBytes) where buffer[filter] > 4 {
                            throw corrupt
                        }
                        decoded += count
                    }
                case 0x49454E44: // IEND
                    guard size == 0, finished, decoded == expected, offset + 12 == bytes.count else { throw corrupt }
                    return true
                case 0x49484452:
                    guard offset == 8 else { throw corrupt }
                default:
                    // Unknown critical chunks require a general-purpose decoder.
                    if bytes[offset + 4] & 0x20 == 0 { return false }
                }
                offset += size + 12
            }
            throw corrupt
        }
    }
}
