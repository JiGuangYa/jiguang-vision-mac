import Foundation

// Turns the videos phones, cameras, screen recorders and tapes really produce
// into what the frame pipeline needs: upright, progressive, constant frame
// rate, 8-bit Rec.709. Every conversion happens inside a chunk's extraction
// filter chain, so no intermediate video is written and nothing is compressed
// twice. An ordinary source gets no filter at all.

/// The user's choices for sources that need a visible conversion.
public struct VideoInputHandling: Codable, Sendable, Equatable {
    public enum Deinterlace: String, Codable, CaseIterable, Identifiable, Sendable {
        case automatic
        case off
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .automatic: "自动去隔行"
            case .off: "保持原样"
            }
        }
    }

    public enum HDR: String, Codable, CaseIterable, Identifiable, Sendable {
        case convertToSDR
        case keep
        case stop
        public var id: String { rawValue }
        public var title: String {
            switch self {
            case .convertToSDR: "转换为 SDR"
            case .keep: "保留 HDR（系统补帧）"
            case .stop: "停止处理该视频"
            }
        }
    }

    public var deinterlace: Deinterlace
    public var hdr: HDR
    public var denoise: VideoDenoiseLevel
    public var deblock: Bool
    public var deband: Bool
    public var geometry: VideoGeometry

    public init(
        deinterlace: Deinterlace = .automatic,
        hdr: HDR = .convertToSDR,
        denoise: VideoDenoiseLevel = .off,
        deblock: Bool = false,
        deband: Bool = false,
        geometry: VideoGeometry = .init()
    ) {
        self.deinterlace = deinterlace
        self.hdr = hdr
        self.denoise = denoise
        self.deblock = deblock
        self.deband = deband
        self.geometry = geometry
    }

    package func rejection(of source: VideoSourceTraits) -> String? {
        guard hdr == .stop else { return nil }
        if source.color.mayBeUnmarkedHDR {
            return "这段视频是 10-bit BT.2020，但没有标明亮度曲线，可能是 HDR，已按设置停止处理。确认要继续，请把“HDR 视频”改为“转换为 SDR”。"
        }
        guard source.color.dynamicRange.isHDR else { return nil }
        return "这是 HDR 视频，成品只能是 SDR，已按设置停止处理。要继续，请把“HDR 视频”改为“转换为 SDR”。"
    }

    /// A concise notice shown before processing starts. It is separate from
    /// source conversions because cleaning is an explicit user choice.
    public func cleanupSummary() -> String? {
        guard denoise != .off || deblock || deband else { return nil }
        var items: [String] = []
        if denoise != .off { items.append("降噪（\(denoise.title)）") }
        if deblock { items.append("去压缩方块") }
        if deband { items.append("去色带") }
        return "素材清理：" + items.joined(separator: "、")
    }

    private enum CodingKeys: String, CodingKey { case deinterlace, hdr, denoise, deblock, deband, geometry }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(deinterlace, forKey: .deinterlace)
        try values.encode(hdr, forKey: .hdr)
        try values.encode(denoise, forKey: .denoise)
        try values.encode(deblock, forKey: .deblock)
        try values.encode(deband, forKey: .deband)
        // The sorted JSON recipe is also the identity of older range ledgers.
        if geometry != .init() { try values.encode(geometry, forKey: .geometry) }
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        deinterlace = try values.decodeIfPresent(Deinterlace.self, forKey: .deinterlace) ?? .automatic
        hdr = try values.decodeIfPresent(HDR.self, forKey: .hdr) ?? .convertToSDR
        denoise = try values.decodeIfPresent(VideoDenoiseLevel.self, forKey: .denoise) ?? .off
        deblock = try values.decodeIfPresent(Bool.self, forKey: .deblock) ?? false
        deband = try values.decodeIfPresent(Bool.self, forKey: .deband) ?? false
        geometry = try values.decodeIfPresent(VideoGeometry.self, forKey: .geometry) ?? .init()
        if let issue = geometry.validationIssue {
            throw DecodingError.dataCorruptedError(forKey: .geometry, in: values, debugDescription: issue)
        }
    }
}

