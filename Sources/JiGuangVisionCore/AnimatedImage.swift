import Foundation
import zlib

/// What the container of an animated GIF, APNG or WebP says about its frames.
/// Only the block structure is read, so telling an animation from a still
/// picture costs no decoding.
public struct AnimatedImage: Equatable, Sendable {
    public enum Format: String, Codable, CaseIterable, Identifiable, Sendable {
        case gif, apng, webp

        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .gif: "GIF"
            case .apng: "APNG"
            case .webp: "动态 WebP"
            }
        }
        public var fileExtension: String { self == .apng ? "png" : rawValue }
    }

    /// The time a frame is shown, in the units its file counts in.
    public struct Delay: Equatable, Sendable {
        public let value: Int
        public let unitsPerSecond: Int

        public init(_ value: Int, per unitsPerSecond: Int) {
            self.value = value
            self.unitsPerSecond = unitsPerSecond
        }

        /// Viewers show frames of 10 ms and less for 100 ms.
        public var shownSeconds: Double {
            let seconds = Double(value) / Double(unitsPerSecond)
            return seconds <= 0.01 ? 0.1 : seconds
        }
    }

    public let format: Format
    public let width: Int
    public let height: Int
    public let delays: [Delay]
    /// How often the animation runs; zero is endless.
    public let plays: Int
    /// An APNG may carry a picture for older viewers that is not a frame.
    public let hasCoverPicture: Bool
    /// Where the file stores each delay.
    let delayOffsets: [Int]
    /// Where an APNG stores the number of plays.
    var playsOffset: Int?

    public var frameCount: Int { delays.count }
}

// MARK: - Reading

extension AnimatedImage {
    public static let fileExtensions: Set<String> = ["gif", "png", "apng", "webp"]

    /// The animation in this file, or nil for a still picture and for anything
    /// else. An animation that is cut off throws.
    public static func read(_ url: URL) throws -> AnimatedImage? {
        guard fileExtensions.contains(url.pathExtension.lowercased()),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        do {
            return try read(data)
        } catch is Truncated {
            throw ProcessorError.invalidMedia("动图文件 \(url.lastPathComponent) 损坏或不完整")
        }
    }

    /// Whether this input belongs to the animation pipeline, which also
    /// reports the damaged ones.
    static func isAnimation(_ url: URL) -> Bool {
        do { return try read(url) != nil } catch { return true }
    }

    package static func read(_ data: Data) throws -> AnimatedImage? {
        let bytes = Bytes(data: data)
        guard data.count >= 16 else { return nil }
        if try bytes.text(0, 4) == "GIF8" { return try readGIF(bytes) }
        if data.starts(with: pngSignature) { return try readPNG(bytes) }
        if try bytes.text(0, 4) == "RIFF", try bytes.text(8, 4) == "WEBP" { return try readWebP(bytes) }
        return nil
    }

    private static func readGIF(_ bytes: Bytes) throws -> AnimatedImage? {
        func colorTableSize(_ flags: Int) -> Int { flags & 0x80 == 0 ? 0 : 3 << ((flags & 7) + 1) }
        func endOfBlocks(from start: Int) throws -> Int {
            var at = start
            while case let size = try bytes.byte(at), size > 0 { at += size + 1 }
            return at + 1
        }
        var at = 13 + colorTableSize(try bytes.byte(10))
        var delays: [Delay] = [], offsets: [Int] = [], repeats: Int?
        var control: (delay: Int, offset: Int) = (0, 0)
        reading: while at < bytes.count {
            switch try bytes.byte(at) {
            case 0x21:
                let label = try bytes.byte(at + 1)
                if label == 0xF9 { control = (try bytes.little(at + 4, 2), at + 4) }
                if label == 0xFF, try bytes.byte(at + 2) == 11, ["NETSCAPE2.0", "ANIMEXTS1.0"].contains(try bytes.text(at + 3, 11)),
                   try bytes.byte(at + 14) >= 3, try bytes.byte(at + 15) == 1 {
                    repeats = try bytes.little(at + 16, 2)
                }
                at = try endOfBlocks(from: at + 2)
            case 0x2C:
                delays.append(Delay(control.delay, per: 100))
                offsets.append(control.offset)
                control = (0, 0)
                at = try endOfBlocks(from: at + 11 + colorTableSize(try bytes.byte(at + 9)))
            default:
                // The trailer, or stray bytes after it, which viewers ignore.
                break reading
            }
        }
        guard delays.count > 1 else { return nil }
        // The file counts repeats after the first run and leaves the field
        // out for a single one.
        let plays = repeats.map { $0 == 0 ? 0 : $0 + 1 } ?? 1
        return AnimatedImage(format: .gif, width: try bytes.little(6, 2), height: try bytes.little(8, 2),
                             delays: delays, plays: plays, hasCoverPicture: false, delayOffsets: offsets)
    }

