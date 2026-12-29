import CoreGraphics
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
            let thumb = await ComparisonImagePipeline.shared.raster(at: input, maximumPixelDimension: 120)
            check(thumb?.image.width == 80 && thumb?.image.height == 120 &&
                  thumb?.pixelSize == ComparisonPixelSize(width: 256, height: 384),
                  "原图对比有界显影，保留原尺寸", into: &failures)
            let full = try PhotoFidelityProcessor.orientedImage(at: input)
            check(full.width == 256 && full.height == 384 && full.bitsPerComponent == 16 &&
                  full.colorSpace?.name == CGColorSpace.displayP3 && full.alphaInfo == .noneSkipLast,
                  "保护与插值使用转正的 16 位 P3 传感器原图", into: &failures)
            let work = root.appendingPathComponent("work.png")
            try ImageQualityAuditor.writeOrientationNormalizedPNG(from: input, to: work)
            let stored = ImageMetadata.sourceProperties(at: work)
            check(stored?[kCGImagePropertyDepth] as? Int == 16 && !ImageMetadata.hasLocationData(at: work) &&
                  ImageQualityAuditor.orientation(at: work) == 1 && ImageQualityAuditor.hasNonSRGBColorProfile(at: work),
                  "RAW 模型工作图保留 16 位宽色域且不含位置", into: &failures)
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
}