/// How a player has to turn the stored picture. The cases and the mapping
/// from the display matrix match FFmpeg's automatic rotation, which does the
/// actual work during extraction.
public enum VideoOrientation: Equatable, Sendable {
    case upright
    case mirroredHorizontally
    case mirroredVertically
    case rotated180
    case clockwise
    case counterclockwise
    case clockwiseMirrored
    case counterclockwiseMirrored
    /// Not a multiple of 90°, counted clockwise. FFmpeg rotates inside the
    /// original frame size.
    case arbitrary(degrees: Double)

    /// `matrix` is the 3×3 display matrix in ffprobe's row order.
    public init(displayMatrix matrix: [Double]) {
        guard matrix.count >= 5, matrix.prefix(5).allSatisfy(\.isFinite) else { self = .upright; return }
        let horizontal = hypot(matrix[0], matrix[3]), vertical = hypot(matrix[1], matrix[4])
        guard horizontal > 0, vertical > 0 else { self = .upright; return }
        var degrees = (atan2(matrix[1] / vertical, matrix[0] / horizontal) * 180 / .pi).rounded()
        if degrees < 0 { degrees += 360 }
        switch degrees {
        case 89...91: self = matrix[3] > 0 ? .counterclockwiseMirrored : .clockwise
        case 269...271: self = matrix[3] < 0 ? .clockwiseMirrored : .counterclockwise
        case 179...181:
            switch (matrix[0] < 0, matrix[4] < 0) {
            case (true, true): self = .rotated180
            case (true, false): self = .mirroredHorizontally
            case (false, true): self = .mirroredVertically
            case (false, false): self = .upright
            }
        case 0...1, 359...360: self = matrix[4] < 0 ? .mirroredVertically : .upright
        default: self = .arbitrary(degrees: degrees)
        }
    }

    public var swapsDimensions: Bool {
        switch self {
        case .clockwise, .counterclockwise, .clockwiseMirrored, .counterclockwiseMirrored: true
        default: false
        }
    }

    /// The same turn as an explicit filter. Used only for interlaced sources,
    /// whose fields must be joined before the picture is turned.
    package var filter: String? {
        switch self {
        case .upright, .arbitrary: nil
        case .mirroredHorizontally: "hflip"
        case .mirroredVertically: "vflip"
        case .rotated180: "hflip,vflip"
        case .clockwise: "transpose=clock"
        case .counterclockwise: "transpose=cclock"
        case .clockwiseMirrored: "transpose=clock_flip"
        case .counterclockwiseMirrored: "transpose=cclock_flip"
        }
    }
}

public enum VideoDynamicRange: String, Equatable, Sendable {
    case sdr
    case pq
    case hlg
    /// Dolby Vision profile 5: the base layer is not viewable on its own.
    case dolbyVisionOnly

    public var isHDR: Bool { self != .sdr }
}

/// The colour description of a video stream. Missing, reserved and unknown
/// tags are `nil`; the effective values below fill them in.
public struct VideoColorTraits: Equatable, Sendable {
    public let pixelFormat: String
    public let isRGB: Bool
    public let bitDepth: Int
    public let matrix: String?
    public let primaries: String?
    public let transfer: String?
    public let range: String?
    public let isHighDefinition: Bool
    public let dynamicRange: VideoDynamicRange
    /// Brightest level the source declares, in nits.
    public let peakNits: Double?

    public static let standard = VideoColorTraits(
        pixelFormat: "yuv420p", bitDepth: 8, matrix: "bt709", primaries: "bt709", transfer: "bt709",
        range: "tv", width: 1920, height: 1080
    )