    private static func readPNG(_ bytes: Bytes) throws -> AnimatedImage? {
        var at = 8, width = 0, height = 0, declared: Int?, plays = 0, playsOffset: Int?
        var delays: [Delay] = [], offsets: [Int] = [], sawPicture = false, hasCoverPicture = false
        while at + 12 <= bytes.count {
            let size = try bytes.big(at, 4), kind = try bytes.text(at + 4, 4)
            guard at + 12 + size <= bytes.count else { break }
            switch kind {
            case "IHDR": (width, height) = (try bytes.big(at + 8, 4), try bytes.big(at + 12, 4))
            case "acTL": (declared, plays, playsOffset) = (try bytes.big(at + 8, 4), try bytes.big(at + 12, 4), at + 12)
            case "IDAT":
                // The animation header must come first, so this is a still.
                guard declared != nil else { return nil }
                sawPicture = true
            case "fcTL":
                if delays.isEmpty { hasCoverPicture = sawPicture }
                let units = try bytes.big(at + 30, 2)
                delays.append(Delay(try bytes.big(at + 28, 2), per: units == 0 ? 100 : units))
                offsets.append(at + 28)
            default: break
            }
            at += 12 + size
        }
        guard let declared, declared > 1 else { return nil }
        guard delays.count == declared, at == bytes.count else { throw Truncated() }
        return AnimatedImage(format: .apng, width: width, height: height, delays: delays, plays: plays,
                             hasCoverPicture: hasCoverPicture, delayOffsets: offsets, playsOffset: playsOffset)
    }

    private static func readWebP(_ bytes: Bytes) throws -> AnimatedImage? {
        guard try bytes.text(12, 4) == "VP8X", try bytes.byte(20) & 2 != 0 else { return nil }
        guard try bytes.little(4, 4) + 8 <= bytes.count else { throw Truncated() }
        var at = 12, plays = 0, delays: [Delay] = [], offsets: [Int] = []
        while at + 8 <= bytes.count {
            let size = try bytes.little(at + 4, 4), kind = try bytes.text(at, 4)
            guard at + 8 + size <= bytes.count else { throw Truncated() }
            if kind == "ANIM" { plays = try bytes.little(at + 12, 2) }
            if kind == "ANMF" {
                delays.append(Delay(try bytes.little(at + 20, 3), per: 1000))
                offsets.append(at + 20)
            }
            at += 8 + size + size % 2
        }
        guard delays.count > 1 else { return nil }
        return AnimatedImage(format: .webp, width: try bytes.little(24, 3) + 1, height: try bytes.little(27, 3) + 1,
                             delays: delays, plays: plays, hasCoverPicture: false, delayOffsets: offsets)
    }

    package struct Truncated: Error {}
    private static let pngSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

    /// Reads past the end throw instead of trapping.
    private struct Bytes {
        let data: Data
        var count: Int { data.count }

        func byte(_ at: Int) throws -> Int {
            guard at < data.count else { throw Truncated() }
            return Int(data[data.startIndex + at])
        }
        func little(_ at: Int, _ length: Int) throws -> Int {
            try (0..<length).reduce(0) { value, index in try byte(at + index) << (8 * index) | value }
        }
        func big(_ at: Int, _ length: Int) throws -> Int {
            try (0..<length).reduce(0) { value, index in try byte(at + index) | value << 8 }
        }
        func text(_ at: Int, _ length: Int) throws -> String {
            guard at + length <= data.count else { throw Truncated() }
            return String(decoding: data[(data.startIndex + at)..<(data.startIndex + at + length)], as: UTF8.self)
        }
    }
}

// MARK: - Writing

extension AnimatedImage {
    /// This animation's delays for a file of another format. The same format
    /// keeps the stored numbers, however odd.
    package func delays(for target: Format) -> [Delay] {
        guard target != format else { return delays }
        return delays.map { Self.delay(seconds: $0.shownSeconds, for: target) }
    }

    static func delay(seconds: Double, for target: Format) -> Delay {
        func units(_ perSecond: Double, _ range: ClosedRange<Double>) -> Int {
            Int(min(max((seconds * perSecond).rounded(), range.lowerBound), range.upperBound))
        }
        return switch target {
        // Viewers slow GIF frames of 10 ms down to 100 ms.
        case .gif: Delay(units(100, 2...65535), per: 100)
        case .apng: seconds < 65 ? Delay(units(1000, 1...65535), per: 1000) : Delay(units(100, 1...65535), per: 100)
        case .webp: Delay(units(1000, 1...16_777_215), per: 1000)
        }
    }

