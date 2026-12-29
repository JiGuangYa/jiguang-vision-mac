import Foundation
import os
import zlib

/// ImageIO can return a thumbnail and .statusComplete even for a truncated
/// IDAT. Validate every compressed scanline before the structural audit.
/// For the direct writer also reconstruct every SUB row and compare it
/// byte-for-byte with the audited RGB, using only a small row buffer.
/// Unusual PNG layouts and other image formats keep the FFmpeg decoder.
enum StagedPNG {
    static func validate(
        _ url: URL, matching frame: CoreMLUpscaleImage? = nil, checkCancellation: () throws -> Void
    ) throws -> Bool {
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
            if let frame {
                guard depth == 8, type == 2, frame.width == width, frame.height == height,
                      width <= 65535, height <= 65535, frame.rgba.count == width * height * 4 else { throw corrupt }
            }

            var stream = z_stream()
            guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return false }
            defer { inflateEnd(&stream) }
            let capacity = frame == nil ? 256 * 1_024 : 2 * 1_024 * 1_024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
            defer { buffer.deallocate() }
            let source = bytes.bindMemory(to: UInt8.self).baseAddress!
            var offset = 8, decoded = 0, partial = 0
            var finished = false, sawData = false, endedData = false
            while bytes.count - offset >= 12 {
                try checkCancellation()
                let size = Int(word(offset))
                guard size <= Int32.max, size <= bytes.count - offset - 12,
                      crc32(0, source + offset + 4, uInt(size + 4)) == word(offset + 8 + size) else { throw corrupt }
                let type = word(offset + 4)
                if sawData && type != 0x49444154 { endedData = true }
                switch type {
                case 0x49444154: // IDAT
                    guard !endedData else { throw corrupt }
                    sawData = true
                    stream.next_in = UnsafeMutablePointer(mutating: source + offset + 8)
                    stream.avail_in = uInt(size)
                    while stream.avail_in > 0 {
                        try checkCancellation()
                        guard !finished else { throw corrupt }
                        stream.next_out = buffer + partial
                        stream.avail_out = uInt(capacity - partial)
                        let status = inflate(&stream, Z_NO_FLUSH)
                        guard status == Z_OK || status == Z_STREAM_END else { throw corrupt }
                        finished = status == Z_STREAM_END
                        let count = capacity - partial - Int(stream.avail_out)
                        guard count <= expected - decoded else { throw corrupt }
                        if let frame {
                            let rows = (count + partial) / rowBytes
                            if rows > 0 {
                                // concurrentPerform joins all readers before the
                                // next inflate can reuse the borrowed storage.
                                let band = Data(bytesNoCopy: buffer, count: rows * rowBytes, deallocator: .none)
                                guard matches(band, frame: frame, first: decoded / rowBytes, rows: rows)
                                else { throw corrupt }
                            }
                            partial += count - rows * rowBytes
                            if partial > 0 && rows > 0 { memmove(buffer, buffer + rows * rowBytes, partial) }
                        } else {
                            let first = (rowBytes - decoded % rowBytes) % rowBytes
                            for filter in stride(from: first, to: count, by: rowBytes) where buffer[filter] > 4 {
                                throw corrupt
                            }
                        }
                        decoded += count
                    }
                case 0x49454E44: // IEND
                    guard size == 0, finished, decoded == expected, partial == 0, offset + 12 == bytes.count else { throw corrupt }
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

    private static func matches(_ band: Data, frame: CoreMLUpscaleImage, first: Int, rows: Int) -> Bool {
        let width = frame.width
        let workers = QueueExecutionPolicy.current.concurrency(min(rows, 4, ProcessInfo.processInfo.activeProcessorCount / 2))
        QueueExecutionPolicy.observe?(.verify, workers)
        let failed = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
            let ok = frame.rgba.withUnsafeBytes { pixels in
                band.withUnsafeBytes { bytes in
                    let rgb = bytes.bindMemory(to: UInt8.self).baseAddress!
                    let reference = pixels.bindMemory(to: UInt8.self).baseAddress!
                    for row in (worker * rows / workers)..<((worker + 1) * rows / workers) {
                        let line = rgb + row * (width * 3 + 1)
                        let source = reference + (first + row) * width * 4
                        guard line[0] == 1 else { return false }
                        var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0
                        for x in 0..<width {
                            r &+= line[3 * x + 1]
                            g &+= line[3 * x + 2]
                            b &+= line[3 * x + 3]
                            guard r == source[4 * x], g == source[4 * x + 1], b == source[4 * x + 2] else { return false }
                        }
                    }
                    return true
                }
            }
            if !ok { failed.withLock { $0 = true } }
        }
        return !failed.withLock { $0 }
    }
}