    public init(
        pixelFormat: String, bitDepth: Int, matrix: String?, primaries: String?, transfer: String?,
        range: String?, width: Int, height: Int, peakNits: Double? = nil, lacksViewableBaseLayer: Bool = false
    ) {
        func known(_ value: String?, in allowed: Set<String>) -> String? {
            guard let value = value?.lowercased(), allowed.contains(value) else { return nil }
            return value
        }
        let format = pixelFormat.lowercased()
        self.pixelFormat = format
        isRGB = ["rgb", "bgr", "gbr", "argb", "abgr", "0rgb", "0bgr", "x2rgb", "x2bgr"].contains(where: format.hasPrefix)
        self.bitDepth = max(bitDepth, Self.bitDepth(ofPixelFormat: format))
        self.matrix = known(matrix, in: ["bt709", "fcc", "bt470bg", "smpte170m", "smpte240m", "bt2020nc", "bt2020c"])
        self.primaries = known(primaries, in: [
            "bt709", "bt470m", "bt470bg", "smpte170m", "smpte240m", "film", "bt2020", "smpte431", "smpte432",
        ])
        self.transfer = known(transfer, in: [
            "bt709", "bt470m", "bt470bg", "smpte170m", "smpte240m", "linear", "iec61966-2-1", "iec61966-2-4",
            "bt2020-10", "bt2020-12", "smpte2084", "arib-std-b67",
        ])
        self.range = switch range?.lowercased() {
        case "pc", "full", "jpeg": "pc"
        case "tv", "limited", "mpeg": "tv"
        default: format.hasPrefix("yuvj") ? "pc" : nil
        }
        isHighDefinition = max(width, height) >= 1280 || min(width, height) >= 720
        dynamicRange = if lacksViewableBaseLayer { .dolbyVisionOnly }
            else if self.transfer == "smpte2084" { .pq }
            else if self.transfer == "arib-std-b67" { .hlg }
            // Only HDR10 carries a mastering or content light level. A file
            // that kept it but lost its transfer tag is still PQ.
            else if self.transfer == nil, self.primaries == "bt2020", peakNits != nil { .pq }
            else { .sdr }
        self.peakNits = peakNits
    }

    static func bitDepth(ofPixelFormat format: String) -> Int {
        // yuv420p10le, p010le, gray12be, gbrp16, rgb48le, x2rgb10le
        let name = format.replacingOccurrences(of: "le", with: "").replacingOccurrences(of: "be", with: "")
        if ["rgb48", "bgr48", "rgba64", "bgra64"].contains(where: name.hasPrefix) { return 16 }
        if let depth = [16, 14, 12, 10, 9].first(where: { name.hasSuffix("p\($0)") || name.hasSuffix("p0\($0)") || name.hasSuffix("gray\($0)") || name.hasSuffix("rgb\($0)") }) {
            return depth
        }
        if let depth = ["p210": 10, "p410": 10, "p212": 12, "p412": 12, "p216": 16, "p416": 16, "v210": 10, "y210": 10][name] {
            return depth
        }
        return 8
    }

    /// Untagged video follows the convention players use: Rec.709 for HD,
    /// Rec.601 below it.
    package var effectiveMatrix: String {
        matrix ?? (primaries == "bt2020" || dynamicRange.isHDR ? "bt2020nc" : (isHighDefinition ? "bt709" : "smpte170m"))
    }
    /// A file that names a Rec.601 matrix is television, as macOS assumes when
    /// it plays one, unless its full range says it came from a computer or a
    /// still camera. Without any tag players disagree, so nothing is converted.
    package var effectivePrimaries: String {
        if let primaries { return primaries }
        if dynamicRange.isHDR { return "bt2020" }
        if isRGB || effectiveRange == "pc" { return "bt709" }
        switch matrix {
        case "bt470bg", "smpte170m", "smpte240m": return matrix!
        case "fcc": return "smpte170m"
        case "bt2020nc", "bt2020c": return "bt2020"
        default: return "bt709"
        }
    }
    package var effectiveTransfer: String {
        if dynamicRange == .pq { return "smpte2084" }
        switch transfer {
        case "arib-std-b67", "iec61966-2-1", "linear": return transfer!
        // The camera curves of SD, HD and UHD television are the same curve.
        default: return "bt709"
        }
    }
    package var effectiveRange: String { range ?? (isRGB ? "pc" : "tv") }

