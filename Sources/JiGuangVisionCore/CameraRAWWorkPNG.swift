import CoreGraphics
import Foundation
import ImageIO
import zlib

/// Private, upright, opaque RGB16 interchange only. ImageIO's PNG destination
/// on macOS can buffer the whole stream before the first consumer callback.
/// Emit a single zlib stream in bounded bands so a large RAW job can stop
/// between writes without changing the final output codecs.
enum CameraRAWWorkPNG {
    private static let failed = ProcessorError.outputValidationFailed("无法写入相机 RAW 工作图，请检查磁盘空间后重试。")

    static func write(_ image: CGImage, to url: URL, check: () throws -> Void) throws {
        let width = image.width, height = image.height
        guard image.bitsPerComponent == 16, image.alphaInfo == .noneSkipLast,
              (1...32_768).contains(width), (1...32_768).contains(height),
              let space = image.colorSpace, space.model == .rgb, let profile = space.copyICCData() as Data?,
              !profile.isEmpty, profile.count <= 4 << 20 else { throw failed }
        try check()
        try Data().write(to: url, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: url)
        var complete = false
        defer { if !complete { try? file.close() } }
        try file.write(contentsOf: Data([137, 80, 78, 71, 13, 10, 26, 10]))
        var header = word(UInt32(width)) + word(UInt32(height))
        header.append(contentsOf: [16, 2, 0, 0, 0])
        try chunk(0x49484452, header, to: file) // IHDR
        var icc = Data("RGB\0\0".utf8)
        var length = compressBound(uLong(profile.count))
        var payload = Data(count: Int(length))
        let status = payload.withUnsafeMutableBytes { output in
            profile.withUnsafeBytes { input in
                compress2(output.bindMemory(to: UInt8.self).baseAddress, &length,
                          input.bindMemory(to: UInt8.self).baseAddress, uLong(input.count), Z_BEST_SPEED)
            }
        }
        guard status == Z_OK else { throw failed }
        icc.append(payload.prefix(Int(length)))
        try chunk(0x69434350, icc, to: file) // iCCP

        var stream = z_stream()
        guard deflateInit_(&stream, Z_BEST_SPEED, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw failed
        }
        defer { deflateEnd(&stream) }
        let bandHeight = max(1, (2 << 20) / (width * 8))
        for y in stride(from: 0, to: height, by: bandHeight) {
            try check()
            try autoreleasepool {
                let rows = min(bandHeight, height - y)
                let raw = try band(image, space: space, y: y, rows: rows)
                try check()
                let last = y + rows == height
                var bytes = Data(count: Int(deflateBound(&stream, uLong(raw.count))) + 32)
                let size = try raw.withUnsafeBytes { input in
                    try bytes.withUnsafeMutableBytes { output in
                        stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                        stream.avail_in = uInt(input.count)
                        stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_out = uInt(output.count)
                        guard deflate(&stream, last ? Z_FINISH : Z_SYNC_FLUSH) == (last ? Z_STREAM_END : Z_OK),
                              stream.avail_in == 0, stream.avail_out > 0 else { throw failed }
                        return output.count - Int(stream.avail_out)
                    }
                }
                bytes.count = size
                try chunk(0x49444154, bytes, to: file) // IDAT
            }
        }
        try check()
        try chunk(0x49454e44, Data(), to: file) // IEND
        try file.close()
        complete = true
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { throw failed }
    }

    private static func band(_ image: CGImage, space: CGColorSpace, y: Int, rows: Int) throws -> Data {
        let width = image.width
        guard let crop = image.cropping(to: CGRect(x: 0, y: y, width: width, height: rows)),
              let context = CGContext(data: nil, width: width, height: rows, bitsPerComponent: 16, bytesPerRow: width * 8,
                                      space: space, bitmapInfo: CGBitmapInfo.byteOrder16Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue),
              let storage = context.data else { throw failed }
        context.interpolationQuality = .none
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: rows))
        var bytes = Data(count: (width * 6 + 1) * rows)
        withExtendedLifetime(context) {
            bytes.withUnsafeMutableBytes { raw in
                for row in 0..<rows {
                    let input = storage.assumingMemoryBound(to: UInt8.self) + row * context.bytesPerRow
                    let target = raw.bindMemory(to: UInt8.self).baseAddress! + row * (width * 6 + 1)
                    target[0] = 1 // PNG SUB, byte-wise on big-endian RGB samples.
                    for i in 0..<6 { target[i + 1] = input[i] }
                    for x in 1..<width {
                        for i in 0..<6 {
                            let source = 8 * x + i
                            target[1 + x * 6 + i] = input[source] &- input[source - 8]
                        }
                    }
                }
            }
        }
        return bytes
    }

    private static func word(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    private static func chunk(_ type: UInt32, _ payload: Data, to file: FileHandle) throws {
        var bytes = word(UInt32(payload.count)) + word(type) + payload
        let crc = bytes.withUnsafeBytes { raw in
            crc32(0, raw.bindMemory(to: UInt8.self).baseAddress! + 4, uInt(raw.count - 4))
        }
        bytes.append(word(UInt32(crc)))
        try file.write(contentsOf: bytes)
    }
}
