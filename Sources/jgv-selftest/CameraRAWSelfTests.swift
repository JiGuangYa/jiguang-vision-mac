import CoreGraphics
import CoreML
import Foundation
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers

extension SelfTest {
    static func runCameraRAWTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-raw-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let expected = ["dng", "NEF", "Cr3", "ARW", "RAF", "oRf", "RW2"]
            let files = expected.map { root.appendingPathComponent("原图." + $0) }
            for file in files { try Data([0x4a, 0x47, 0x56]).write(to: file) }
            let discovered = try MediaFileDiscovery.discover(in: [root], mode: .imageUpscale)
            check(Set(discovered.files) == Set(files) && files.allSatisfy {
                CameraRAW.isCandidate($0) && !SupportedMedia.accepts($0, for: .videoUpscale)
                    && MediaProcessor.requiresNormalizedImageInput($0, orientation: 1)
            }, "RAW 七种扩展名大小写均能扫描，进入图片归一化", into: &failures)
            check(files.allSatisfy { url in
                guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
                return CameraRAW.imageContentTypes.contains { type.conforms(to: $0) }
            }, "文件选择器接受相机 RAW", into: &failures)
            var rejected = 0
            for file in files {
                do { _ = try CameraRAW.render(at: file, maximumPixelDimension: 64) }
                catch where error.localizedDescription.contains("RAW") &&
                    error.localizedDescription.contains("16 位 TIFF") { rejected += 1 }
            }
            check(rejected == files.count, "损坏 RAW 给出中文恢复建议", into: &failures)