    /// High bit depth BT.2020 that does not say which brightness curve it
    /// uses. Players show it as SDR and so does the pipeline, but it may be an
    /// HDR file whose tags were lost, so the user has to be told.
    package var mayBeUnmarkedHDR: Bool {
        dynamicRange == .sdr && transfer == nil && bitDepth > 8 && effectivePrimaries == "bt2020"
    }

    /// Whether values must be recomputed rather than only decoded. Plain
    /// 8-bit Rec.709 or untagged video keeps FFmpeg's own decoding to RGB.
    var needsConversion: Bool {
        bitDepth > 8 || dynamicRange.isHDR || effectivePrimaries != "bt709" || effectiveTransfer != "bt709"
    }

    /// 203 nits is the HDR reference white of ITU-R BT.2408.
    static let referenceWhiteNits = 203.0

    /// Names the source's colours on every frame, also where the file did not.
    var tagFilter: String {
        "setparams=color_primaries=\(effectivePrimaries):color_trc=\(effectiveTransfer)"
            + ":colorspace=\(isRGB ? "gbr" : effectiveMatrix):range=\(effectiveRange)"
    }

    package var keptTitle: String {
        switch dynamicRange {
        case .pq, .dolbyVisionOnly: "HDR（PQ）"
        case .hlg: "HDR（HLG）"
        case .sdr: "广色域"
        }
    }

    package var extractionFilter: String? {
        guard needsConversion else {
            // FFmpeg decodes untagged video as Rec.601 whatever its size.
            return matrix == nil && !isRGB ? "setparams=colorspace=\(effectiveMatrix)" : nil
        }
        let source = tagFilter
        let target = "matrix=gbr:primaries=bt709:range=pc"
        guard dynamicRange == .pq || dynamicRange == .hlg else {
            return "\(source),zscale=filter=bicubic:\(target):transfer=bt709:dither=error_diffusion,format=gbrp"
        }
        // Linear light with 1.0 at reference white, then a curve that leaves
        // everything up to mid grey alone and rolls highlights off to white.
        let nits = String(format: "%g", Self.referenceWhiteNits)
        let peak = max(1.1, min(peakNits ?? 1_000, 10_000) / Self.referenceWhiteNits)
        return "\(source),zscale=filter=bicubic:\(target):transfer=linear:npl=\(nits),format=gbrpf32le,"
            + String(format: "tonemap=mobius:desat=0:peak=%.4f", locale: Locale(identifier: "en_US_POSIX"), peak)
            + ",zscale=\(target):transfer=bt709:npl=\(nits):dither=error_diffusion,format=gbrp"
    }

    package var conversionSummary: String? {
        switch dynamicRange {
        case .pq: return "HDR（PQ）→ SDR"
        case .hlg: return "HDR（HLG）→ SDR"
        case .dolbyVisionOnly: return nil
        case .sdr: break
        }
        if mayBeUnmarkedHDR {
            return "广色域 → Rec.709（来源没有标明亮度曲线，按 SDR 处理；如果它是 HDR，成品颜色会不准）"
        }
        // Television primaries differ too little from Rec.709 to mention.
        if ["bt2020", "smpte431", "smpte432", "film"].contains(effectivePrimaries) { return "广色域 → Rec.709" }
        return bitDepth > 8 ? "\(bitDepth)-bit → 8-bit" : nil
    }
}

/// Presentation times of a variable frame rate source, and the constant grid
/// it is rebuilt on. Output frame `n` shows the last source frame whose grid
/// position is at or before `n`, so a still passage repeats its last frame.
public struct VariableFrameTimeline: Equatable, Sendable {
    public let frameRate: Double
    /// Ascending, without repeats, in container time.
    public let timestamps: [Double]
    public let frameCount: Int

