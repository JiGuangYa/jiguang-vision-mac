import Foundation

public enum VisualContentFamily: String, Codable, Sendable {
    case photo
    case illustration

    public var title: String {
        switch self {
        case .photo: return "真实照片"
        case .illustration: return "漫画 / 插画"
        }
    }
}

public extension UpscaleModel {
    var contentFamily: VisualContentFamily {
        switch self {
        case .general, .fidelity, .photoFast: return .photo
        case .anime, .animeDetailed: return .illustration
        }
    }
}

public struct VisualClassificationObservation: Sendable, Equatable {
    public let identifier: String
    public let confidence: Double

    public init(identifier: String, confidence: Double) {
        self.identifier = identifier
        self.confidence = confidence
    }
}

public struct ModelRecommendationDecision: Sendable, Equatable {
    public let family: VisualContentFamily
    public let recommendedModel: UpscaleModel
    public let confidence: Double
    public let analyzedCount: Int
    public let matchingCount: Int
    public let evidence: [String]
    public let reason: String

    public init(
        family: VisualContentFamily,
        recommendedModel: UpscaleModel,
        confidence: Double,
        analyzedCount: Int,
        matchingCount: Int,
        evidence: [String],
        reason: String
    ) {
        self.family = family
        self.recommendedModel = recommendedModel
        self.confidence = confidence
        self.analyzedCount = analyzedCount
        self.matchingCount = matchingCount
        self.evidence = evidence
        self.reason = reason
    }

    public func isCompatible(with model: UpscaleModel) -> Bool {
        model.contentFamily == family
    }

    public var confidenceTitle: String {
        if confidence >= 0.78 { return "高置信度" }
        if confidence >= 0.58 { return "中置信度" }
        return "低置信度"
    }
}

public enum ModelRecommendationEngine {
    private static let illustrationLabels: Set<String> = [
        "art", "painting", "illustration", "illustrations", "drawing", "cartoon",
        "anime", "manga", "comic", "sketch", "graphic_design", "computer_graphics",
        "digital_art", "poster", "videogame"
    ]

    /// Combines up to a few independent Vision classifications. This is deliberately
    /// advisory: a weak single-image result is exposed as low/medium confidence and
    /// never changes processing options without an explicit user action.
    public static func decide(
        samples: [[VisualClassificationObservation]],
        expectsImages: Bool
    ) -> ModelRecommendationDecision? {
        let usableSamples = samples.filter { !$0.isEmpty }
        guard !usableSamples.isEmpty else { return nil }

        let artMatches = usableSamples.map { sample in
            sample
                .filter { illustrationLabels.contains(normalize($0.identifier)) }
                .max { $0.confidence < $1.confidence }
        }
        let scores = artMatches.map { $0?.confidence ?? 0 }
        let matchingCount = scores.filter { $0 >= 0.09 }.count
        let coverage = Double(matchingCount) / Double(usableSamples.count)
        let averageScore = scores.reduce(0, +) / Double(scores.count)
        let maximumScore = scores.max() ?? 0
        let isIllustration = coverage >= 0.5 || maximumScore >= 0.45

        var bestByLabel: [String: Double] = [:]
        for sample in usableSamples {
            for observation in sample {
                let label = normalize(observation.identifier)
                guard illustrationLabels.contains(label) else { continue }
                bestByLabel[label] = max(bestByLabel[label] ?? 0, observation.confidence)
            }
        }
        let evidence = bestByLabel
            .sorted { lhs, rhs in lhs.value > rhs.value }
            .prefix(3)
            .map { "\(displayName(for: $0.key)) \(Int(($0.value * 100).rounded()))%" }

        if isIllustration {
            let confidence = min(0.98, 0.42 + coverage * 0.25 + averageScore * 0.45)
            let model: UpscaleModel = expectsImages ? .animeDetailed : .anime
            let reason = "抽样 \(usableSamples.count) 个素材，\(matchingCount) 个检测到插画特征" +
                (evidence.isEmpty ? "。" : "（\(evidence.joined(separator: "、"))）。")
            return ModelRecommendationDecision(
                family: .illustration,
                recommendedModel: model,
                confidence: confidence,
                analyzedCount: usableSamples.count,
                matchingCount: matchingCount,
                evidence: evidence,
                reason: reason
            )
        }

        let confidence = min(0.90, 0.56 + (1 - maximumScore) * 0.24)
        return ModelRecommendationDecision(
            family: .photo,
            recommendedModel: .general,
            confidence: confidence,
            analyzedCount: usableSamples.count,
            matchingCount: matchingCount,
            evidence: evidence,
            reason: "抽样 \(usableSamples.count) 个素材，未检测到稳定的漫画或插画特征；建议从照片模型开始。"
        )
    }

    private static func normalize(_ identifier: String) -> String {
        identifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func displayName(for identifier: String) -> String {
        switch identifier {
        case "art": return "艺术"
        case "painting": return "绘画"
        case "illustration", "illustrations": return "插画"
        case "drawing": return "线稿"
        case "cartoon": return "卡通"
        case "anime": return "动漫"
        case "manga", "comic": return "漫画"
        case "sketch": return "素描"
        case "graphic_design": return "平面设计"
        case "computer_graphics": return "电脑绘图"
        case "digital_art": return "数字艺术"
        case "poster": return "海报"
        case "videogame": return "游戏画面"
        default: return identifier.replacingOccurrences(of: "_", with: " ")
        }
    }
}
