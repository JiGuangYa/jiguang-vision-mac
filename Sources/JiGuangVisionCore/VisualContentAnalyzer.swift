import AVFoundation
import Foundation
import Vision

public enum VisualContentAnalyzer {
    public static func analyze(
        urls: [URL],
        expectsImages: Bool,
        sampleLimit: Int = 3
    ) async -> ModelRecommendationDecision? {
        let sampledURLs = Array(urls.prefix(max(1, sampleLimit)))
        guard !sampledURLs.isEmpty else { return nil }

        return await Task.detached(priority: .utility) { () -> ModelRecommendationDecision? in
            var orderedSamples = [[VisualClassificationObservation]?](
                repeating: nil,
                count: sampledURLs.count
            )
            await withTaskGroup(of: (Int, [VisualClassificationObservation]?).self) { group in
                for (index, url) in sampledURLs.enumerated() {
                    group.addTask {
                        guard !Task.isCancelled else { return (index, nil) }
                        let observations: [VisualClassificationObservation]?
                        if expectsImages {
                            observations = try? classifyImage(at: url)
                        } else {
                            observations = try? await classifyVideoFrame(at: url)
                        }
                        return (index, observations)
                    }
                }
                for await (index, observations) in group {
                    orderedSamples[index] = observations
                }
            }
            guard !Task.isCancelled else { return nil }
            let samples: [[VisualClassificationObservation]] = orderedSamples.compactMap { observations in
                guard let observations, !observations.isEmpty else { return nil }
                return observations
            }
            return ModelRecommendationEngine.decide(samples: samples, expectsImages: expectsImages)
        }.value
    }

    private static func classifyImage(at url: URL) throws -> [VisualClassificationObservation] {
        let request = VNClassifyImageRequest()
        try VNImageRequestHandler(url: url, options: [:]).perform([request])
        return observations(from: request)
    }

    private static func classifyVideoFrame(at url: URL) async throws -> [VisualClassificationObservation] {
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let seconds = duration.isFinite && duration > 0 ? min(2, max(0.1, duration * 0.2)) : 0.1
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        let generated = try await generator.image(
            at: CMTime(seconds: seconds, preferredTimescale: 600)
        )
        let image = generated.image
        let request = VNClassifyImageRequest()
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return observations(from: request)
    }

    private static func observations(from request: VNClassifyImageRequest) -> [VisualClassificationObservation] {
        (request.results ?? []).prefix(50).map {
            VisualClassificationObservation(identifier: $0.identifier, confidence: Double($0.confidence))
        }
    }
}