    public init?(timestamps: [Double], endTime: Double) {
        var unique: [Double] = []
        unique.reserveCapacity(timestamps.count)
        for time in timestamps.filter(\.isFinite).sorted() where unique.last.map({ time - $0 > 0.000_5 }) ?? true {
            unique.append(time)
        }
        guard unique.count >= 2, let first = unique.first, let last = unique.last,
              let rate = Self.frameRate(for: unique) else { return nil }
        let lastIndex = ((last - first) * rate).rounded()
        let total = max(lastIndex + 1, ((endTime - first) * rate).rounded())
        guard total.isFinite, let frames = Int(exactly: total),
              MediaProcessor.videoFrameCountRange.contains(frames) else { return nil }
        self.timestamps = unique
        frameRate = rate
        frameCount = frames
    }

    static let standardFrameRates = [
        10, 12, 15, 20, 24_000.0 / 1_001, 24, 25, 30_000.0 / 1_001, 30, 48, 50,
        60_000.0 / 1_001, 60, 90, 100, 120_000.0 / 1_001, 120, 240_000.0 / 1_001, 240,
    ]

    /// The lowest usual rate whose grid still shows at least 98 % of the
    /// source frames. A recording that runs at 30 fps and then stands still
    /// for a minute is a 30 fps recording, whatever its average says; uneven
    /// intervals and dropped frames do not change the answer either.
    package static func frameRate(for timestamps: [Double]) -> Double? {
        guard timestamps.count >= 2, let first = timestamps.first else { return nil }
        let chosen = standardFrameRates.first { rate in
            var shown = 0, previous = -1.0
            for time in timestamps {
                let position = ((time - first) * rate).rounded()
                if position != previous { shown += 1; previous = position }
            }
            return Double(shown) >= Double(timestamps.count) * 0.98
        } ?? 240
        // 29.97 and 30 differ by one frame in a thousand. The average over
        // all moving passages tells them apart despite millisecond rounding.
        var frames = 0.0, seconds = 0.0
        for (time, next) in zip(timestamps, timestamps.dropFirst()) where (next - time) * chosen < 4.5 {
            frames += ((next - time) * chosen).rounded()
            seconds += next - time
        }
        guard frames > 0, let nearest = nearestStandardFrameRate(to: frames / seconds),
              abs(nearest - chosen) <= chosen * 0.002 else { return chosen }
        return nearest
    }

    private static func nearestStandardFrameRate(to rate: Double) -> Double? {
        standardFrameRates.min { abs($0 - rate) < abs($1 - rate) }
    }

    /// The constant rate these times really follow, if they do: every frame
    /// within 0.4 of a frame of its grid position. Interlaced broadcast video
    /// reports two different rates and still runs perfectly even.
    package static func constantFrameRate(of timestamps: [Double], reported: Double) -> Double? {
        let times = timestamps.filter(\.isFinite).sorted()
        guard times.count >= 4, let first = times.first, let last = times.last, last > first else { return nil }
        let measured = Double(times.count - 1) / (last - first)
        for rate in [reported, nearestStandardFrameRate(to: measured) ?? measured, measured]
        where rate.isFinite && rate > 0 && abs(rate - measured) <= measured * 0.01 {
            if times.enumerated().allSatisfy({ abs(($0.element - first) * rate - Double($0.offset)) < 0.4 }) { return rate }
        }
        return nil
    }

    /// Where to start decoding for grid frame `frame`: a few source frames
    /// before the one it shows, however long ago that was.
    package func seekTime(beforeFrame frame: Int) -> Double {
        let target = timestamps[0] + Double(frame - 1) / frameRate
        var low = 0, high = timestamps.count
        while low < high {
            let middle = (low + high) / 2
            if timestamps[middle] <= target { low = middle + 1 } else { high = middle }
        }
        return timestamps[max(0, low - 3)] - 0.001
    }

    /// How long the source itself stands still within a stretch of the video,
    /// counted from its first frame.
    package func longestPause(from start: Double, duration: Double) -> Double {
        let lower = timestamps[0] + start, upper = lower + duration
        var longest = 0.0
        for (index, time) in timestamps.enumerated() where time < upper {
            let next = index + 1 < timestamps.count ? timestamps[index + 1] : upper
            longest = max(longest, min(next, upper) - max(time, lower))
        }
        return longest
    }
}

