import Foundation

/// All margins are in pixels of the upright (or explicitly oriented) picture.
/// They never count pixels in a scaled player view or an AI output frame.
public struct VideoMargins: Codable, Equatable, Sendable {
    public var top: Int
    public var right: Int
    public var bottom: Int
    public var left: Int

    public init(top: Int = 0, right: Int = 0, bottom: Int = 0, left: Int = 0) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }

    package var values: [Int] { [top, right, bottom, left] }
    public var description: String { "上 \(top)、右 \(right)、下 \(bottom)、左 \(left)" }
}

public struct VideoGeometry: Codable, Equatable, Sendable {
    public enum Crop: Codable, Equatable, Sendable {
        case off
        case automatic
        case margins(VideoMargins)
        case aspect(width: Int, height: Int)
    }

    public enum Rotation: String, Codable, CaseIterable, Sendable {
        case automatic = "auto"
        case original = "0"
        case clockwise = "90"
        case inverted = "180"
        case counterclockwise = "270"

        public var title: String {
            switch self {
            case .automatic: "按来源方向和镜像"
            case .original: "原始像素（0°）"
            case .clockwise: "顺时针 90°"
            case .inverted: "旋转 180°"
            case .counterclockwise: "逆时针 90°"
            }
        }

        var orientation: VideoOrientation? {
            switch self {
            case .automatic: nil
            case .original: .upright
            case .clockwise: .clockwise
            case .inverted: .rotated180
            case .counterclockwise: .counterclockwise
            }
        }
    }

    public var crop: Crop
    public var rotation: Rotation
    public var flipHorizontal: Bool
    public var flipVertical: Bool

    public init(crop: Crop = .off, rotation: Rotation = .automatic,
                flipHorizontal: Bool = false, flipVertical: Bool = false) {
        self.crop = crop
        self.rotation = rotation
        self.flipHorizontal = flipHorizontal
        self.flipVertical = flipVertical
    }

    public var validationIssue: String? {
        if rotation == .automatic && (flipHorizontal || flipVertical) {
            return "自动方向不能叠加手动翻转。请先选择原始像素或指定旋转角度。"
        }
        switch crop {
        case .margins(let edges):
            guard edges.values.allSatisfy({ (0...32_768).contains($0) }) else {
                return "视频裁切的四边必须是 0–32768 之间的整数像素"
            }
        case .aspect(let w, let h):
            guard (1...32_768).contains(w), (1...32_768).contains(h) else {
                return "视频裁切比例的宽和高必须是 1–32768 之间的正整数"
            }
        default: break
        }
        return nil
    }
}

/// Only numeric, validated results are persisted. In particular two equal-size
/// automatic crops at different offsets must never reuse one another's pixels.
public struct VideoGeometryIdentity: Codable, Sendable, Equatable {
    let version: Int
    let canvasWidth: Int
    let canvasHeight: Int
    let margins: VideoMargins
    let sarWidth: Int
    let sarHeight: Int
    let orientation: String
}

public struct VideoGeometryPlan: Equatable, Sendable {
    public let geometry: VideoGeometry
    public let canvasWidth: Int
    public let canvasHeight: Int
    public let margins: VideoMargins
    public let sarWidth: Int
    public let sarHeight: Int
    public let automaticFallback: Bool
    let orientation: VideoOrientation
    public var width: Int { canvasWidth - margins.left - margins.right }
    public var height: Int { canvasHeight - margins.top - margins.bottom }
    public var displayAspect: Double { Double(width) * Double(sarWidth) / Double(height) / Double(sarHeight) }

    package var identity: VideoGeometryIdentity {
        VideoGeometryIdentity(version: 1, canvasWidth: canvasWidth, canvasHeight: canvasHeight,
            margins: margins, sarWidth: sarWidth, sarHeight: sarHeight, orientation: turn ?? "0")
    }

    public var summary: String {
        var details = [geometry.rotation.title]
        if geometry.flipHorizontal { details.append("水平翻转") }
        if geometry.flipVertical { details.append("垂直翻转") }
        if automaticFallback { details.append("未检测到稳定黑边，保留完整画面并对齐偶数尺寸") }
        else if geometry.crop == .automatic { details.append("自动去黑边") }
        details.append("\(canvasWidth)×\(canvasHeight) 裁去\(margins.description) → \(width)×\(height)")
        if sarWidth != sarHeight { details.append("像素比 \(sarWidth):\(sarHeight)") }
        return details.joined(separator: " · ")
    }

