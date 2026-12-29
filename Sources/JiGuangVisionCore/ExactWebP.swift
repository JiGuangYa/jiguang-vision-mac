import Foundation

/// FFmpeg's libwebp wrapper does not expose WebPConfig.exact. Its VP8L
/// encoder replaces RGB under alpha zero, even with lossless=1. Only for
/// those frames, write a single standard VP8L prefix group with a left
/// predictor. The other WebP paths still use the bundled codec.
/// https://developers.google.com/speed/webp/docs/webp_lossless_bitstream_specification
enum ExactWebP {
    static func writeIfNeeded(
        _ png: URL, to output: URL, width: Int, height: Int, check: () throws -> Void
    ) throws -> Bool {
        try check()
        let frame = try autoreleasepool { try CoreMLUpscaleImage.decode(png, scale: 1) }
        guard frame.width == width, frame.height == height,
              (1...ImageCompression.webPMaximumDimension).contains(width),
              (1...ImageCompression.webPMaximumDimension).contains(height),
              frame.rgba.count == width * height * 4 else {
            throw ProcessorError.outputValidationFailed("WebP 无损编码的像素尺寸不符")
        }
        return try frame.rgba.withUnsafeBytes { raw in
            let pixels = raw.bindMemory(to: UInt8.self)
            for start in stride(from: 0, to: pixels.count, by: 1 << 20) {
                try check()
                for i in stride(from: start + 3, to: min(pixels.count, start + (1 << 20)), by: 4)
                where pixels[i] == 0 {
                    try write(pixels, to: output, width: width, height: height, check: check)
                    return true
                }
            }
            return false
        }
    }

    private struct Bits {
        var bytes = [UInt8]()
        var buffer: UInt64 = 0
        var count = 0

        mutating func append(_ value: Int, _ length: Int) {
            buffer |= UInt64(value) << count
            count += length
            while count >= 8 {
                bytes.append(UInt8(truncatingIfNeeded: buffer))
                buffer >>= 8
                count -= 8
            }
        }
    }

    private struct Code {
        let bits: Int
        let length: Int

        // The stream packs low bits first, canonical prefix codes high bits first.
        init(_ value: Int, length: Int) {
            var reverse = 0
            for bit in 0..<length { reverse = reverse * 2 + ((value >> bit) & 1) }
            self.bits = reverse
            self.length = length
        }
    }

    /// Give small signed prediction errors the shortest codes. Each
    /// distribution defines a complete binary tree over the 256 residuals.
    private static func codes(_ stream: inout Bits, green: Bool = false, alpha: Bool = false) -> [Code] {
        let lengths = (0..<256).map { value -> Int in
            if alpha { return value == 0 ? 1 : value == 1 ? 8 : 9 }
            let distance = min(value, 255 - value)
            if green { return distance < 16 ? 6 : distance < 48 ? 8 : distance < 96 ? 9 : 10 }
            return distance < 8 ? 5 : distance < 24 ? 7 : distance < 48 ? 9 : 10
        }
        // Use four-bit codes for lengths 0...15, no repeat symbols.
        stream.append(0, 1)
        stream.append(15, 4)
        for i in 0..<19 { stream.append(i == 0 || i == 1 || i == 8 ? 0 : 4, 3) }
        stream.append(0, 1)
        var counts = [Int](repeating: 0, count: 16)
        for length in lengths {
            stream.append(Code(length, length: 4).bits, 4)
            counts[length] += 1
        }
        if green { for _ in 0..<24 { stream.append(0, 4) } } // Unused LZ77 lengths.
        var next = [Int](repeating: 0, count: 16)
        for i in 1..<next.count { next[i] = 2 * (next[i - 1] + counts[i - 1]) }
        return lengths.map { length in
            defer { next[length] += 1 }
            return Code(next[length], length: length)
        }
    }

    private static func write(
        _ pixels: UnsafeBufferPointer<UInt8>, to output: URL, width: Int, height: Int, check: () throws -> Void
    ) throws {
        var stream = Bits()
        stream.bytes.reserveCapacity(1 << 20)
        stream.append(0x2f, 8)
        stream.append(width - 1, 14)
        stream.append(height - 1, 14)
        stream.append(1, 4) // Alpha present, version zero.
        stream.append(5, 3) // Subtract green.
        stream.append(1, 3) // Predictor transform.
        stream.append(7, 3)
        stream.append(0, 1) // No color cache in the predictor image.
        stream.append(9, 4) // Single green symbol 1 (left).
        for _ in 0..<4 { stream.append(1, 4) } // All other symbols zero.
        stream.append(0, 3) // End transforms, no color cache, one prefix group.
        let green = codes(&stream, green: true), red = codes(&stream), blue = codes(&stream)
        let alpha = codes(&stream, alpha: true)
        stream.append(1, 4) // Unused distance tree.

        try Data("RIFF\0\0\0\0WEBPVP8L\0\0\0\0".utf8).write(to: output, options: .withoutOverwriting)
        let file = try FileHandle(forWritingTo: output)
        defer { try? file.close() }
        try file.seekToEnd()
        for y in 0..<height {
            try check()
            for x in 0..<width {
                let pos = (y * width + x) * 4
                // The first pixel predicts opaque black, the leftmost
                // column the pixel above, all other pixels their left neighbor.
                let previous = pos - (x == 0 ? width * 4 : 4)
                let dg = pixels[pos + 1] &- (pos == 0 ? 0 : pixels[previous + 1])
                let dr = pixels[pos] &- (pos == 0 ? 0 : pixels[previous]) &- dg
                let db = pixels[pos + 2] &- (pos == 0 ? 0 : pixels[previous + 2]) &- dg
                let da = pixels[pos + 3] &- (pos == 0 ? 255 : pixels[previous + 3])
                let g = green[Int(dg)], r = red[Int(dr)], b = blue[Int(db)], a = alpha[Int(da)]
                stream.append(g.bits, g.length)
                stream.append(r.bits, r.length)
                stream.append(b.bits, b.length)
                stream.append(a.bits, a.length)
            }
            if stream.bytes.count >= 1 << 20 {
                try file.write(contentsOf: stream.bytes)
                stream.bytes.removeAll(keepingCapacity: true)
            }
        }
        if stream.count > 0 { stream.append(0, 8 - stream.count) }
        try file.write(contentsOf: stream.bytes)
        let length = try file.offset() - 20
        if !length.isMultiple(of: 2) { try file.write(contentsOf: Data([0])) }
        let size = try file.offset() - 8
        for (offset, value) in [(4, size), (16, length)] {
            try file.seek(toOffset: UInt64(offset))
            try file.write(contentsOf: withUnsafeBytes(of: UInt32(value).littleEndian) { Data($0) })
        }
        try file.close()
    }
}