/// Everything about a video stream that extraction must account for.
public struct VideoSourceTraits: Equatable, Sendable {
    /// Position among the file's video streams; cover art may come first.
    public var streamOrdinal: Int
    public var orientation: VideoOrientation
    /// Width to height of one pixel, as displayed.
    public var pixelAspectWidth: Int
    public var pixelAspectHeight: Int
    public var isFlaggedInterlaced: Bool
    public var color: VideoColorTraits
    public var timeline: VariableFrameTimeline?
    /// Codec identity used by the finished-video audit. These values are
    /// descriptive metadata and do not change frame conversion.
    public var codecName: String
    public var codecTag: String
    public var profile: String
    /// The picture also carries Dolby Vision's per-scene instructions.
    public var hasDolbyVision = false
    /// Source SMPTE timecode, when the file contains one.
    public var timecode: String?
    /// Streams a finished video never carries, in the words the user reads.
    public var omittedStreams: [String]

    public init(
        streamOrdinal: Int = 0, orientation: VideoOrientation = .upright,
        pixelAspectWidth: Int = 1, pixelAspectHeight: Int = 1, isFlaggedInterlaced: Bool = false,
        color: VideoColorTraits = .standard, timeline: VariableFrameTimeline? = nil,
        timecode: String? = nil, omittedStreams: [String] = [],
        codecName: String = "", codecTag: String = "", profile: String = ""
    ) {
        self.streamOrdinal = streamOrdinal
        self.orientation = orientation
        self.pixelAspectWidth = pixelAspectWidth
        self.pixelAspectHeight = pixelAspectHeight
        self.isFlaggedInterlaced = isFlaggedInterlaced
        self.color = color
        self.timeline = timeline
        self.codecName = codecName
        self.codecTag = codecTag
        self.profile = profile
        self.timecode = timecode
        self.omittedStreams = omittedStreams
    }

    public var hasSquarePixels: Bool { pixelAspectWidth == pixelAspectHeight }
    public var pixelAspect: Double { Double(pixelAspectWidth) / Double(pixelAspectHeight) }

    /// Cover art, timecode and further pictures. Other data tracks, which
    /// every phone clip has, mean nothing to the user.
    package static func omittedStreams(in streams: [[String: Any]], includeCover: Bool = true, includeTimecode: Bool = true) -> [String] {
        func isCover(_ stream: [String: Any]) -> Bool {
            ((stream["disposition"] as? [String: Any])?["attached_pic"] as? NSNumber)?.intValue == 1
        }
        let pictures = streams.filter { $0["codec_type"] as? String == "video" }
        let further = pictures.count { !isCover($0) } - 1
        let hasTimecode = streams.contains { $0["codec_tag_string"] as? String == "tmcd" }
        return (includeCover && pictures.contains(where: isCover) ? ["封面图"] : []) + (further > 0 ? ["另外 \(further) 条视频轨"] : [])
            + (includeTimecode && hasTimecode ? ["时间码轨"] : [])
    }

    package static func pixelAspect(_ text: String?, swapped: Bool) -> (width: Int, height: Int) {
        let parts = (text ?? "").split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return (1, 1) }
        return swapped ? (parts[1], parts[0]) : (parts[0], parts[1])
    }

    /// What the user is told, before and during processing.
    public func conversionSummaries(fieldOrder: VideoFieldOrder?, handling: VideoInputHandling = VideoInputHandling()) -> [String] {
        var result: [String] = []
        switch handling.geometry.rotation == .automatic ? orientation : .upright {
        case .upright: break
        case .mirroredHorizontally, .mirroredVertically: result.append("镜像标记 → 直接写入画面")
        case .arbitrary(let degrees):
            let turn = degrees <= 180 ? ("顺时针", degrees) : ("逆时针", 360 - degrees)
            result.append(String(format: "旋转标记（%@ %.0f°）→ 直接写入画面", turn.0, turn.1))
        default: result.append("旋转标记 → 直接写入画面")
        }
        if !hasSquarePixels && handling.geometry == .init() {
            result.append("像素比例 \(pixelAspectWidth):\(pixelAspectHeight) → 成品保持相同显示比例")
        }
        if fieldOrder != nil { result.append("隔行 → 逐行") }
        if let timeline { result.append("可变帧率 → \(String(format: "%.4g", timeline.frameRate)) fps") }
        if handling.keepsColor(of: color) {
            result.append("\(color.keptTitle) → 保留，成品为 10 位")
            if hasDolbyVision { result.append("杜比视界的动态元数据不保留，成品只有兼容的 HDR 画面") }
        } else if let summary = color.conversionSummary { result.append(summary) }
        if !omittedStreams.isEmpty { result.append("成品不带原有的\(omittedStreams.joined(separator: "、"))") }
        return result
    }

}