    // FFprobe reports the displayed dimensions and SAR. Undo that swap
    // exactly once if the chosen orientation uses the other pair of axes.
    package init(probe: MediaProbe, geometry: VideoGeometry, detected: VideoMargins? = nil) throws {
        if let issue = geometry.validationIssue { throw ProcessorError.invalidOptions(issue) }
        let source = probe.source
        let direction = geometry.rotation.orientation ?? source.orientation
        let swap = direction.swapsDimensions != source.orientation.swapsDimensions
        let w = swap ? probe.height : probe.width, h = swap ? probe.width : probe.height
        let x = swap ? source.pixelAspectHeight : source.pixelAspectWidth
        let y = swap ? source.pixelAspectWidth : source.pixelAspectHeight
        guard (2...32_768).contains(w), (2...32_768).contains(h), x > 0, y > 0 else {
            throw ProcessorError.invalidMedia("无法确定视频的有效尺寸或像素比例")
        }
        self.geometry = geometry
        orientation = direction
        canvasWidth = w
        canvasHeight = h
        sarWidth = x
        sarHeight = y
        automaticFallback = geometry.crop == .automatic && detected == nil
        var edges = VideoMargins()
        switch geometry.crop {
        case .off: break
        case .automatic: edges = detected ?? VideoMargins()
        case .margins(let custom): edges = custom
        case .aspect(let a, let b):
            // Largest centred rectangle at the requested display ratio.
            // Fit the second dimension to the nearest representable even size.
            let ratio = Double(a) / Double(b) * Double(y) / Double(x)
            let evenW = w / 2 * 2, evenH = h / 2 * 2
            let fitW = min(Double(evenW), Double(evenH) * ratio)
            let fitH = min(Double(evenH), Double(evenW) / ratio)
            guard fitW >= 2, fitH >= 2 else {
                throw ProcessorError.invalidOptions("裁切比例过于狭长，画面至少要保留 2×2 像素")
            }
            let dx = w - Int((fitW / 2).rounded()) * 2
            let dy = h - Int((fitH / 2).rounded()) * 2
            edges = VideoMargins(top: dy / 2, right: dx - dx / 2, bottom: dy - dy / 2, left: dx / 2)
        }
        guard edges.values.allSatisfy({ (0...32_768).contains($0) }),
              w - edges.left - edges.right >= 2, h - edges.top - edges.bottom >= 2 else {
            throw ProcessorError.invalidOptions("裁切超出 \(w)×\(h) 画面，请减小边距，至少保留 2×2 像素")
        }
        // Preserve the requested origin, including odd offsets. The last
        // unpaired column/row is discarded before inference on every route.
        edges.right += (w - edges.left - edges.right) % 2
        edges.bottom += (h - edges.top - edges.bottom) % 2
        margins = edges
    }

    private var turn: String? {
        if case .arbitrary(let degrees) = orientation {
            return "rotate=\(MediaProcessor.decimalArgument(degrees))*PI/180"
        }
        return orientation.filter
    }

    package var orientationFilters: [String] {
        var result = turn.map { [$0] } ?? []
        if geometry.flipHorizontal { result.append("hflip") }
        if geometry.flipVertical { result.append("vflip") }
        return result
    }

    package var filters: [String] {
        var result = orientationFilters
        if margins != VideoMargins() {
            result.append("crop=\(width):\(height):\(margins.left):\(margins.top):exact=1")
        }
        result.append("setsar=\(sarWidth)/\(sarHeight):max=65535")
        return result
    }
}

extension MediaProbe {
    /// A view of the actual frame buffer for sizing, encoding and audit.
    /// Keep the original probe for seeking, hardware eligibility and decode.
    package func applying(_ plan: VideoGeometryPlan?) -> MediaProbe {
        guard let plan else { return self }
        var traits = source
        traits.orientation = .upright
        traits.pixelAspectWidth = plan.sarWidth
        traits.pixelAspectHeight = plan.sarHeight
        return MediaProbe(width: plan.width, height: plan.height, fps: fps, duration: duration,
            frameCount: frameCount, audioStreamCount: audioStreamCount, frameCountIsReported: frameCountIsReported,
            videoStartTime: videoStartTime, containerStartTime: containerStartTime, audioStreamDurations: audioStreamDurations,
            audioStreamStartTimes: audioStreamStartTimes, audioStreamCodecs: audioStreamCodecs, subtitleTracks: subtitleTracks,
            attachments: attachments, coverArts: coverArts, chapterCount: chapterCount, videoHasClosedCaptions: videoHasClosedCaptions,
            estimatedAudioDurationIndices: estimatedAudioDurationIndices, source: traits)
    }
}
