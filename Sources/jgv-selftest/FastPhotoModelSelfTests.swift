import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runFastPhotoModelTests(into failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-fast-photo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let processor = MediaProcessor()
            for model in UpscaleModel.allCases {
                for scale in 2...4 {
                    let inference = model.inferenceScale(for: scale)
                    let expectedScale = model == .anime ? scale : ([.fidelity, .photoFast].contains(model) && scale == 2 ? 2 : 4)
                    let expectedName = model == .photoFast
                        ? (scale == 2 ? "realesrgan-x2plus" : "realesr-general-wdn-x4v3")
                        : (model == .fidelity && scale == 2 ? "realesrgan-x2plus" : model.rawValue)
                    check(inference == expectedScale && model.engineModelName(forInferenceScale: inference) == expectedName,
                          "\(model.rawValue) \(scale)× 映射兼容", into: &failures)
                    let args = processor.realESRGANArguments(input: root, output: root, models: root,
                        options: ProcessingOptions(scale: scale, model: model), inferenceScale: inference)
                    func value(_ flag: String) -> String? { args.firstIndex(of: flag).map { args[$0 + 1] } }
                    check(value("-n") == expectedName && value("-s") == String(expectedScale),
                          "\(model.rawValue) \(scale)× 引擎参数", into: &failures)
                }
            }
            let options = ProcessingOptions(scale: 3, model: .photoFast)
            let roundTrip = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options))
            check(roundTrip == options && UpscaleModel(rawValue: "photo-fast") == .photoFast,
                  "照片快速 CLI 值及设置 Codable 往返", into: &failures)
            let oldJSON = #"{"scale":3,"interpolationFactor":2,"model":"realesrgan-x4plus","tileSize":0,"chunkStorageLimitGB":6,"useTTA":false,"videoCodec":"automatic","videoQuality":"balanced","preserveMetadata":true}"#
            let old = try JSONDecoder().decode(ProcessingOptions.self, from: Data(oldJSON.utf8))
            check(old == ProcessingOptions(scale: 3, model: .general), "旧 JSON 逐字段保持原有默认行为", into: &failures)
            let names = ["realesrgan-x2plus.bin", "realesrgan-x2plus.param",
                         "realesr-general-wdn-x4v3.bin", "realesr-general-wdn-x4v3.param"]
            check(Set(UpscaleModel.photoFast.requiredModelFilenames) == Set(names), "照片快速需要四个文件", into: &failures)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            check(!UpscaleModel.photoFast.isAvailable(in: root), "空模型目录不可用", into: &failures)
            for name in names { try Data().write(to: root.appendingPathComponent(name)) }
            check(UpscaleModel.photoFast.isAvailable(in: root), "照片快速模型文件齐全时可用", into: &failures)
            for name in names {
                let file = root.appendingPathComponent(name)
                try FileManager.default.removeItem(at: file)
                check(!UpscaleModel.photoFast.isAvailable(in: root), "缺少 \(name) 不可用", into: &failures)
                try Data().write(to: file)
            }
            check(UpscaleModel.photoFast.contentFamily == .photo, "照片快速兼容照片建议与局部比较", into: &failures)
            let decision = ModelRecommendationEngine.decide(
                samples: [[VisualClassificationObservation(identifier: "person", confidence: 0.99)]], expectsImages: true)
            check(decision?.recommendedModel == .general, "照片建议仍推荐原有模型", into: &failures)
            for scale in 2...4 {
                let fast = AIUpscaleCostKey(model: .photoFast, requestedScale: scale, usesTTA: false, usesCoreML: false)
                let normal = AIUpscaleCostKey(model: .general, requestedScale: scale, usesTTA: false, usesCoreML: false)
                let expected = VideoUpscaleEstimate.referenceSecondsPerInputMegapixel(for: normal) / (scale == 2 ? 3.2 : 16.4)
                check(abs(VideoUpscaleEstimate.referenceSecondsPerInputMegapixel(for: fast) - expected) < 0.0001,
                      "照片快速 \(scale)× 使用本项目实测比例估计", into: &failures)
            }
        } catch { failures.append("照片快速模型自检：\(error.localizedDescription)") }
    }
}
