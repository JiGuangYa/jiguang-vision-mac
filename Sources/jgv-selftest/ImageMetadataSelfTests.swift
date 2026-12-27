import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runImageMetadataTests(into failures: inout [String]) async {
        var allOrientationsClear = true
        for orientation in 1...8 {
            var properties: [CFString: Any] = [
                kCGImagePropertyOrientation: orientation,
                kCGImagePropertyTIFFDictionary: ["Orientation" as CFString: orientation],
                "XMP-tiff:Orientation" as CFString: "Rotate 90 CW",
                kCGImagePropertyIPTCDictionary: ["Orientation" as CFString: orientation]
            ]
            ImageMetadata.removeOrientationValues(&properties)
            let hasNested = properties.values.contains { value in
                guard let dictionary = value as? [CFString: Any] else { return false }
                return dictionary.keys.contains { String(describing: $0).localizedCaseInsensitiveContains("orientation") }
            }
            allOrientationsClear = allOrientationsClear && properties[kCGImagePropertyOrientation] == nil && !hasNested
        }
        check(allOrientationsClear, "方向 1–8 的最外层、TIFF、IPTC 与 XMP 方向字段全部清除", into: &failures)

        var locationProperties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: ["Latitude" as CFString: 30.5],
            kCGImagePropertyIPTCDictionary: [
                "City" as CFString: "Hangzhou",
                "Country-PrimaryLocationName" as CFString: "China",
                "ExtLocationShown" as CFString: ["City": "Hangzhou"],
                "Capacity" as CFString: "keep",
                "StateOfMatter" as CFString: "keep"
            ],
            kCGImagePropertyExifDictionary: ["MakerNote" as CFString: Data([1, 2, 3])],
            "XMP" as CFString: [
                "photoshop:City" as CFString: "Hangzhou",
                "photoshop:Country" as CFString: "China",
                "photoshop:Velocity" as CFString: "keep"
            ]
        ]
        ImageMetadata.removeLocationValues(&locationProperties)
        let remainingIPTC = locationProperties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        let remainingExif = locationProperties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let remainingXMP = locationProperties["XMP" as CFString] as? [CFString: Any]
        check(locationProperties[kCGImagePropertyGPSDictionary] == nil,
              "关闭位置时删除 GPS 字典", into: &failures)
        check(remainingIPTC?["City" as CFString] == nil &&
              remainingIPTC?["Country-PrimaryLocationName" as CFString] == nil &&
              remainingIPTC?["ExtLocationShown" as CFString] == nil &&
              remainingIPTC?["Capacity" as CFString] as? String == "keep" &&
              remainingIPTC?["StateOfMatter" as CFString] as? String == "keep",
              "位置字段按 IPTC 明确名单删除，不误删相近字段", into: &failures)
        check(remainingExif?["MakerNote" as CFString] == nil &&
              remainingXMP?["photoshop:City" as CFString] == nil &&
              remainingXMP?["photoshop:Velocity" as CFString] as? String == "keep",
              "位置字段按 XMP/MakerNote 明确名单删除", into: &failures)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-image-metadata-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let source = root.appendingPathComponent("source.png")
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: 9, height: 7, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let image = context.makeImage() else { throw ProcessorError.invalidMedia("测试画布") }
            guard let destination = CGImageDestinationCreateWithURL(source as CFURL, "public.png" as CFString, 1, nil) else { throw ProcessorError.invalidMedia("测试输出") }
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 1] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("测试输出") }
            let tiff = try ImageOutputEncoder.encode(stagedPNG: source, into: root, format: .tiff, quality: .high,
                                                      metadataSource: source, preserveMetadata: false,
                                                      preserveLocation: false, colorSpace: space)
            check(tiff.format == .tiff && tiff.url.pathExtension == "tif", "TIFF 输出使用 tif 扩展名", into: &failures)
            check(ImageOutputFormat.tiff.title.contains("16 位"), "TIFF 设置明确标注 16 位", into: &failures)

            let keywordSource = root.appendingPathComponent("keywords.jpg")
            guard let keywordDestination = CGImageDestinationCreateWithURL(
                keywordSource as CFURL, "public.jpeg" as CFString, 1, nil
            ) else { throw ProcessorError.invalidMedia("关键词测试输出") }
            CGImageDestinationAddImage(keywordDestination, image, [
                kCGImagePropertyIPTCDictionary: ["Keywords" as CFString: ["lake", "water"]]
            ] as CFDictionary)
            guard CGImageDestinationFinalize(keywordDestination) else { throw ProcessorError.invalidMedia("关键词测试输出") }
            let keywordOutput = try ImageOutputEncoder.encode(
                stagedPNG: keywordSource, into: root, format: .png, quality: .high,
                metadataSource: keywordSource, preserveMetadata: true,
                preserveLocation: false, colorSpace: space
            )
            let keywordProperties = ImageMetadata.sourceProperties(at: keywordOutput.url)
            let keywordValues = (keywordProperties?[kCGImagePropertyIPTCDictionary] as? [CFString: Any])?["Keywords" as CFString] as? [String]
            check(keywordValues?.contains("lake") == true && keywordValues?.contains("water") == true,
                  "关键词以数组合并并去重，不拼接成单个字符串", into: &failures)
        } catch {
            check(false, "图片元数据与 TIFF 自检异常：\(error.localizedDescription)", into: &failures)
        }
    }
}