            let input = files[0]
            try CameraRAWFixture.write(input)
            let before = try Data(contentsOf: input)
            let size = try ImageQualityAuditor.orientedPixelSize(at: input)
            let animated = try AnimatedImage.read(input)
            let properties = ImageMetadata.sourceProperties(at: input)
            let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            check(animated == nil && size.width == 256 && size.height == 384 &&
                  ImageQualityAuditor.orientation(at: input) == 6, "DNG 使用传感器裁切尺寸并按 EXIF 转正一次", into: &failures)
            check(exif?[kCGImagePropertyExifLensModel] as? String == "JGV Prime 35mm" &&
                  ImageMetadata.hasLocationData(at: input) && ImageMetadata.hasPreservableMetadata(at: input, preserveLocation: false),
                  "DNG 拍摄信息与位置分别可识别", into: &failures)
            let stripped = ImageMetadata.sanitizedProperties(sourceURL: input, size: (512, 768), preserveLocation: false)
            check(stripped[kCGImagePropertyDNGDictionary] == nil && stripped[kCGImagePropertyGPSDictionary] == nil &&
                  stripped[kCGImagePropertyOrientation] as? Int == 1 &&
                  (stripped[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifLensModel] as? String == "JGV Prime 35mm",
                  "RAW 元信息接口统一移除传感器布局与位置并保留拍摄信息", into: &failures)
            try cameraIntegrityTests(input, data: before, in: root, into: &failures)
            let thumb = await ComparisonImagePipeline.shared.raster(at: input, maximumPixelDimension: 120)
            check(thumb?.image.width == 80 && thumb?.image.height == 120 &&
                  thumb?.pixelSize == ComparisonPixelSize(width: 256, height: 384),
                  "原图对比有界显影，保留原尺寸", into: &failures)
            let full = try PhotoFidelityProcessor.orientedImage(at: input)
            check(full.width == 256 && full.height == 384 && full.bitsPerComponent == 16 &&
                  full.colorSpace?.name == CGColorSpace.displayP3 && full.alphaInfo == .noneSkipLast,
                  "保护与插值使用转正的 16 位 P3 传感器原图", into: &failures)
            let work = root.appendingPathComponent("work.png")
            var adjusted = ProcessingOptions(scale: 2, model: .photoFast)
            adjusted.photoAdjustments.crop.ratio = .square
            adjusted.photoAdjustments.preDenoise = .light
            let cropped = root.appendingPathComponent("cropped.png")
            let plan = ImageTargetPlan.plan(sourceWidth: size.width, sourceHeight: size.height,
                                            sizing: .scale, scale: 2, crop: adjusted.photoAdjustments.crop)
            try adjusted.photoAdjustments.prepare(snapshot: input, output: cropped,
                features: ImageMetadata.Input(at: input, options: adjusted), options: adjusted,
                expected: plan, checkCancellation: { try Task.checkCancellation() })
            _ = try CoreMLUpscaleImage.decode(cropped, scale: 2, cameraRGB16: true)
            let croppedSize = try ImageQualityAuditor.orientedPixelSize(at: cropped)
            check(croppedSize.width == 256 && croppedSize.height == 256,
                  "RAW 的裁切与降噪工作图保持可直接进入模型的无透明 RGB16", into: &failures)
            try FileManager.default.removeItem(at: cropped)
            try ImageQualityAuditor.writeOrientationNormalizedPNG(from: input, to: work)
            let stored = ImageMetadata.sourceProperties(at: work)
            check(stored?[kCGImagePropertyDepth] as? Int == 16 && !ImageMetadata.hasLocationData(at: work) &&
                  ImageQualityAuditor.orientation(at: work) == 1 && ImageQualityAuditor.hasNonSRGBColorProfile(at: work),
                  "RAW 模型工作图保留 16 位宽色域且不含位置", into: &failures)
            try cameraTensorTests(in: root, into: &failures)
            let audit = try ImageQualityAuditor.audit(input: input, output: work, profile: .faithful)
            check(audit.lumaCorrelation > 0.98, "DNG 缩略审计和工作图内容一致，未使用洋红嵌图", into: &failures)
            var cancelled = false
            do {
                _ = try CameraRAW.render(at: input) { throw CancellationError() }
            } catch is CancellationError { cancelled = true }
            let after = try Data(contentsOf: input)
            let children = try FileManager.default.contentsOfDirectory(atPath: root.path)
            check(cancelled && before == after && children.count == files.count + 1,
                  "RAW 取消不改源文件、不写旁车", into: &failures)
        } catch {
            check(false, "相机 RAW 自检失败：\(error.localizedDescription)", into: &failures)
        }
    }

    private static func cameraIntegrityTests(_ input: URL, data: Data, in root: URL, into failures: inout [String]) throws {
        var refusedOverwrite = false
        do { try ImageQualityAuditor.writeOrientationNormalizedPNG(from: input, to: input) }
        catch { refusedOverwrite = true }
        let unchanged = try Data(contentsOf: input) == data
        check(refusedOverwrite && unchanged, "拒绝把 RAW 工作图写回原件", into: &failures)

        let bad = root.appendingPathComponent("损坏.DNG")
        defer { try? FileManager.default.removeItem(at: bad) }
        // These corruptions leave the preview JPEG intact. The system decoder
        // advertises a valid version even for the first two.
        func slot(_ offset: Int, tag: Int) throws -> Int {
            let count = Int(data[offset]) + Int(data[offset + 1]) * 256
            for n in 0..<count {
                let start = offset + 2 + 12 * n
                if Int(data[start]) + Int(data[start + 1]) * 256 == tag { return start + 8 }
            }
            throw CocoaError(.fileReadCorruptFile)
        }
        func long(_ offset: Int) -> Int {
            Int(data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) })
        }
        let sensor = long(try slot(8, tag: 330))
        let cases = [
            (try slot(sensor, tag: 279), 8), (try slot(sensor, tag: 273), long(try slot(8, tag: 273))),
            (try slot(sensor, tag: 259), 7), (try slot(sensor, tag: 33422), 0),
            (try slot(8, tag: 274), 99), (try slot(8, tag: 330), Int(UInt32.max))
        ]
        var rejected = 0
        for (offset, value) in cases {
            var changed = data
            var word = UInt32(value).littleEndian
            withUnsafeBytes(of: &word) { changed.replaceSubrange(offset..<(offset + 4), with: $0) }
            try changed.write(to: bad, options: .atomic)
            if (try? CameraRAW.information(at: bad)) == nil && ComparisonImagePipeline.pixelSize(at: bad) == nil &&
                (try? CameraRAW.render(at: bad, maximumPixelDimension: 32)) == nil { rejected += 1 }
        }
        check(rejected == cases.count, "拒绝条带截短、指向嵌图、伪压缩、无效 CFA、错误方向或越界 IFD", into: &failures)
    }

    private static func cameraTensorTests(in root: URL, into failures: inout [String]) throws {
        // These reds quantize to the same UInt8. The other two planes catch
        // endian, RGBA order, reflection and transpose errors independently.
        let codes: [UInt16] = [
            30000, 0, 65535, 0, 30064, 1024, 51200, 0,
            30016, 2048, 49000, 0, 30048, 4096, 38333, 0
        ]
        let file = root.appendingPathComponent("low-bits.png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard let provider = CGDataProvider(data: codes.withUnsafeBytes { Data($0) } as CFData),
              let image = CGImage(width: 2, height: 2, bitsPerComponent: 16, bitsPerPixel: 64, bytesPerRow: 16,
                    space: CGColorSpace(name: CGColorSpace.displayP3)!,
                    bitmapInfo: [.byteOrder16Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)],
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        let camera = try CoreMLUpscaleImage.decode(file, scale: 2, cameraRGB16: true)
        let ordinary = try CoreMLUpscaleImage.decode(file, scale: 2)
        let tensor = try MLMultiArray(shape: [1, 3, 4, 4], dataType: .float16)
        let tile = CoreMLTilePlan(width: 2, height: 2, tileWidth: 4, tileHeight: 4).tiles[0]
        func value(_ channel: Int, _ y: Int, _ x: Int) -> Float {
            tensor[[0, NSNumber(value: channel), NSNumber(value: y), NSNumber(value: x)]].floatValue
        }
        CoreMLUpscalePixels.prepare(tensor, image: ordinary, tile: tile, transform: 0)
        let tied = value(0, 1, 1) == value(0, 1, 2)
        var exact = true
        for transform in 0..<8 {
            CoreMLUpscalePixels.prepare(tensor, image: camera, tile: tile, transform: transform)
            for y in 0..<4 {
                for x in 0..<4 {
                    let tx = transform & 1 == 0 ? x : 3 - x
                    let ty = transform & 2 == 0 ? y : 3 - y
                    let (row, column) = transform & 4 == 0 ? (ty, tx) : (tx, ty)
                    let sample = ((1 - y % 2) * 2 + (1 - x % 2)) * 4
                    for channel in 0..<3 {
                        let expected = Float(Float16(Double(codes[sample + channel]) / 65535))
                        if value(channel, row, column) != expected { exact = false }
                    }
                }
            }
            if transform == 0 {
                check(tied && value(0, 1, 1) != value(0, 1, 2),
                      "RAW 同一 8 位格点的低位差异直接到达半精度模型张量", into: &failures)
            }
        }
        check(exact, "RAW RGB16 样点在镜像边界、八向变换及三个模型平面均逐值正确", into: &failures)
    }
}
