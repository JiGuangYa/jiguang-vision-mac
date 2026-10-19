import AppKit
import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runDisplayFitTests(into failures: inout [String]) async {
        let target = DisplayTarget.presets[0]
        let textTarget = DisplayTarget(width: 4096, height: 2304, name: "测试显示器")
        check(textTarget.pixelSizeText == "4096×2304", "显示器像素尺寸文本不含千位分隔符", into: &failures)
        let textPlan = ImageTargetPlan.plan(sourceWidth: 2048, sourceHeight: 1152,
            sizing: .display(DisplayTarget(width: 4096, height: 4096, name: "测试边界"), .fit), scale: 2)
        check(textPlan.pixelSizeText == "4096×2304", "规划尺寸文本使用最终像素且不含千位分隔符", into: &failures)
        func plan(_ width: Int, _ height: Int, _ fit: DisplayFit = .fill) -> ImageTargetPlan {
            ImageTargetPlan.plan(sourceWidth: width, sourceHeight: height, sizing: .display(target, fit), scale: 3)
        }
        check(plan(1920, 1080).sourceCrop == nil, "显示器同宽高比不裁切", into: &failures)
        let crop = plan(1920, 1200)
        check(crop.sourceCrop == PixelRect(x: 0, y: 60, width: 1920, height: 1080)
              && crop.normalizedSourceRegion == CGRect(x: 0, y: 0.05, width: 1, height: 0.9),
              "显示器填满使用居中整数像素裁切并共享预览区域", into: &failures)
        check(plan(1920, 1200, .fit).finalWidth == 3456 && plan(1920, 1200, .fit).finalHeight == 2160
              && plan(1920, 1200, .fit).sourceCrop == nil, "显示器完整保留按比例缩放", into: &failures)
        check(plan(6000, 4000).requestedScale == nil && !plan(6000, 4000).exceedsModel,
              "大图覆盖目标时跳过 AI", into: &failures)
        check(plan(1400, 900).requestedScale == 4 && !plan(1400, 900).exceedsModel
              && plan(1920, 1200).requestedScale == 2 && plan(800, 600).requestedScale == 4
              && plan(800, 600).exceedsModel, "显示器挑选最小够用 2/4 倍并标记超出模型", into: &failures)
        let portrait = ImageTargetPlan.plan(sourceWidth: 1200, sourceHeight: 1920,
            sizing: .display(DisplayTarget(width: 1080, height: 1920, name: "竖屏"), .fill), scale: 2)
        check(portrait.sourceCrop == PixelRect(x: 60, y: 0, width: 1080, height: 1920)
              && portrait.requestedScale == nil, "竖屏按正确方向裁切", into: &failures)
        for width in [1, 31, 800, 1920] {
            for height in [1, 63, 1200, 3000] {
                for scale in [2, 3, 4] {
                    let value = ImageTargetPlan.plan(sourceWidth: width, sourceHeight: height, sizing: .scale, scale: scale)
                    check(value.finalWidth == width * scale && value.finalHeight == height * scale
                          && value.requestedScale == scale && value.sourceCrop == nil && !value.exceedsModel,
                          "按倍率保持旧公式 \(width)×\(height) @\(scale)", into: &failures)
                }
            }
        }
        for model in UpscaleModel.allCases {
            check([2, 4].allSatisfy { [2, 4].contains(model.inferenceScale(for: $0)) },
                  "适配显示器 \(model.rawValue) 推理仅为 2/4 倍", into: &failures)
        }
        check(ImageOutputSizing.display(target, .fill).fileSuffix(scale: 2) == "3840x2160"
              && ImageOutputSizing.display(target, .fit).fileSuffix(scale: 2) == "fit3840x2160"
              && ImageOutputSizing.scale.fileSuffix(scale: 3) == "3x", "输出后缀区分倍率、填满和完整保留", into: &failures)
        for edge in [-1, 0, 32769, Int.max] {
            var options = ProcessingOptions(imageOutputSizing: .display(DisplayTarget(width: edge, height: 1080, name: "无效"), .fill))
            check(options.validationIssue(for: .imageUpscale) != nil, "拒绝非法目标宽度 \(edge)", into: &failures)
            options.imageOutputSizing = .display(DisplayTarget(width: 1080, height: edge, name: "无效"), .fit)
            check(options.validationIssue(for: .imageUpscale) != nil, "拒绝非法目标高度 \(edge)", into: &failures)
        }
        var options = ProcessingOptions(imageEngine: .generative, imageOutputSizing: .display(target, .fill))
        check(options.validationIssue(for: .imageUpscale) == "适配显示器目前仅支持忠实超分", "拒绝生成式适配显示器", into: &failures)
        options.imageEngine = .faithful
        options.imageAIStrength = 0.25
        check(options.validationIssue(for: .imageUpscale) == "适配显示器暂不能与低 AI 感预设或文字保护同时使用", "拒绝融合与显示器同时使用", into: &failures)
        options.imageAIStrength = 1; options.protectImageText = true
        check(options.validationIssue(for: .imageUpscale) != nil && options.validationIssue(for: .videoUpscale) == nil,
              "文字保护不能配显示器，视频不受图片设置影响", into: &failures)
        options.protectImageText = false
        options.imageProtectionSelections = [ImageProtectionSelection(input: URL(fileURLWithPath: "/tmp/jgv-phase3/manual.png"),
            sourceSHA256: String(repeating: "a", count: 64), rectangles: [ImageProtectionRectangle(x: 0, y: 0, width: 0.5, height: 0.5)])]
        check(options.validationIssue(for: .imageUpscale) == "适配显示器暂不能与低 AI 感预设或文字保护同时使用",
              "拒绝手动保护框与显示器同时使用", into: &failures)
        do {
            let old = ProcessingOptions(imageOutputFormat: .jpeg, imageOutputQuality: .maximum, scale: 3, model: .photoFast)
            var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
            object.removeValue(forKey: "imageOutputSizing")
            let decoded = try JSONDecoder().decode(ProcessingOptions.self, from: JSONSerialization.data(withJSONObject: object))
            check(decoded == old && decoded.imageOutputSizing == .scale, "旧设置及锁定续跑选项解码逐字段保持一致", into: &failures)
            let session = PendingProcessingSession(mode: .imageUpscale, options: old,
                remainingInputs: [URL(fileURLWithPath: "/tmp/jgv-phase3/remaining.png")],
                completedOutputs: [URL(fileURLWithPath: "/tmp/jgv-phase3/done.jpg")])
            var sessionJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as! [String: Any]
            sessionJSON["options"] = object
            let restored = try JSONDecoder().decode(PendingProcessingSession.self, from: JSONSerialization.data(withJSONObject: sessionJSON))
            check(restored == session && restored.matchesPreparedResume(mode: .imageUpscale, options: old, remainingInputs: session.remainingInputs),
                  "旧恢复基线锁定选项和队列完全不变", into: &failures)
            let settings = SavedAppSettings(mode: .imageUpscale, options: old)
            var settingsJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as! [String: Any]
            settingsJSON["options"] = object
            check(try JSONDecoder().decode(SavedAppSettings.self, from: JSONSerialization.data(withJSONObject: settingsJSON)) == settings,
                  "旧 AppSettings 外层解码保持原设置", into: &failures)
            for broken: Any in [NSNull(), "unknown", 42, ["kind": "future"], ["kind": "display", "target": ["width": 0]], ["kind": "display", "target": ["width": 0, "height": 1080, "name": "bad"], "fit": "fill"], ["kind": "display", "fit": "broken"]] {
                object["imageOutputSizing"] = broken
                let value = try JSONDecoder().decode(ProcessingOptions.self, from: JSONSerialization.data(withJSONObject: object))
                check(value == old, "损坏或未知 sizing 回退按倍率，保留其他选项", into: &failures)
            }
            for fit in DisplayFit.allCases {
                let saved = ProcessingOptions(imageOutputSizing: .display(DisplayTarget(width: 1234, height: 987,
                    name: "不应出现在诊断的显示器", displayUUID: "private-display-id"), fit))
                let decoded = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(saved))
                check(saved == decoded, "显示器选项可持久化 \(fit.rawValue)", into: &failures)
                check(!saved.imageOutputSizing.diagnosticSummary.contains("private")
                      && !saved.imageOutputSizing.diagnosticSummary.contains("不应"), "尺寸诊断不暴露名称或 UUID", into: &failures)
                let snapshot = DiagnosticPrivacy.makeSnapshot(applicationVersion: "test", applicationBuild: "0",
                    operatingSystem: "test", mode: .imageUpscale, options: saved, isProcessing: false, isScanning: false,
                    inputSummary: DiagnosticPrivacy.summarizeInputs([]), completedOutputCount: 0, failureMessages: [],
                    toolStatus: ToolchainStatus(ffmpeg: nil, ffprobe: nil, realESRGAN: nil, realESRGANModels: nil, rife: nil, rifeModel: nil),
                    bundleResourceURL: nil, interruptedRemainingCount: 0, interruptedCompletedCount: 0, recoveryWarningCount: 0, logLineCount: 0)
                let report = DiagnosticPrivacy.redactedReport(from: snapshot)
                check(report.contains("1234×987") && !report.contains("不应出现在诊断的显示器") && !report.contains("private-display-id"),
                      "实际脱敏报告仅包含显示器尺寸和适配方式", into: &failures)
                let suggested = MediaProcessor().suggestedOutputURL(for: URL(fileURLWithPath: "/tmp/source.png"), mode: .imageUpscale, options: saved)
                check(suggested.lastPathComponent == "source-AI-\(fit == .fit ? "fit" : "")1234x987.png", "建议文件名使用目标后缀", into: &failures)
            }
            try await checkDisplayCropPixels(into: &failures)
        } catch { failures.append("适配显示器自检异常：\(error)") }
    }

    private static func checkDisplayCropPixels(into failures: inout [String]) async throws {
        let root = URL(fileURLWithPath: "/tmp/jgv-phase3/selftest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("orientation6.tiff")
        let normalized = root.appendingPathComponent("normalized.png")
        let cropped = root.appendingPathComponent("cropped.png")
        let output = root.appendingPathComponent("scaled.png")
        let context = CGContext(data: nil, width: 120, height: 192, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0, green: 1, blue: 0, alpha: 0.5))
        context.fill(CGRect(x: 0, y: 0, width: 120, height: 192))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 6, height: 192))
        context.fill(CGRect(x: 114, y: 0, width: 6, height: 192))
        let destination = CGImageDestinationCreateWithURL(source as CFURL, "public.tiff" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: 6] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("写入 EXIF 夹具失败") }
        try ImageQualityAuditor.writeOrientationNormalizedPNG(from: source, to: normalized)
        let size = try ImageQualityAuditor.orientedPixelSize(at: normalized)
        let plan = ImageTargetPlan.plan(sourceWidth: size.width, sourceHeight: size.height,
            sizing: .display(DisplayTarget(width: 96, height: 54, name: "测试"), .fill), scale: 2)
        check(size.width == 192 && size.height == 120 && plan.sourceCrop == PixelRect(x: 0, y: 6, width: 192, height: 108),
              "EXIF 6 先转正再计算裁切", into: &failures)
        try plan.writeCroppedPNG(from: normalized, to: cropped)
        let imageSource = CGImageSourceCreateWithURL(cropped as CFURL, nil)!
        let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil)!
        let sample = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        sample.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = sample.data!.assumingMemoryBound(to: UInt8.self)
        let allGreen = (0..<(image.width * image.height)).allSatisfy { bytes[$0 * 4] == 0 && bytes[$0 * 4 + 1] > 100 && bytes[$0 * 4 + 2] == 0 }
        check(allGreen && image.width == 192 && image.height == 108, "转正后裁去红色边缘，像素保留区域正确", into: &failures)
        if let ffmpeg = ToolLocator.discover().ffmpeg {
            try await MediaProcessor().resizeDisplayImage(cropped, to: output, plan: plan, ffmpeg: ffmpeg, progress: { _ in })
            try ImageOutputEncoder.validateEncoded(output, expectedWidth: 96, expectedHeight: 54, expectsAlpha: true)
            let alphaBitmap = NSBitmapImageRep(data: try Data(contentsOf: output))!
            check(try ImageOutputEncoder.hasTransparentPixels(at: output)
                  && alphaBitmap.samplesPerPixel == 4 && alphaBitmap.hasAlpha
                  && (0.49...0.51).contains(alphaBitmap.colorAt(x: 48, y: 27)!.alphaComponent),
                  "Lanczos 精确缩放保留 RGBA 通道和半透明像素值", into: &failures)

            let rgbInput = root.appendingPathComponent("rgb.png")
            let rgbOutput = root.appendingPathComponent("rgb-scaled.png")
            var rgbBytes = [UInt8]()
            for y in 0..<108 {
                for x in 0..<192 { rgbBytes.append(contentsOf: [UInt8(x), UInt8(y), 64]) }
            }
            let rgbImage = CGImage(width: 192, height: 108, bitsPerComponent: 8, bitsPerPixel: 24,
                bytesPerRow: 192 * 3, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: CGDataProvider(data: Data(rgbBytes) as CFData)!, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent)!
            let rgbDestination = CGImageDestinationCreateWithURL(rgbInput as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(rgbDestination, rgbImage, nil)
            guard CGImageDestinationFinalize(rgbDestination) else { throw ProcessorError.invalidMedia("写入 RGB 夹具失败") }
            try await MediaProcessor().resizeDisplayImage(rgbInput, to: rgbOutput, plan: plan, ffmpeg: ffmpeg, progress: { _ in })
            try ImageOutputEncoder.validateEncoded(rgbOutput, expectedWidth: 96, expectedHeight: 54, expectsAlpha: false)
            let inputBitmap = NSBitmapImageRep(data: try Data(contentsOf: rgbInput))!
            let outputBitmap = NSBitmapImageRep(data: try Data(contentsOf: rgbOutput))!
            check(inputBitmap.samplesPerPixel == 3 && !inputBitmap.hasAlpha
                  && outputBitmap.samplesPerPixel == 3 && !outputBitmap.hasAlpha,
                  "Lanczos 缩放 RGB 输入后仍为三通道，不添加 alpha", into: &failures)
        } else {
            print("跳过适配显示器 FFmpeg alpha 自检：未安装 FFmpeg")
        }
    }
}
