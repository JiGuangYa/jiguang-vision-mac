import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers

extension SelfTest {
    static func runPhotoFidelityTests(into failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-fidelity-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            func fixture(_ alpha: UInt8, blue: Bool = false) throws -> CGImage {
                var bytes = [UInt8](repeating: 0, count: 24 * 24 * 4)
                for y in 0..<24 { for x in 0..<24 {
                    let i = (y * 24 + x) * 4
                    bytes[i + (blue ? 2 : (y < 12 ? 0 : 1))] = alpha
                    bytes[i + 3] = alpha
                } }
                let provider = CGDataProvider(data: Data(bytes) as CFData)!
                return CGImage(width: 24, height: 24, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 96,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            }
            func pixels(_ image: CGImage) -> [UInt8] {
                let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4))
            }
            let source = try fixture(255), ai = try fixture(255, blue: true)
            for layout in [CGImageAlphaInfo.premultipliedFirst, .premultipliedLast, .noneSkipFirst, .noneSkipLast] {
                guard let context = CGContext(data: nil, width: 17, height: 11, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: layout.rawValue) else {
                    throw CocoaError(.fileReadUnknown)
                }
                context.setFillColor(red: 0.75, green: 0.25, blue: 0.5, alpha: 0.6)
                context.fill(CGRect(x: 0, y: 0, width: 17, height: 11))
                guard let original = context.makeImage() else { throw CocoaError(.fileReadUnknown) }
                let output = try PhotoFidelityProcessor.compose(source: original, ai: original, strength: 1, rectangles: [])
                check(pixels(output) == pixels(original),
                      "默认字节序布局 \(layout.rawValue) 不交换颜色和透明通道", into: &failures)
            }
            do {
                _ = try PhotoFidelityProcessor.detectText(in: source, checkCancellation: { throw CancellationError() })
                check(false, "取消的文字检测不启动 Vision", into: &failures)
            } catch is CancellationError { check(true, "取消的文字检测不启动 Vision", into: &failures) }
            let baseline = try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 0, rectangles: [])
            let full = try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 1, rectangles: [])
            let mixed = pixels(try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 0.25, rectangles: []))
            check(pixels(baseline) == pixels(source), "0% AI 为原图插值，不添加模型细节", into: &failures)
            check(pixels(full) == pixels(ai), "100% AI 保留不透明模型结果", into: &failures)
            check(abs(Int(mixed[0]) - 191) <= 1 && abs(Int(mixed[2]) - 64) <= 1,
                  "25% AI 强度混合正确", into: &failures)
            let box = ImageProtectionRectangle(x: 0, y: 0, width: 1, height: 0.25)
            let protected = pixels(try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 1, rectangles: [box]))
            let base = pixels(baseline)
            check(Array(protected[0..<24 * 6 * 4]) == Array(base[0..<24 * 6 * 4]),
                  "左上坐标保护完整上方区域，内边界不羽化", into: &failures)
            check(protected[(23 * 24 + 12) * 4 + 2] == 255,
                  "保护框不错误镜像到底部", into: &failures)
            let hard = pixels(try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 1,
                rectangles: [box], featherRadius: 0))
            let soft = pixels(try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 1,
                rectangles: [box, box], featherRadius: 9))
            let edge = (6 * 24 + 12) * 4 + 2
            check(hard[edge] == 255 && protected[edge] == 51 && abs(Int(soft[edge]) - 25) <= 1
                  && soft[edge - 24 * 4] == 0, "关闭、默认和扩大羽化只影响保护区外部，叠加不重复融合", into: &failures)
            let face = PhotoFidelityProcessor.faceProtectionRect(CGRect(x: 0, y: 0.8, width: 0.4, height: 0.2))
            check(face?.isValid == true && face?.x == 0 && face?.y == 0 && (face?.width ?? 0) < 0.45,
                  "Vision 人脸框从左下原点映射到左上并裁去越界余量", into: &failures)
            let corner = PhotoFidelityProcessor.faceProtectionRect(CGRect(x: 0.8, y: 0, width: 0.2, height: 0.25))
            let invalid = ImageProtectionRectangle(x: 1.0000001, y: 0, width: 0.0000001, height: 1)
            check(corner?.isValid == true && abs((corner?.x ?? 0) - 0.78) < 0.00001
                  && abs((corner?.y ?? 0) - 0.715) < 0.00001 && !invalid.isValid
                  && PhotoFidelityProcessor.faceProtectionRect(CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)) == nil,
                  "右下人脸余量在图内截断，拒绝无穷大及画布外起点", into: &failures)
            do {
                _ = try PhotoFidelityProcessor.detectFaces(in: source, checkCancellation: { throw CancellationError() })
                check(false, "已取消的人脸检测不得继续", into: &failures)
            } catch is CancellationError { check(true, "人脸检测响应取消", into: &failures) }
            var draft = ImageProtectionHistory(regions: [box])
            let second = ImageProtectionRectangle(x: 0.2, y: 0.4, width: 0.5, height: 0.5)
            draft.put(second)
            draft.select(at: CGPoint(x: 0.9, y: 0.9))
            draft.deleteSelected()
            check(draft.selected == nil && draft.regions == [box, second],
                  "点击空白后取消选择，删除键不误删上次的区域", into: &failures)
            draft.select(at: CGPoint(x: 0.1, y: 0.1))
            draft.deleteSelected()
            check(draft.regions == [second], "点选后只移除选中保护框", into: &failures)
            draft.undo()
            check(draft.regions == [box, second] && draft.selected == box.id, "撤销恢复原顺序和选中项", into: &failures)
            draft.redo()
            draft.setRadius(64)
            draft.undo()
            check(draft.regions == [second] && draft.radius == 4 && draft.canRedo, "重做删除，撤销半径调整", into: &failures)
            draft.clear()
            check(draft.regions.isEmpty && !draft.canRedo, "新操作舍弃过期的重做记录", into: &failures)
            var sanitized = ImageProtectionHistory(regions: [box, invalid, box], radius: Int.max)
            sanitized.deleteSelected()
            sanitized.undo()
            check(sanitized.radius == 4 && sanitized.regions == [box] && sanitized.selected == box.id,
                  "异常草稿不生成重复或越界保护框", into: &failures)
            let fullDraft = (0..<33).map { index in
                ImageProtectionRectangle(x: Double(index) / 50, y: 0, width: 0.1, height: 0.25)
            }
            check(ImageProtectionHistory(regions: fullDraft).regions == Array(fullDraft.prefix(32)),
                  "载入草稿按顺序保留前 32 个有效且身份独立的区域", into: &failures)
            // Include a short final strip. Each AI row carries its own
            // value so a flipped or re-used conversion buffer cannot pass.
            let bandWidth = 17, bandHeight = 531
            var raw = [UInt8](repeating: 255, count: bandWidth * bandHeight * 4)
            for y in 0..<bandHeight {
                for x in 0..<bandWidth {
                    let i = (y * bandWidth + x) * 4
                    raw[i] = UInt8(y % 251)
                    raw[i + 1] = UInt8((y + x) % 253)
                    raw[i + 2] = UInt8(x)
                }
            }
            let bands = CGImage(width: bandWidth, height: bandHeight, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: bandWidth * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: CGDataProvider(data: Data(raw) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
            let bandResult = try PhotoFidelityProcessor.compose(source: source, ai: bands, strength: 1, rectangles: [])
            let band16Result = try PhotoFidelityProcessor.compose16Bit(source: source, ai: bands, strength: 1, rectangles: [])
            check(pixels(bandResult) == raw && pixels(band16Result) == raw,
                  "分带复用保持全图逐行像素、垂直方向、奇数宽和末段不足整带的 8/16 位值", into: &failures)
            let converted = try PhotoFidelityProcessor.compose(source: band16Result, ai: band16Result,
                                                               strength: 0.5, rectangles: [])
            check(pixels(converted) == raw, "原图和模型从 16 位分带回到 8 位保持所有像素", into: &failures)
            let highBytes = (band16Result.dataProvider!.data! as Data).withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            check(highBytes == raw.map { UInt16($0) * 257 }, "8 位模型像素在 16 位融合中按全范围精确扩展", into: &failures)
            let feather64 = pixels(try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 1,
                rectangles: [box, box], featherRadius: 64))
            check(feather64[2] == 0 && feather64[edge] > 0 && feather64[edge] < feather64[edge + 96],
                  "最大羽化半径支持重叠和画布外截断", into: &failures)
            let transparent = try fixture(128)
            let mixed16 = try PhotoFidelityProcessor.compose16Bit(
                source: transparent, ai: ai, strength: 0.25, rectangles: [box]
            )
            guard let data16 = mixed16.dataProvider?.data else { throw CocoaError(.fileReadUnknown) }
            let samples = (data16 as Data).withUnsafeBytes { Array($0.bindMemory(to: UInt16.self)) }
            let sourceAlpha = 128 * 257
            let exact = (0..<24).allSatisfy { y in
                let distance = min(5, max(0, y - 5))
                let weight = 1024 * distance / 5
                let base = UInt16((sourceAlpha * (4096 - weight) + 2048) / 4096)
                let blue = UInt16((sourceAlpha * weight + 2048) / 4096)
                return (0..<24).allSatisfy { x in
                    let i = (y * 24 + x) * 4
                    return samples[i + (y < 12 ? 0 : 1)] == base && samples[i + 2] == blue
                        && samples[i + 3] == sourceAlpha
                }
            }
            check(exact, "16 位并行融合逐样本保留保护框、羽化、取整和原始 alpha", into: &failures)
            do {
                _ = try PhotoFidelityProcessor.compose16Bit(source: source, ai: ai, strength: 1, rectangles: [],
                    checkCancellation: { throw CancellationError() })
                check(false, "16 位融合响应取消", into: &failures)
            } catch is CancellationError { check(true, "16 位融合响应取消", into: &failures) }
            let alpha = pixels(try PhotoFidelityProcessor.compose(source: transparent, ai: ai, strength: 1, rectangles: []))
            check(stride(from: 3, to: alpha.count, by: 4).allSatisfy { alpha[$0] == 128 },
                  "融合保留来源 alpha，不变成不透明背景", into: &failures)
            do {
                _ = try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: .nan, rectangles: [])
                check(false, "拒绝非有限 AI 强度", into: &failures)
            } catch { check(true, "拒绝非有限 AI 强度", into: &failures) }
            do {
                _ = try PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 0.5, rectangles: [],
                    checkCancellation: { throw CancellationError() })
                check(false, "融合响应取消", into: &failures)
            } catch is CancellationError { check(true, "融合响应取消", into: &failures) }
            let gib: UInt64 = 1_024 * 1_024 * 1_024
            let camera = 6_048 * 4_032 * 4
            let limited = PhotoFidelityProcessor.pixelLimit(physicalMemory: 8 * gib)
            let supported = PhotoFidelityProcessor.pixelLimit(physicalMemory: 16 * gib)
            check(limited == 96_000_000 && limited < camera && supported >= camera &&
                  supported == 100_000_000 && UInt64(supported * 32) + gib / 2 <= 4 * gib &&
                  PhotoFidelityProcessor.pixelLimit(physicalMemory: .max) == supported,
                  "按 16 位峰值预算容纳 6048×4032 的 2 倍结果，小内存保留旧上限", into: &failures)
            let fitsCamera = (try? PhotoFidelityProcessor.validateScaledSize(width: 6_048, height: 4_032, scale: 2)) != nil
            check(fitsCamera == (camera <= PhotoFidelityProcessor.maximumPixels)
                  && (try? PhotoFidelityProcessor.validateSize(width: 10_001, height: 10_000)) == nil
                  && (try? PhotoFidelityProcessor.validateSize(width: 48_001, height: 2_001)) == nil,
                  "按本机预算放行相机照片，仍拒绝超过一亿像素或超长边的扩展画布", into: &failures)
            do {
                try PhotoFidelityProcessor.validateSize(width: Int.max, height: 2)
                check(false, "拒绝溢出与超预算画布", into: &failures)
            } catch { check(true, "拒绝溢出与超预算画布", into: &failures) }
            do {
                try PhotoFidelityProcessor.validateScaledSize(width: 4000, height: 3000, scale: 4)
                check(false, "推理前拒绝超预算保真图片", into: &failures)
            } catch { check(true, "推理前拒绝超预算保真图片", into: &failures) }
            let input = root.appendingPathComponent("oriented.tiff"), aiURL = root.appendingPathComponent("ai.png")
            func write(_ image: CGImage, to url: URL, type: UTType, orientation: Int) throws {
                let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
            }
            try write(source, to: input, type: .tiff, orientation: 6)
            try write(ai, to: aiURL, type: .png, orientation: 1)
            let oriented = pixels(try PhotoFidelityProcessor.orientedImage(at: input))
            check(oriented[0] != oriented[23 * 4], "保护框参照 EXIF 旋转后的图像", into: &failures)
            try checkHighDepthOrientations(root: root, into: &failures)
            var options = ProcessingOptions(imageAIStrength: 0.25, protectImageText: false,
                imageProtectionSelections: [ImageProtectionSelection(input: input, sourceSHA256: try PhotoFidelityProcessor.sourceSHA256(input), rectangles: [box])])
            let roundTrip = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options))
            check(roundTrip == options, "强度与按文件绑定的保护框可保存并恢复", into: &failures)
            let legacy = try JSONDecoder().decode(ProcessingOptions.self, from: Data("{}".utf8))
            check(legacy.imageAIStrength == 1 && !legacy.protectImageText && legacy.imageProtectionSelections.isEmpty,
                  "旧设置与续跑记录保留旧行为", into: &failures)
            check(!legacy.requiresPhotoFidelityProcessing(for: input), "默认旧配置不改变处理路径", into: &failures)
            check(!legacy.protectImageFaces && legacy.imageProtectionFeatherRadius == 4, "旧配置不检测人脸，沿用四像素羽化", into: &failures)
            var faceOptions = ProcessingOptions(imageProtectionFeatherRadius: 32)
            check(!faceOptions.requiresPhotoFidelityProcessing(for: input) && !faceOptions.hasDisplaySizingConflict(for: nil),
                  "单改羽化不触发保护或尺寸冲突", into: &failures)
            faceOptions.protectImageFaces = true
            let restored = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(faceOptions))
            check(restored == faceOptions && restored.requiresPhotoFidelityProcessing(for: input)
                  && restored.hasDisplaySizingConflict(for: nil) && restored.animatedImageIssue(for: input) != nil,
                  "人脸保护与羽化可往返，触发融合及尺寸、动图保护检查", into: &failures)
            faceOptions.imageProtectionFeatherRadius = 65
            check(faceOptions.validationIssue(for: .imageUpscale) != nil, "拒绝过大的羽化半径", into: &failures)
            let report = try PhotoFidelityProcessor.process(input: input, selectionInput: input, aiOutput: aiURL,
                output: root.appendingPathComponent("result.png"), options: options)
            check(report.manualRegionCount == 1, "保真处理完成并报告手动区域", into: &failures)
            options.imageAIStrength = 1
            check(!options.requiresPhotoFidelityProcessing(for: aiURL), "另一文件不继承手动保护区域", into: &failures)
            var duplicated = options
            duplicated.imageProtectionSelections.append(duplicated.imageProtectionSelections[0])
            check(duplicated.validationIssue(for: .imageUpscale) != nil, "拒绝重复文件绑定，避免保护框被静默忽略", into: &failures)
            try write(ai, to: input, type: .tiff, orientation: 1)
            do {
                _ = try PhotoFidelityProcessor.process(input: input, selectionInput: input, aiOutput: aiURL,
                    output: root.appendingPathComponent("stale.png"), options: options)
                check(false, "源文件变化拒绝旧框且不提交输出", into: &failures)
            } catch { check(!FileManager.default.fileExists(atPath: root.appendingPathComponent("stale.png").path),
                            "源文件变化拒绝旧框且不提交输出", into: &failures) }
            options.imageProtectionSelections = [ImageProtectionSelection(input: input, sourceSHA256: "test", rectangles: [ImageProtectionRectangle(x: -1, y: 0, width: 1, height: 1)])]
            check(options.validationIssue(for: .imageUpscale) != nil, "拒绝越界保护区域", into: &failures)
        } catch { check(false, "照片保真自检：\(error.localizedDescription)", into: &failures) }
    }

    private static func checkHighDepthOrientations(root: URL, into failures: inout [String]) throws {
        let w = 7, h = 5
        var rgba = [UInt16]()
        for index in 0..<(w * h) {
            rgba += [UInt16(40_000 + index), UInt16(12_345 - index), UInt16(777 + index), UInt16.max]
        }
        let flags = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let data = rgba.withUnsafeBytes { Data($0) }
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let provider = CGDataProvider(data: data as CFData),
              let original = CGImage(width: w, height: h, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: w * 8,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: flags), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw CocoaError(.fileReadUnknown) }
        for orientation in 1...8 {
            let file = root.appendingPathComponent("p3-\(orientation).tiff")
            guard let dest = CGImageDestinationCreateWithURL(file as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            CGImageDestinationAddImage(dest, original, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
            let result = try PhotoFidelityProcessor.orientedImage(at: file)
            let width = orientation <= 4 ? w : h, height = orientation <= 4 ? h : w
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                         bytesPerRow: width * 8, space: space, bitmapInfo: flags),
                  let raw = canvas.data else { throw CocoaError(.fileReadUnknown) }
            canvas.draw(result, in: CGRect(x: 0, y: 0, width: width, height: height))
            let decoded = withExtendedLifetime(canvas) {
                Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt16.self), count: width * height * 4))
            }
            var expected = [UInt16](repeating: 0, count: decoded.count)
            for y in 0..<h {
                for x in 0..<w {
                    let right = w - 1 - x, bottom = h - 1 - y
                    let (u, v) = [(x, y), (right, y), (right, bottom), (x, bottom),
                                  (y, x), (bottom, x), (bottom, right), (y, right)][orientation - 1]
                    for c in 0..<4 { expected[(v * width + u) * 4 + c] = rgba[(y * w + x) * 4 + c] }
                }
            }
            check(result.width == width && result.height == height && result.bitsPerComponent == 16
                  && result.colorSpace?.isWideGamutRGB == true && decoded == expected,
                  "Display P3 的 16 位 EXIF \(orientation) 保留全图精细通道值", into: &failures)
        }
    }
}
