import CoreGraphics
import Foundation
import ImageIO

/// A real single-plane Bayer negative. The deliberately unrelated JPEG in
/// IFD0 must never supply the pixels or dimensions of the camera image.
enum CameraRAWFixture {
    private struct Field {
        let tag: Int
        let type: Int
        let value: Data

        init(_ tag: Int, _ type: Int, _ values: [Int]) {
            self.tag = tag
            self.type = type
            var bytes = Data()
            for v in values {
                switch type {
                case 1, 2, 7: bytes.append(UInt8(v))
                case 3: bytes.appendLE(UInt16(v))
                default: bytes.appendLE(UInt32(truncatingIfNeeded: v))
                }
            }
            value = bytes
        }

        init(_ tag: Int, _ text: String) {
            self.init(tag, 2, text.utf8.map(Int.init) + [0])
        }

        var count: Int {
            switch type {
            case 1, 2, 7: value.count
            case 3: value.count / 2
            case 4: value.count / 4
            default: value.count / 8
            }
        }
    }

    private static func jpeg() throws -> Data {
        let bytes = NSMutableData()
        guard let canvas = CGContext(data: nil, width: 96, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let output = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        canvas.setFillColor(red: 1, green: 0, blue: 1, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 96, height: 64))
        guard let image = canvas.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }

    static func write(_ url: URL, orientation: Int = 6, width: Int = 384, height: Int = 256) throws {
        var data = Data([0x49, 0x49, 42, 0, 8, 0, 0, 0])
        func directory(_ fields: [Field]) -> [Int: Int] {
            var slots = [Int: Int]()
            data.appendLE(UInt16(fields.count))
            let base = data.count + fields.count * 12 + 4
            var payload = Data()
            for field in fields.sorted(by: { $0.tag < $1.tag }) {
                data.appendLE(UInt16(field.tag))
                data.appendLE(UInt16(field.type))
                data.appendLE(UInt32(field.count))
                slots[field.tag] = data.count
                if field.value.count <= 4 {
                    data.append(field.value)
                    data.append(Data(count: 4 - field.value.count))
                } else {
                    data.appendLE(UInt32(base + payload.count))
                    payload.append(field.value)
                    if !payload.count.isMultiple(of: 2) { payload.append(0) }
                }
            }
            data.appendLE(UInt32(0))
            data.append(payload)
            return slots
        }
        func point(_ field: Int) {
            let offset = UInt32(data.count).littleEndian
            withUnsafeBytes(of: offset) { data.replaceSubrange(field..<(field + 4), with: $0) }
        }
        let preview = try jpeg()
        let first = directory([
            Field(254, 4, [1]), Field(256, 4, [96]), Field(257, 4, [64]), Field(258, 3, [8, 8, 8]),
            Field(259, 3, [7]), Field(262, 3, [6]), Field(271, "JGV"), Field(272, "Test Camera"),
            Field(273, 4, [0]), Field(274, 3, [orientation]), Field(277, 3, [3]), Field(278, 4, [64]),
            Field(279, 4, [preview.count]), Field(284, 3, [1]), Field(330, 4, [0]),
            Field(34665, 4, [0]), Field(34853, 4, [0]), Field(50706, 1, [1, 4, 0, 0]),
            Field(50707, 1, [1, 1, 0, 0]), Field(50708, "JGV Test Camera"),
            Field(50721, 10, [8000, 10000, -2000, 10000, -500, 10000, -3000, 10000, 12000, 10000,
                              1000, 10000, -500, 10000, 1000, 10000, 8500, 10000]),
            Field(50728, 5, [1, 1, 1, 1, 1, 1]), Field(50778, 3, [21])
        ])
        point(first[34665]!)
        _ = directory([
            Field(33434, 5, [1, 125]), Field(33437, 5, [28, 10]), Field(34855, 3, [400]),
            Field(36864, 7, [48, 50, 51, 50]), Field(36867, "2025:01:02 03:04:05"),
            Field(37386, 5, [35, 1]), Field(42036, "JGV Prime 35mm")
        ])
        point(first[34853]!)
        _ = directory([
            Field(0, 1, [2, 3, 0, 0]), Field(1, "N"), Field(2, 5, [31, 1, 12, 1, 0, 1]),
            Field(3, "E"), Field(4, 5, [121, 1, 24, 1, 0, 1])
        ])
        point(first[330]!)
        let w = width + 16, h = height + 16
        let raw = directory([
            Field(254, 4, [0]), Field(256, 4, [w]), Field(257, 4, [h]), Field(258, 3, [16]),
            Field(259, 3, [1]), Field(262, 3, [32803]), Field(273, 4, [0]), Field(277, 3, [1]),
            Field(278, 4, [h]), Field(279, 4, [w * h * 2]), Field(284, 3, [1]),
            Field(33421, 3, [2, 2]), Field(33422, 1, [0, 1, 1, 2]),
            Field(50710, 1, [0, 1, 2]), Field(50711, 3, [1]), Field(50714, 3, [128]),
            Field(50717, 4, [16383]), Field(50719, 4, [8, 8]), Field(50720, 4, [width, height])
        ])
        point(first[273]!)
        data.append(preview)
        if !data.count.isMultiple(of: 2) { data.append(0) }
        point(raw[273]!)
        var samples = [UInt16](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let level = 1024 + x * 8500 / w + y * 3000 / h
                let contrast = ((x / 40 + y / 36) % 2 == 0) ? 320 : 0
                let tint = ((x & 1) + (y & 1) - 1) * (y < h / 2 ? -500 : 500)
                samples[y * w + x] = UInt16(level + contrast + tint).littleEndian
            }
        }
        samples.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url)
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