public enum VideoFieldOrder: String, Equatable, Sendable {
    case topFirst = "tff"
    case bottomFirst = "bff"

    /// Reads the totals of FFmpeg's `idet`. Still pictures count as
    /// progressive even on a real tape, so a small share of combed frames is
    /// enough; progressive video wrongly flagged as interlaced has none.
    package static func detected(topFirst: Int, bottomFirst: Int, progressive: Int) -> VideoFieldOrder? {
        let combed = topFirst + bottomFirst
        guard combed >= 3, Double(combed) >= Double(combed + progressive) * 0.05 else { return nil }
        return topFirst >= bottomFirst ? .topFirst : .bottomFirst
    }
}

extension MediaProcessor {
    /// Reads the presentation time of every visible frame without decoding,
    /// and counts the packets that carry none. Trimming a phone clip only
    /// hides frames behind an edit list; those are left out.
    func visibleFrameTimes(
        _ input: URL, ffprobe: URL, streamOrdinal: Int
    ) async throws -> (times: [Double], untimedCount: Int) {
        let output = try await runner.run(
            executable: ffprobe,
            arguments: [
                "-v", "error", "-select_streams", "v:\(streamOrdinal)",
                "-show_entries", "packet=pts_time,flags", "-of", "csv=p=0", input.path,
            ],
            maximumCapturedOutputBytes: 256 * 1_048_576,
            separatesStandardError: true
        )
        return Self.visibleFrameTimes(inPacketList: output)
    }

