import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runImageQualityOptionsTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-quality-100%-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try checkImageCompressionRecipes(in: root, into: &failures)
            checkImageSizeEstimates(into: &failures)
            let input = root.appendingPathComponent("透明 100%.png")
            try writeOutputFormatFixture(to: input, transparent: true, p3: true)
            try checkSystemQualityExtremes(in: root, into: &failures)
            for compression in TIFFCompression.allCases {
                let recipe = ProcessingOptions(imageOutputFormat: .tiff, imageCompression: .init(tiff: compression))
                let output = try await MediaProcessor().encodeImageOutput(
                    input, in: root, options: recipe, expectedWidth: 64, expectedHeight: 48,
                    input: input, ffmpeg: nil, progress: { _ in }
                )
                let properties = ImageMetadata.sourceProperties(at: output.url)
                let tiff = properties?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                check(try tiff?[kCGImagePropertyTIFFCompression] as? Int == compression.tag
                      && properties?[kCGImagePropertyDepth] as? Int == 16
                      && (properties?[kCGImagePropertyProfileName] as? String)?.contains("P3") == true
                      && ImageOutputEncoder.hasTransparentPixels(at: output.url),
                      "16 位 TIFF 的 \(compression.title) 标签、P3 和透明像素", into: &failures)
            }
            try check16BitAlpha(into: &failures)
            for format in [ImageOutputFormat.webp, .jpegXL] where format.isAvailable {
                let recipe = ProcessingOptions(imageOutputFormat: format, imageCompression: .init(lossless: true))
                do {
                    _ = try await MediaProcessor().encodeImageOutput(
                        input, in: root, options: recipe, expectedWidth: 64, expectedHeight: 48,
                        input: input, ffmpeg: nil, progress: { _ in }
                    )
                    check(false, "缺少外部编码器必须拒绝 \(format.title)", into: &failures)
                } catch ProcessorError.missingTools {
                    check(true, "\(format.title) 外部编码器缺失时明确报错", into: &failures)
                }
                guard let ffmpeg = ToolLocator.discover().ffmpeg else { continue }
                for compression in [ImageCompression(qualityPercent: 60), .init(qualityPercent: 100), .init(lossless: true)] {
                    var options = recipe
                    options.imageCompression = compression
                    let encoded = try await MediaProcessor().encodeImageOutput(
                        input, in: root, options: options, expectedWidth: 64, expectedHeight: 48, input: input,
                        ffmpeg: ffmpeg, progress: { _ in }
                    )
                    check(try encoded.format == format && encoded.sourceHasTransparentPixels == true
                          && ImageOutputEncoder.hasTransparentPixels(at: encoded.url),
                          "\(format.title) 在质量端点及无损模式保留透明像素，路径含百分号", into: &failures)
                    if format == .webp {
                        let data = try Data(contentsOf: encoded.url)
                        let truncated = root.appendingPathComponent("short.webp")
                        try data.dropLast().write(to: truncated)
                        let succeeds = (try? ImageOutputEncoder.validateEncoded(
                            truncated, expectedWidth: 64, expectedHeight: 48, expectsAlpha: true)) != nil
                        check(!succeeds && data.starts(with: "RIFF".utf8) && data[8..<12].elementsEqual("WEBP".utf8)
                              && data.range(of: Data((compression.lossless ? "VP8L" : "VP8 ").utf8)) != nil,
                              "WebP 区分有损与无损签名并拒绝截断", into: &failures)
                    }
                }
            }
            let cancelled = MediaProcessor()
            cancelled.cancel()
            do {
                _ = try await cancelled.encodeImageOutput(
                    input, in: root, options: ProcessingOptions(imageOutputFormat: .webp),
                    expectedWidth: 64, expectedHeight: 48, input: input, ffmpeg: nil, progress: { _ in }
                )
                check(false, "取消后不得启动编码", into: &failures)
            } catch ProcessorError.cancelled {
                check(true, "取消检查先于外部编码器", into: &failures)
            }
        } catch {
            check(false, "图片质量和压缩自检：\(error.localizedDescription)", into: &failures)
        }
    }

    private static func checkImageCompressionRecipes(in root: URL, into failures: inout [String]) throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        for (preset, percent, distance) in [(ImageOutputQuality.standard, 80, 2.0), (.high, 90, 1.0), (.maximum, 97, 0.3)] {
            let data = Data(#"{"imageOutputFormat":"jpeg","imageOutputQuality":"\#(preset.rawValue)"}"#.utf8)
            let old = try decoder.decode(ProcessingOptions.self, from: data)
            check(old.imageCompression == ImageCompression() && old.imageCompression.percent(old.imageOutputQuality) == percent
                  && old.imageCompression.jpegXLDistance(old.imageOutputQuality) == distance,
                  "旧 \(preset.title) 档 JPEG 和 JPEG XL 参数不变", into: &failures)
        }
        let values = (60...100).map { ImageCompression(qualityPercent: $0).jpegXLDistance(.high) }
        check(zip(values, values.dropFirst()).allSatisfy { $0 > $1 && $1 > 0 }
              && ImageCompression(lossless: true).jpegXLDistance(.high) == 0,
              "JPEG XL 全部 41 个档位单调，只有无损开关使用零距离", into: &failures)
        check([59, 101].allSatisfy { ImageCompression(qualityPercent: $0).validationIssue(for: .jpeg) != nil }
              && ImageCompression(qualityPercent: 70).validationIssue(for: .png) != nil
              && ImageCompression(tiff: .zip).validationIssue(for: .webp) != nil
              && ProcessingOptions(imageOutputFormat: .webp).validationIssue(for: .imageUpscale, availableImageFormats: [.png]) != nil,
              "拒绝质量越界、选错编码器或无法解码的 WebP", into: &failures)
        let oversized = ProcessingOptions(imageOutputSizing: .longEdge(16_384), imageOutputFormat: .webp)
        check(oversized.imageCompressionIssue != nil
              && ImageOutputSizeEstimate(sourceWidth: 200, sourceHeight: 100, options: oversized) == nil,
              "已知超出 WebP 限制的目标不得启动推理或误报估算", into: &failures)
        for format in ImageOutputFormat.allCases {
            let supported = format == .webp || format == .jpegXL
            check((ImageCompression(lossless: true).validationIssue(for: format) == nil) == supported,
                  "\(format.title) 的无损选项与实际能力一致", into: &failures)
        }
        var options = ProcessingOptions(imageOutputFormat: .webp, imageOutputQuality: .maximum,
                                        imageCompression: .init(qualityPercent: 73, lossless: true))
        let settings = SavedAppSettings(mode: .imageUpscale, options: options)
        let pending = PendingProcessingSession(startedAt: Date(timeIntervalSince1970: 1), mode: .imageUpscale,
                                              options: options, remainingInputs: [root.appendingPathComponent("a.png")])
        let preset = ProcessingPreset(name: "无损压缩", mode: .imageUpscale, options: options)
        let file = root.appendingPathComponent("recipe.jgvpreset")
        let store = ProcessingPresetStore(fileURL: root.appendingPathComponent("library.json"))
        try store.export(preset, to: file)
        check(try decoder.decode(SavedAppSettings.self, from: encoder.encode(settings)) == settings
              && decoder.decode(PendingProcessingSession.self, from: encoder.encode(pending)) == pending
              && store.preset(fromReference: file.path).options == options,
              "高级质量在设置、恢复、严格预设中往返且不改变动图旧档", into: &failures)
        let invalid = try String(contentsOf: file, encoding: .utf8)
            .replacingOccurrences(of: #""qualityPercent":73"#, with: #""qualityPercent":59"#)
        try Data(invalid.utf8).write(to: file)
        check((try? store.preset(fromReference: file.path)) == nil, "严格预设拒绝越界的自定质量", into: &failures)
        options.selectImageOutputFormat(.jpeg)
        check(!options.imageCompression.lossless && options.imageCompression.qualityPercent == 73,
              "切换至 JPEG 清除无损并保留数值质量", into: &failures)
        options.selectImageOutputFormat(.tiff)
        check(options.imageCompression == ImageCompression(), "切换到 TIFF 恢复 LZW 并清除有损参数", into: &failures)
        let legacy = ProcessingPreset(name: "原始三档", mode: .imageUpscale, options: options)
        try store.export(legacy, to: file)
        check(try !String(contentsOf: file, encoding: .utf8).contains("imageCompression")
              && store.preset(fromReference: file.path).options == options,
              "未启用新选项的严格预设仍沿用原结构", into: &failures)
    }

    private static func checkImageSizeEstimates(into failures: inout [String]) {
        var options = ProcessingOptions(imageOutputFormat: .jpeg)
        func estimate() -> ImageOutputSizeEstimate? {
            ImageOutputSizeEstimate(sourceWidth: 3000, sourceHeight: 2000, options: options)
        }
        options.imageCompression.qualityPercent = 60
        let small = estimate()
        options.imageCompression.qualityPercent = 100
        let large = estimate()
        check(small?.width == 6000 && small?.height == 4000
              && (small?.bytes.upperBound ?? 0) < (large?.bytes.upperBound ?? 0)
              && (large?.rangeText.contains("MB") == true), "成品预估随质量变化，区间按目标像素计算", into: &failures)
        options.imageOutputSizing = .longEdge(900)
        options.selectImageOutputFormat(.tiff)
        options.imageCompression.tiff = .none
        let tiff = estimate()
        check(tiff?.height == 600 && tiff?.bytes.contains(900 * 600 * 6 + 5000) == true
              && tiff?.bytes.contains(900 * 600 * 8 + 5000) == true,
              "未压缩 TIFF 的区间覆盖 RGB16 和 RGBA16", into: &failures)
        options.imageEngine = .generative
        check(estimate()?.width == 12000 && ImageOutputSizeEstimate(sourceWidth: Int.max, sourceHeight: 2, options: options) == nil,
              "预估识别生成式固定四倍并拒绝溢出", into: &failures)
    }

    private static func checkSystemQualityExtremes(in root: URL, into failures: inout [String]) throws {
        let rgb = root.appendingPathComponent("quality.png")
        try writeOutputFormatFixture(to: rgb, transparent: false, hasAlphaChannel: false)
        for format in [ImageOutputFormat.jpeg, .heic, .avif] where format.isAvailable {
            for value in [60, 98, 99, 100] {
                let result = try ImageOutputEncoder.encode(stagedPNG: rgb, into: root, format: format, quality: .high,
                                                           compression: ImageCompression(qualityPercent: value))
                try ImageOutputEncoder.validateEncoded(result.url, expectedWidth: 64, expectedHeight: 48, expectsAlpha: false)
                check(result.format == format, "\(format.title) 质量 \(value)% 写入及完整解码", into: &failures)
                if format == .avif && value == 100 {
                    let truncated = root.appendingPathComponent("truncated.avif")
                    try Data(contentsOf: result.url).dropLast().write(to: truncated)
                    let succeeds = (try? ImageOutputEncoder.validateEncoded(
                        truncated, expectedWidth: 64, expectedHeight: 48, expectsAlpha: false)) != nil
                    check(!succeeds, "拒绝不完整的 AVIF 容器", into: &failures)
                }
            }
        }
    }

    private static func check16BitAlpha(into failures: inout [String]) throws {
        let bytes = Data([0, 0, 0, 0, 0, 0, 255, 254])
        guard let provider = CGDataProvider(data: bytes as CFData),
              let space = CGColorSpace(name: CGColorSpace.displayP3),
              let image = CGImage(width: 1, height: 1, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 8,
                                  space: space, bitmapInfo: [.byteOrder16Big, .init(rawValue: CGImageAlphaInfo.last.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ProcessorError.invalidMedia("无法构造 16 位透明度夹具") }
        check(try ImageOutputEncoder.containsTransparentPixels(image), "65534 的 alpha 不得降成不透明", into: &failures)
    }
}
