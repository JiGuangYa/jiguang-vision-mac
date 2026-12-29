import Foundation

public enum PhotoFilterLevel: String, CaseIterable, Codable, Sendable {
    case off, light, standard

    public var title: String {
        switch self {
        case .off: "关闭"
        case .light: "轻度"
        case .standard: "标准"
        }
    }
}

/// Portable settings only. Manual protection selections stay bound to the
/// original file on this Mac and are never embedded in this recipe.
public struct PhotoAdjustments: Equatable, Codable, Sendable {
    public static let seedRange = 0...Int(UInt32.max)

    public var preDenoise: PhotoFilterLevel = .off
    public var grainPercent = 0
    public var grainSeed = 42
    public var sharpen: PhotoFilterLevel = .off
    public var crop = PhotoCrop()

    // The patch belongs only to this comparison run. It is never a preset,
    // a queue override, or part of the serialized user's crop.
    var preview: PhotoPreviewWindow?
    private enum CodingKeys: String, CodingKey {
        case preDenoise, grainPercent, grainSeed, sharpen, crop
    }

    public init() {}

    public var hasFinishing: Bool { grainPercent > 0 || sharpen != .off }
    public var isActive: Bool { preDenoise != .off || hasFinishing || crop.isActive || preview != nil }

    public var validationIssue: String? {
        guard (0...100).contains(grainPercent) else { return "自然微颗粒强度必须在 0%–100% 之间" }
        guard Self.seedRange.contains(grainSeed) else { return "微颗粒种子必须是 0–4294967295 之间的整数" }
        return crop.validationIssue
    }

    public var summary: String {
        var parts = [String]()
        if crop.isActive { parts.append(crop.summary) }
        if preDenoise != .off { parts.append("降噪去块 \(preDenoise.title)") }
        if sharpen != .off { parts.append("锐化 \(sharpen.title)") }
        if grainPercent > 0 { parts.append("微颗粒 \(grainPercent)%（种子 \(grainSeed)）") }
        return parts.joined(separator: " · ")
    }
}