    /// The most plays a file can ask for. A GIF counts from the second run.
    static func maximumPlays(_ format: Format) -> Int {
        switch format {
        case .gif: 65_536
        case .apng: Int(Int32.max)
        case .webp: 65_535
        }
    }

    /// Puts exact delays into a finished file; FFmpeg rounds them to a clock.
    /// It also writes no more than 65535 plays, where an APNG can hold more.
    /// With `clearsFrames` every GIF frame is removed before the next one,
    /// which transparent frames need: FFmpeg would leave them standing.
    package static func store(_ delays: [Delay], plays: Int, in url: URL, clearsFrames: Bool) throws {
        var data = try Data(contentsOf: url)
        guard let file = try read(data), file.frameCount == delays.count else {
            throw ProcessorError.outputValidationFailed("动图帧数不符")
        }
        for (delay, at) in zip(delays, file.delayOffsets) {
            switch file.format {
            case .gif:
                data.replace(at, with: delay.value.littleEndianBytes(2))
                if clearsFrames { data[at - 1] = data[at - 1] & 0b1110_0011 | 2 << 2 }
            case .webp:
                data.replace(at, with: delay.value.littleEndianBytes(3))
            case .apng:
                data.replace(at, with: delay.value.bigEndianBytes(2) + delay.unitsPerSecond.bigEndianBytes(2))
                // The checksum covers the chunk's name and its 26 bytes.
                data.replace(at + 6, with: checksum(data[(at - 24)..<(at + 6)]))
            }
        }
        if let at = file.playsOffset {
            data.replace(at, with: plays.bigEndianBytes(4))
            data.replace(at + 4, with: checksum(data[(at - 8)..<(at + 4)]))
        }
        try data.write(to: url)
    }

    /// The same APNG without its cover picture. ImageIO shows the second
    /// frame in place of the first when there is one.
    package static func withoutCoverPicture(_ data: Data) throws -> Data {
        let bytes = Bytes(data: data)
        let canvas = data[data.startIndex + 16..<data.startIndex + 24]
        var result = pngSignature, at = 8, frames = 0, sequence = 0
        func append(_ kind: String, _ body: Data) {
            let named = Data(kind.utf8) + body
            result += body.count.bigEndianBytes(4) + named + checksum(named)
        }
        while at + 12 <= bytes.count {
            let size = try bytes.big(at, 4), kind = try bytes.text(at + 4, 4)
            guard at + 12 + size <= bytes.count else { throw Truncated() }
            let body = data[(data.startIndex + at + 8)..<(data.startIndex + at + 8 + size)]
            switch kind {
            case "IDAT": break
            case "fcTL":
                // Only the picture of a full first frame can stand in for it.
                guard frames > 0 || body.dropFirst(4).prefix(8) == canvas && body.dropFirst(12).prefix(8).allSatisfy({ $0 == 0 }) else {
                    throw ProcessorError.invalidMedia("这个 APNG 的第一帧不是整幅画面，无法读取")
                }
                frames += 1
                append(kind, sequence.bigEndianBytes(4) + body.dropFirst(4)); sequence += 1
            case "fdAT" where frames == 1:
                append("IDAT", Data(body.dropFirst(4)))
            case "fdAT":
                append(kind, sequence.bigEndianBytes(4) + body.dropFirst(4)); sequence += 1
            default: append(kind, Data(body))
            }
            at += 12 + size
        }
        return result
    }

    private static func checksum(_ data: Data) -> Data {
        let value = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
        return Int(value).bigEndianBytes(4)
    }
}

private extension Data {
    mutating func replace(_ at: Int, with bytes: Data) {
        replaceSubrange((startIndex + at)..<(startIndex + at + bytes.count), with: bytes)
    }
}

private extension Int {
    func littleEndianBytes(_ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: self >> (8 * $0)) }) }
    func bigEndianBytes(_ count: Int) -> Data { Data(littleEndianBytes(count).reversed()) }
}

extension ProcessingOptions {
    /// Why these settings cannot be applied to an animation, before any work.
    public func animatedImageIssue(for input: URL? = nil) -> String? {
        if imageEngine == .generative { return "动图不支持生成式重绘，请改用忠实超分" }
        if imageOutputSizing != .scale { return "动图只能按倍率放大，请把输出尺寸改为倍率" }
        if photoAdjustments.isActive { return "动图不支持照片调整和画幅裁切，请先关闭这些选项" }
        let hasSelection = imageProtectionSelections.contains {
            !$0.rectangles.isEmpty && (input == nil || $0.input.standardizedFileURL == input?.standardizedFileURL)
        }
        return protectImageText || protectImageFaces || hasSelection ? "动图不支持文字保护或人脸保护，请先关闭" : nil
    }
}
