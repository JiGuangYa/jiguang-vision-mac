import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runImageOutputFormatTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-output-formats-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let opaque = root.appendingPathComponent("opaque.png")
            let transparent = root.appendingPathComponent("transparent.png")
            try writeOutputFormatFixture(to: opaque, transparent: false)
            try writeOutputFormatFixture(to: transparent, transparent: true)
            let png = try ImageOutputEncoder.encode(stagedPNG: opaque, into: root, format: .png, quality: .standard)
            check(try png.url == opaque && Data(contentsOf: png.url) == Data(contentsOf: opaque),
                  "PNG 直接复用暂存文件，逐字节不变", into: &failures)
            // A missing URL proves the processing wrapper does not read pixels,
            // inspect alpha, or run an extra validation pass for default PNG.
            let unreadable = root.appendingPathComponent("not-created.png")
            let passthrough = try await MediaProcessor().encodeImageOutput(
                unreadable, in: root, options: ProcessingOptions(),
                expectedWidth: 64, expectedHeight: 48, input: unreadable, ffmpeg: nil, progress: { _ in }
            )
            check(passthrough.url == unreadable && passthrough.format == .png
                  && passthrough.sourceHasTransparentPixels == nil,
                  "默认 PNG 在任何解码或 alpha 扫描之前返回暂存 URL", into: &failures)
            let cancelledProcessor = MediaProcessor()
            cancelledProcessor.cancel()
            var cancelled = false
            do {
                _ = try await cancelledProcessor.encodeImageOutput(
                    unreadable, in: root, options: ProcessingOptions(),
                    expectedWidth: 64, expectedHeight: 48, input: unreadable, ffmpeg: nil, progress: { _ in }
                )
            } catch ProcessorError.cancelled { cancelled = true }
            check(cancelled, "PNG 快速返回仍执行取消检查", into: &failures)
            let rgb = root.appendingPathComponent("rgb.png")
            try writeOutputFormatFixture(to: rgb, transparent: false, hasAlphaChannel: false)
            let rgbSource = CGImageSourceCreateWithURL(rgb as CFURL, nil)!
            let rgbImage = CGImageSourceCreateImageAtIndex(rgbSource, 0, nil)!
            let rgbJPEG = try ImageOutputEncoder.encode(stagedPNG: rgb, into: root, format: .jpeg, quality: .high)
            try ImageOutputEncoder.validateEncoded(rgbJPEG.url, expectedWidth: 64, expectedHeight: 48, expectsAlpha: false)
            check([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(rgbImage.alphaInfo)
                  && rgbJPEG.sourceHasTransparentPixels == false && rgbJPEG.format == .jpeg,
                  "无 alpha 通道的 RGB PNG 使用不透明分支并正常写出 JPEG", into: &failures)
            // FFmpeg writes JPEG XL; `runAnimatedImageTests` covers it.
            let systemFormats = ImageOutputFormat.available.filter { $0 != .jpegXL }
            for format in systemFormats {
                for quality in ImageOutputQuality.allCases {
                    guard let encoded = try encodeOutputFormatFixture(
                        opaque, into: root, format: format, quality: quality
                    ) else { continue }
                    try ImageOutputEncoder.validateEncoded(encoded.url, expectedWidth: 64, expectedHeight: 48, expectsAlpha: false)
                    let source = CGImageSourceCreateWithURL(encoded.url as CFURL, nil)!
                    let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
                    check(encoded.format == format && encoded.url.pathExtension == format.fileExtension
                          && !encoded.fellBackToPNGForTransparency
                          && encoded.sourceHasTransparentPixels == (format == .png ? nil : false),
                          "\(format.rawValue) / \(quality.rawValue) 完整解码、尺寸与扩展名正确（不透明 RGBA 不回退）", into: &failures)
                    if format.isLossy {
                        check(properties?[kCGImagePropertyProfileName] != nil
                              && !ImageQualityAuditor.hasNonSRGBColorProfile(at: encoded.url),
                              "\(format.rawValue) / \(quality.rawValue) 嵌入 sRGB 配置文件", into: &failures)
                    }
                }
            }
            let fallback = try ImageOutputEncoder.encode(stagedPNG: transparent, into: root, format: .jpeg, quality: .high)
            try ImageOutputEncoder.validateEncoded(fallback.url, expectedWidth: 64, expectedHeight: 48, expectsAlpha: true)
            check(try fallback.format == .png && fallback.fellBackToPNGForTransparency
                  && fallback.sourceHasTransparentPixels == true
                  && Data(contentsOf: fallback.url) == Data(contentsOf: transparent),
                  "真正含透明像素的 JPEG 请求回退原始 PNG，alpha 与字节均保留", into: &failures)
            for format in systemFormats where format.isLossy && format.supportsAlpha {
                guard let encoded = try encodeOutputFormatFixture(
                    transparent, into: root, format: format, quality: .high
                ) else { continue }
                check(encoded.sourceHasTransparentPixels == true, "\(format.rawValue) 返回源图实际透明度", into: &failures)
                let preservesAlpha = try ImageOutputEncoder.hasTransparentPixels(at: encoded.url)
                if preservesAlpha {
                    try ImageOutputEncoder.validateEncoded(encoded.url, expectedWidth: 64, expectedHeight: 48, expectsAlpha: true)
                    let original = try outputFormatPixels(at: transparent)
                    let decoded = try outputFormatPixels(at: encoded.url)
                    check(abs(Int(original[3]) - Int(decoded[3])) <= 8 && decoded[(32 * 4) + 3] >= 247,
                          "本机 \(format.rawValue) ImageIO 编码保留半透明与不透明区域", into: &failures)
                } else {
                    check(outputFormatValidationFails(encoded.url, width: 64, height: 48, alpha: true),
                          "本机 \(format.rawValue) ImageIO 不保留 alpha：验收明确拒绝提交", into: &failures)
                }
            }
            check(outputFormatValidationFails(opaque, width: 65, height: 48, alpha: false)
                  && outputFormatValidationFails(opaque, width: 64, height: 48, alpha: true),
                  "编码验收拒绝错误尺寸与丢失透明度", into: &failures)
            let disguised = root.appendingPathComponent("disguised.jpg")
            try FileManager.default.copyItem(at: opaque, to: disguised)
            let truncated = root.appendingPathComponent("truncated.png")
            try Data(Data(contentsOf: opaque).prefix(80)).write(to: truncated)
            check(outputFormatValidationFails(disguised, width: 64, height: 48, alpha: false)
                  && outputFormatValidationFails(truncated, width: 64, height: 48, alpha: false),
                  "编码验收拒绝扩展名伪装与截断文件", into: &failures)

            for type in ["png", "jpeg"] {
                let p3 = root.appendingPathComponent("p3.\(type == "jpeg" ? "jpg" : type)")
                let normalized = root.appendingPathComponent("srgb-\(type).png")
                try writeOutputFormatFixture(to: p3, transparent: type == "png", p3: true, type: "public.\(type)")
                let original = try outputFormatPixels(at: p3)
                check(MediaProcessor.requiresNormalizedImageInput(p3, orientation: 1),
                      "方向为 1 的 Display P3 \(type) 进入单张与批量共用的规范化分支", into: &failures)
                try ImageQualityAuditor.writeOrientationNormalizedPNG(from: p3, to: normalized)
                let converted = try outputFormatPixels(at: normalized)
                // Compare an opaque pixel, independently rendered by Core Graphics.
                let offset = 32 * 4
                check((0..<4).allSatisfy { abs(Int(original[offset + $0]) - Int(converted[offset + $0])) <= 2 }
                      && !ImageQualityAuditor.hasNonSRGBColorProfile(at: normalized)
                      && !MediaProcessor.requiresNormalizedImageInput(normalized, orientation: 1),
                      "Display P3 \(type) 真正转换 sRGB，颜色与色彩管理参考值一致", into: &failures)
                if type == "png" {
                    check(try ImageOutputEncoder.hasTransparentPixels(at: normalized), "sRGB 规范化保留 alpha", into: &failures)
                } else {
                    check(zip(converted[offset..<(offset + 3)], [219, 96, 69]).allSatisfy { abs(Int($0.0) - $0.1) <= 5 },
                          "P3 (0.8, 0.4, 0.3) JPEG 转换接近 sRGB (219, 96, 69)", into: &failures)
                }
                let lossy = try ImageOutputEncoder.encode(stagedPNG: normalized, into: root, format: .jpeg, quality: .maximum)
                let pixels = try outputFormatPixels(at: lossy.url)
                check((0..<3).allSatisfy { abs(Int(original[offset + $0]) - Int(pixels[offset + $0])) <= 6 },
                      "P3 \(type) 规范化后编码没有二次转换或明显偏色", into: &failures)
            }
            check(!MediaProcessor.requiresNormalizedImageInput(opaque, orientation: 1)
                  && MediaProcessor.requiresNormalizedImageInput(opaque, orientation: 6),
                  "sRGB 正向图不重写，EXIF 旋转仍触发规范化", into: &failures)
            try checkVendorSRGBProfile(in: root, failures: &failures)
            try checkOutputFormatCompatibility(in: root, failures: &failures)
        } catch {
            check(false, "图片输出格式自检：\(error.localizedDescription)", into: &failures)
        }
    }

    /// Exercise the real encoder rather than inferring availability from a
    /// bitmap fixture with different alpha representation and quality settings.
    /// Only encoding errors are skipped; validation of a produced file must pass.
    private static func encodeOutputFormatFixture(
        _ input: URL, into root: URL, format: ImageOutputFormat, quality: ImageOutputQuality
    ) throws -> EncodedImageOutput? {
        do {
            return try ImageOutputEncoder.encode(stagedPNG: input, into: root, format: format, quality: quality)
        } catch let error as ProcessorError {
            print("跳过：\(format.rawValue) / \(quality.rawValue) / \(input.lastPathComponent) 编码不可用：\(error.localizedDescription)")
            return nil
        }
    }

    private static func checkVendorSRGBProfile(in root: URL, failures: inout [String]) throws {
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let appleICC = srgb.copyICCData() as Data? else {
            throw ProcessorError.invalidMedia("无法读取 sRGB 配置文件夹具")
        }
        // Keep the sRGB transform and description, but give this synthetic ICC
        // different manufacturer/creator headers and clear its old profile ID.
        var customICC = appleICC
        customICC.replaceSubrange(48..<52, with: Array("HP  ".utf8))
        customICC.replaceSubrange(80..<84, with: Array("JGV1".utf8))
        customICC.replaceSubrange(84..<100, with: Array(repeating: UInt8(0), count: 16))
        guard let customSpace = CGColorSpace(iccData: customICC as CFData) else {
            throw ProcessorError.invalidMedia("无法构造非 Apple sRGB 配置文件夹具")
        }
        let url = root.appendingPathComponent("vendor-srgb.jpg")
        try writeOutputFormatFixture(to: url, transparent: false, type: "public.jpeg", spaceOverride: customSpace)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = image.colorSpace,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            throw ProcessorError.invalidMedia("无法读回非 Apple sRGB JPEG 夹具")
        }
        check(properties[kCGImagePropertyProfileName] as? String == "sRGB IEC61966-2.1"
              && space.copyICCData() as Data? != appleICC && !CFEqual(space, srgb),
              "合成厂商 JPEG 的 sRGB 名称不变，但 ICC 数据和 CFEqual 均不同于 Apple", into: &failures)
        check(!ImageQualityAuditor.hasNonSRGBColorProfile(at: url)
              && !MediaProcessor.requiresNormalizedImageInput(url, orientation: 1),
              "名称包含 sRGB 的厂商 ICC 跳过规范化，保留单张与批量直接暂存路径", into: &failures)
    }

    private static func checkOutputFormatCompatibility(in root: URL, failures: inout [String]) throws {
        // Same pre-generative settings fixture as SettingsAndMediaSelfTests.
        let legacy = Data("{\"scale\":3,\"interpolationFactor\":2,\"model\":\"realesrgan-x4plus\",\"tileSize\":0,\"chunkStorageLimitGB\":6,\"useTTA\":false,\"videoCodec\":\"automatic\",\"videoQuality\":\"balanced\",\"preserveMetadata\":true}".utf8)
        let decoder = JSONDecoder()
        check(try decoder.decode(ProcessingOptions.self, from: legacy) == ProcessingOptions(scale: 3),
              "旧 ProcessingOptions JSON 逐字段保持旧行为，新增字段为 PNG / 高", into: &failures)
        let legacySettings = Data("{\"mode\":\"imageUpscale\",\"options\":\(String(decoding: legacy, as: UTF8.self))}".utf8)
        check(try decoder.decode(SavedAppSettings.self, from: legacySettings)
              == SavedAppSettings(mode: .imageUpscale, options: ProcessingOptions(scale: 3)),
              "旧 AppSettingsStore 存储格式逐字段兼容", into: &failures)
        var session = PendingProcessingSession(startedAt: Date(timeIntervalSince1970: 123), mode: .imageUpscale,
            options: ProcessingOptions(scale: 3), remainingInputs: [root.appendingPathComponent("a.png"), root.appendingPathComponent("b.png")])
        session.registerWorkDirectory(root.appendingPathComponent(".jgv-image-test"))
        session.markCompleted(input: root.appendingPathComponent("a.png"), output: root.appendingPathComponent("a-AI-3x.png"))
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as! [String: Any]
        json["options"] = try JSONSerialization.jsonObject(with: legacy)
        let baseline = try JSONSerialization.data(withJSONObject: json)
        check(try decoder.decode(PendingProcessingSession.self, from: baseline) == session,
              "旧续跑基线逐字段兼容，已完成输出和剩余输入顺序不变", into: &failures)
        let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("pending.json"))
        try baseline.write(to: store.fileURL)
        check(try store.load() == session, "恢复存储加载旧基线仍使用 PNG / 高", into: &failures)
        let remaining = root.appendingPathComponent("b.png")
        let completed = root.appendingPathComponent("b-AI-3x.png")
        try store.append([.completed(input: remaining, output: completed)], to: session.identifier)
        session.markCompleted(input: remaining, output: completed)
        check(try store.load() == session, "旧基线与增量 journal 回放不改变输出设置或顺序", into: &failures)
        let unknown = try decoder.decode(ProcessingOptions.self,
            from: Data("{\"imageOutputFormat\":\"future\",\"imageOutputQuality\":\"future\"}".utf8))
        check(unknown == ProcessingOptions(), "未知格式与质量回退 PNG / 高", into: &failures)
        let available = ImageOutputFormat.supportedFormats(typeIdentifiers: ["public.png", "public.heic", "public.jpeg"])
        var options = ProcessingOptions(imageOutputFormat: .avif)
        check(options.validationIssue(for: .imageUpscale, availableImageFormats: available)
              == "此 Mac 不支持 AVIF 编码，请改选 HEIC 或 PNG"
              && options.validationIssue(for: .videoUpscale, availableImageFormats: available) == nil,
              "注入不支持 AVIF 时仅拒绝图片任务", into: &failures)
        options.imageEngine = .generative
        check(options.validationIssue(for: .imageUpscale, availableImageFormats: available) != nil,
              "生成式路线同样验证 AVIF 编码能力", into: &failures)
        let processor = MediaProcessor()
        for format in ImageOutputFormat.allCases {
            for engine in [ImageProcessingEngine.faithful, .generative] {
                options.imageOutputFormat = format
                options.imageEngine = engine
                let suggested = processor.suggestedOutputURL(for: root.appendingPathComponent("a.png"), mode: .imageUpscale, options: options)
                check(suggested.lastPathComponent == "a-\(engine == .faithful ? "AI-2x" : "GenAI-4x").\(format.fileExtension)",
                      "\(engine.rawValue) 建议输出名使用 \(format.rawValue) 扩展名", into: &failures)
                options.imageOutputQuality = .maximum
                check(try decoder.decode(ProcessingOptions.self, from: JSONEncoder().encode(options)) == options,
                      "\(format.rawValue) 输出选项持久化往返", into: &failures)
            }
        }
    }

    private static func outputFormatValidationFails(_ url: URL, width: Int, height: Int, alpha: Bool) -> Bool {
        do {
            try ImageOutputEncoder.validateEncoded(url, expectedWidth: width, expectedHeight: height, expectsAlpha: alpha)
            return false
        } catch ProcessorError.outputValidationFailed { return true }
        catch { return false }
    }

    private static func outputFormatPixels(at url: URL) throws -> [UInt8] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { throw ProcessorError.invalidMedia("无法读取颜色夹具") }
        return try GenerativeImageProcessor.rgbaBytes(from: image, width: image.width, height: image.height, colorSpace: srgb)
    }

    static func writeOutputFormatFixture(
        to url: URL, transparent: Bool, p3: Bool = false, type: String = "public.png",
        spaceOverride: CGColorSpace? = nil, hasAlphaChannel: Bool = true
    ) throws {
        let space = spaceOverride ?? CGColorSpace(name: p3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        guard let context = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: (hasAlphaChannel ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue) else {
            throw ProcessorError.invalidMedia("无法创建格式夹具")
        }
        context.setFillColor(CGColor(colorSpace: space, components: [0.8, 0.4, 0.3, 1])!)
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        if transparent {
            context.clear(CGRect(x: 0, y: 0, width: 16, height: 48))
            context.setFillColor(CGColor(colorSpace: space, components: [0.8, 0.4, 0.3, 0.5])!)
            context.fill(CGRect(x: 0, y: 0, width: 16, height: 48))
        }
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法写入格式夹具")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("格式夹具写入失败") }
    }
}
