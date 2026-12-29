import Darwin
import Foundation

/// ImageIO can report a complete image and a supported DNG decoder even
/// when the sensor strip is short, points into the preview or has the wrong
/// compression tag. Check the TIFF directory and byte ranges only. Core Image
/// remains responsible for camera support, decompression and development.
struct CameraRAWDNG {
    private struct Field {
        let type: Int
        let count: Int
        let slot: Int
    }
    private typealias Directory = [Int: Field]

    private let file: FileHandle
    private let length: Int
    private let littleEndian: Bool
    private let word: Int
    private let invalid: CameraRAW.Failure

    static func validate(_ url: URL) throws {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            let length = try file.seekToEnd()
            guard length <= Int.max, length >= 8 else { throw CameraRAW.Failure.unreadable(url) }
            try file.seek(toOffset: 0)
            guard let header = try file.read(upToCount: 16), header.count == 16 else {
                throw CameraRAW.Failure.unreadable(url)
            }
            let word: Int
            if header.starts(with: [73, 73, 42, 0]) || header.starts(with: [77, 77, 0, 42]) {
                word = 4
            } else if header.starts(with: [73, 73, 43, 0, 8, 0, 0, 0]) || header.starts(with: [77, 77, 0, 43, 0, 8, 0, 0]) {
                word = 8
            } else { throw CameraRAW.Failure.unreadable(url) }
            let dng = Self(file: file, length: Int(length), littleEndian: header[0] == 73, word: word, invalid: .unreadable(url))
            try dng.check(first: dng.integer(header, word, word))
        } catch is CancellationError { throw CancellationError() }
        catch let error as CameraRAW.Failure { throw error }
        catch { throw CameraRAW.Failure.unreadable(url) }
    }

    // Every caller bounds the field count before multiplication. Never map
    // the source, allocate its declared length or follow private maker data.
    private func read(_ offset: Int, _ size: Int) throws -> Data {
        guard offset >= word * 2, size > 0, offset <= length - size else { throw invalid }
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: size), data.count == size else { throw invalid }
        return data
    }

    private func integer(_ data: Data, _ start: Int, _ bytes: Int) -> Int {
        var result: UInt64 = 0
        for index in 0..<bytes {
            result = (result << 8) | UInt64(data[start + (littleEndian ? bytes - index - 1 : index)])
        }
        // Oversized BigTIFF offsets/counts will fail the bounds checks.
        return Int(clamping: result)
    }

    private func directory(at offset: Int) throws -> Directory {
        let prefix = word == 4 ? 2 : 8
        let entry = 4 + 2 * word
        let count = integer(try read(offset, prefix), 0, prefix)
        guard (1...4096).contains(count) else { throw invalid }
        let entries = try read(offset + prefix, entry * count + word)
        var fields = Directory()
        for index in stride(from: 0, to: count * entry, by: entry) {
            let tag = integer(entries, index, 2)
            fields[tag] = Field(type: integer(entries, index + 2, 2), count: integer(entries, index + 4, word),
                                slot: offset + prefix + index + 4 + word)
        }
        return fields
    }

    private func values(_ field: Field?, limit: Int = 1) throws -> [Int] {
        guard let field else { return [] }
        guard field.count > 0, field.count <= limit else { throw invalid }
        let bytes: Int
        switch field.type {
        case 1, 2, 7: bytes = 1  // BYTE, ASCII, UNDEFINED
        case 3: bytes = 2        // SHORT
        case 4, 13: bytes = 4    // LONG, IFD
        case 16, 18: bytes = 8   // LONG8, IFD8
        default: throw invalid
        }
        let count = field.count * bytes
        let offset = count <= word ? field.slot : integer(try read(field.slot, word), 0, word)
        let data = try read(offset, count)
        return stride(from: 0, to: count, by: bytes).map { integer(data, $0, bytes) }
    }

    private func check(first: Int) throws {
        let root = try directory(at: first)
        let version = try values(root[50706], limit: 4)
        let camera = try values(root[50708], limit: 4096)
        guard root[50706]?.type == 1, version.count == 4, version[0] == 1,
              root[50708]?.type == 2, camera.last == 0, camera.prefix(while: { $0 != 0 }).contains(where: { $0 > 32 }),
              (1...8).contains(try values(root[274]).first ?? 1) else { throw invalid }
        let subImages = try values(root[330], limit: 64)
        var chunks: [(start: Int, end: Int, sensor: Bool)] = []
        var found = false
        for offset in [first] + subImages {
            try Task.checkCancellation()
            let fields = try offset == first ? root : directory(at: offset)
            let photo = try values(fields[262]).first
            let subfile = try values(fields[254]).first ?? 0
            let sensor = (photo == 32803 || photo == 34892) && subfile == 0
            let tiled = fields[324] != nil
            let offsets = try values(fields[tiled ? 324 : 273] ?? fields[513], limit: 524_288 - chunks.count)
            let counts = try values(fields[tiled ? 325 : 279] ?? fields[514], limit: offsets.count)
            guard offsets.count == counts.count else { throw invalid }
            if sensor {
                try checkSensor(fields, mosaic: photo == 32803, tiled: tiled, offsets: offsets, counts: counts)
                found = true
            }
            for (start, size) in zip(offsets, counts) {
                guard start >= word * 2, size > 0, start <= length - size else { throw invalid }
                chunks.append((start, start + size, sensor))
            }
        }
        guard found else { throw invalid }
        // Two preview directories can share a JPEG. No sensor strip or tile
        // may overlap another chunk, including a perfectly decodable preview.
        var end = 0, sensorEnd = 0
        for chunk in chunks.sorted(by: { $0.start < $1.start }) {
            guard chunk.start >= (chunk.sensor ? end : sensorEnd) else { throw invalid }
            end = max(end, chunk.end)
            if chunk.sensor { sensorEnd = chunk.end }
        }
    }

    private func checkSensor(_ fields: Directory, mosaic: Bool, tiled: Bool, offsets: [Int], counts: [Int]) throws {
        guard let width = try values(fields[256]).first, let height = try values(fields[257]).first,
              width > 0, height > 0, !offsets.isEmpty else { throw invalid }
        // Storage includes a small optical-black border beyond the active crop.
        guard max(width, height) <= 65_536, width * height <= 128_000_000 else { throw CameraRAW.Failure.tooLarge }
        if mosaic {
            let cells = try values(fields[33421], limit: 2)
            let pattern = try values(fields[33422], limit: 4096)
            guard cells.count == 2, cells.allSatisfy({ (1...64).contains($0) }),
                  cells[0] * cells[1] == pattern.count, Set(pattern).count >= 2 else { throw invalid }
        }
        let samples = try values(fields[277]).first ?? 1
        let bits = try values(fields[258], limit: 16)
        guard (1...16).contains(samples), bits.count == samples, bits.allSatisfy({ (8...32).contains($0) }) else {
            throw invalid
        }
        let columns = tiled ? try values(fields[322]).first ?? 0 : width
        let rows = tiled ? try values(fields[323]).first ?? 0 : min(height, try values(fields[278]).first ?? height)
        guard (1...65_536).contains(columns), (1...65_536).contains(rows) else { throw invalid }
        let across = (width + columns - 1) / columns
        let perPlane = across * ((height + rows - 1) / rows)
        let planar = try values(fields[284]).first == 2
        guard counts.count == perPlane * (planar ? samples : 1) else { throw invalid }
        let compression = try values(fields[259]).first ?? 1
        let interleavedBits = bits.reduce(0, +)
        for index in counts.indices {
            if index.isMultiple(of: 64) { try Task.checkCancellation() }
            if compression == 1 {
                let depth = planar ? bits[index / perPlane] : interleavedBits
                let lines = tiled ? rows : min(rows, height - (index % perPlane) * rows)
                guard counts[index] >= ((columns * depth + 7) / 8) * lines else { throw invalid }
            } else if compression == 7 || compression == 34892 {
                var marker: UInt16 = 0
                guard counts[index] >= 4, offsets[index] >= 8, offsets[index] <= length - counts[index],
                      pread(file.fileDescriptor, &marker, 2, off_t(offsets[index])) == 2,
                      marker.bigEndian == 0xffd8 else { throw invalid }
            }
        }
    }
}