    package static func visibleFrameTimes(inPacketList text: String) -> (times: [Double], untimedCount: Int) {
        var times: [Double] = []
        var untimedCount = 0
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            if fields.count > 1, fields[1].contains("D") { continue }
            if let first = fields.first, let time = Double(first), time.isFinite { times.append(time) } else { untimedCount += 1 }
        }
        return (times, untimedCount)
    }

    /// Confirms an interlaced flag on real frames: many files carry it for
    /// progressive pictures, and deinterlacing those only softens them.
    package func detectedFieldOrder(_ input: URL, probe: MediaProbe, ffmpeg: URL) async throws -> VideoFieldOrder? {
        guard probe.source.isFlaggedInterlaced else { return nil }
        let window = min(probe.duration, 2)
        let lastStart = max(0, probe.duration - window)
        var starts: [Double] = []
        for fraction in [0, 0.25, 0.5, 0.75, 1] where starts.last.map({ lastStart * fraction - $0 >= 0.25 }) ?? true {
            starts.append(lastStart * fraction)
        }
        var totals = (top: 0, bottom: 0, progressive: 0)
        for start in starts {
            try checkCancellation()
            let text = try await runner.run(
                executable: ffmpeg,
                arguments: [
                    "-hide_banner", "-loglevel", "info", "-nostats", "-noautorotate",
                    "-ss", formatDecimal(start), "-t", formatDecimal(window), "-i", input.path,
                    "-map", "0:v:\(probe.source.streamOrdinal)", "-vf", "idet", "-an", "-f", "null", "-",
                ],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
            )
            let counts = Self.idetTotals(in: text)
            totals.top += counts.top; totals.bottom += counts.bottom; totals.progressive += counts.progressive
        }
        return VideoFieldOrder.detected(topFirst: totals.top, bottomFirst: totals.bottom, progressive: totals.progressive)
    }

    package static func idetTotals(in text: String) -> (top: Int, bottom: Int, progressive: Int) {
        guard let line = text.split(whereSeparator: \.isNewline).last(where: { $0.contains("Multi frame detection:") }) else {
            return (0, 0, 0)
        }
        func value(_ label: String) -> Int {
            guard let range = line.range(of: label) else { return 0 }
            return Int(line[range.upperBound...].drop(while: { $0 == " " }).prefix(while: \.isNumber)) ?? 0
        }
        return (value("TFF:"), value("BFF:"), value("Progressive:"))
    }

    /// What processing will change about this video, for display before it starts.
    public struct VideoInputInspection: Sendable {
        public let conversions: [String]
        public let probe: MediaProbe
    }

    public func videoInputInspection(
        for input: URL,
        handling: VideoInputHandling,
        containerSettings: VideoContainerSettings = VideoContainerSettings(),
        slowMotion: Bool = false,
        cutsRange: Bool = false,
        planned: (mode: TaskMode, options: ProcessingOptions)? = nil
    ) async throws -> VideoInputInspection {
        let tools = ToolLocator.discover()
        guard let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else {
            throw ProcessorError.missingTools("缺少 FFmpeg/FFprobe")
        }
        let probe = try await probe(input, ffprobe: ffprobe)
        try Self.validateVideoInput(probe, handling: handling, planned: planned)
        let fieldOrder = handling.deinterlace == .automatic
            ? try await detectedFieldOrder(input, probe: probe, ffmpeg: ffmpeg) : nil
        let plan = try await resolveVideoGeometry(input, probe: probe, settings: handling.geometry, ffmpeg: ffmpeg)
        return Self.videoInputInspection(probe: probe, fieldOrder: fieldOrder, handling: handling, geometry: plan,
                                         containerSettings: containerSettings, slowMotion: slowMotion, cutsRange: cutsRange)
    }

    // The inspector can reuse source metadata when only the output recipe changes.
    package static func validateVideoInput(
        _ probe: MediaProbe,
        handling: VideoInputHandling,
        planned: (mode: TaskMode, options: ProcessingOptions)?
    ) throws {
        if let issue = handling.rejection(of: probe.source) { throw ProcessorError.invalidMedia(issue) }
        if let planned, let issue = handling.keepRejection(of: probe.source.color, mode: planned.mode, options: planned.options) {
            throw ProcessorError.invalidMedia(issue)
        }
    }

    package static func videoInputInspection(
        probe: MediaProbe,
        fieldOrder: VideoFieldOrder?,
        handling: VideoInputHandling,
        geometry: VideoGeometryPlan? = nil,
        containerSettings: VideoContainerSettings,
        slowMotion: Bool,
        cutsRange: Bool
    ) -> VideoInputInspection {
        let keepsSubtitles = containerSettings.preserveSubtitles && !slowMotion
        return VideoInputInspection(
            conversions: probe.source.conversionSummaries(fieldOrder: handling.deinterlace == .automatic ? fieldOrder : nil, handling: handling)
            + (geometry.map { [$0.summary] } ?? [])
            + (handling.cleanupSummary().map { [$0] } ?? [])
            + (cutsRange && keepsSubtitles ? Self.uncutSubtitleNotices(probe.subtitleTracks) : [])
            + VideoContainerPlan.preflightMessages(
                settings: containerSettings,
                subtitles: cutsRange ? probe.subtitleTracks.filter(Self.canCutSubtitle) : probe.subtitleTracks,
                attachments: probe.attachments,
                videoHasClosedCaptions: probe.videoHasClosedCaptions,
                slowMotion: slowMotion
            ), probe: probe.applying(geometry)
        )
    }

    public func videoInputConversions(
        for input: URL,
        handling: VideoInputHandling,
        containerSettings: VideoContainerSettings = VideoContainerSettings(),
        slowMotion: Bool = false
    ) async throws -> [String] {
        try await videoInputInspection(for: input, handling: handling, containerSettings: containerSettings, slowMotion: slowMotion).conversions
    }
}
