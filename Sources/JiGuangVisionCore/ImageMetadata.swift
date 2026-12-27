import CoreGraphics
import Foundation
import ImageIO

/// Image metadata and working-colour helpers shared by faithful and generative
/// pipelines. ImageIO's property dictionaries are intentionally kept as CF
/// dictionaries so EXIF, IPTC and XMP values survive without re-encoding.
public enum ImageMetadata {
    /// Names inside the IPTC dictionary that say where a picture was taken.
    private static func isLocationIPTCKey(_ key: String) -> Bool {
        let name = key.lowercased()
        return name.contains("location") || name.hasPrefix("country")
            || ["city", "state", "province", "province/state", "province-state"].contains(name)
    }

    /// The same for XMP, as `prefix:Name`. ImageIO also lists EXIF GPS fields
    /// here, under the `exif` prefix.
    private static func isLocationTag(prefix: String, name: String) -> Bool {
        switch prefix.lowercased() {
        case "photoshop": return ["city", "state", "country"].contains(name.lowercased())
        case "iptc4xmpcore":
            // ImageIO lists IPTC datasets without an XMP twin as IIM2-<number>:
            // content location code and name, city, sublocation, province, country.
            return ["location", "countrycode", "iim2-026", "iim2-027", "iim2-090", "iim2-092",
                    "iim2-095", "iim2-100", "iim2-101"].contains(name.lowercased())
        case "iptc4xmpext": return name.lowercased().hasPrefix("location")
        default: return name.hasPrefix("GPS")
        }
    }

    /// Fields that describe how the source file was stored. They would be
    /// wrong for the finished picture, which is upright, has another size and
    /// carries no gain map, motion clip or vendor block.
    private static func isStorageTag(prefix: String, name: String) -> Bool {
        let space = prefix.lowercased(), field = name.lowercased()
        if ["hdrgm", "hdrgainmap", "gcontainer", "container", "gcamera"].contains(space) { return true }
        if field.contains("orientation") || field == "makernote" { return true }
        return ["exif", "tiff"].contains(space) && [
            "pixelxdimension", "pixelydimension", "imagewidth", "imagelength", "compression",
            "photometricinterpretation", "samplesperpixel", "bitspersample", "planarconfiguration",
            "xresolution", "yresolution", "resolutionunit",
        ].contains(field)
    }

    private static func paths(
        in metadata: CGImageMetadata, where matches: (_ prefix: String, _ name: String) -> Bool
    ) -> [String] {
        let tags = CGImageMetadataCopyTags(metadata) as? [CGImageMetadataTag] ?? []
        return tags.compactMap { tag in
            guard let prefix = CGImageMetadataTagCopyPrefix(tag) as String?,
                  let name = CGImageMetadataTagCopyName(tag) as String?, matches(prefix, name) else { return nil }
            return "\(prefix):\(name)"
        }
    }

    /// A copy of the source's tags without those that no longer apply.
    static func tags(at url: URL, preserveLocation: Bool) -> CGMutableImageMetadata? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let copy = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        for path in paths(in: metadata, where: {
            isStorageTag(prefix: $0, name: $1) || (!preserveLocation && isLocationTag(prefix: $0, name: $1))
        }) {
            CGImageMetadataRemoveTagWithPath(copy, nil, path as CFString)
        }
        return copy
    }

    public static func workingColorSpace(at url: URL, preference: ImageColorSpace) -> CGColorSpace {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard preference == .source,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
              let space = image.colorSpace,
              space.model == .rgb else { return srgb }
        if CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space) {
            return CGColorSpace(name: CGColorSpace.displayP3) ?? srgb
        }
        return space.isWideGamutRGB ? space : srgb
    }

    public static func sourceProperties(at url: URL) -> [CFString: Any]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }

    /// Returns metadata suitable for an output of `size`. Orientation and
    /// dimensions are always rewritten because the output pixels are upright.
    public static func sanitizedProperties(
        sourceURL: URL?, size: (width: Int, height: Int), preserveLocation: Bool
    ) -> [CFString: Any] {
        guard let sourceURL, var properties = sourceProperties(at: sourceURL) else {
            return [kCGImagePropertyOrientation: 1, kCGImagePropertyPixelWidth: size.width, kCGImagePropertyPixelHeight: size.height]
        }
        properties[kCGImagePropertyOrientation] = 1
        properties[kCGImagePropertyPixelWidth] = size.width
        properties[kCGImagePropertyPixelHeight] = size.height
        removeOrientationValues(&properties)
        properties[kCGImagePropertyOrientation] = 1
        removeUnsafeDerivedValues(&properties)
        if !preserveLocation { removeLocationValues(&properties) }
        return properties
    }

    public static func hasPreservableMetadata(at url: URL, preserveLocation: Bool) -> Bool {
        guard var properties = sourceProperties(at: url) else { return false }
        properties.removeValue(forKey: kCGImagePropertyPixelWidth)
        properties.removeValue(forKey: kCGImagePropertyPixelHeight)
        properties.removeValue(forKey: kCGImagePropertyOrientation)
        properties.removeValue(forKey: kCGImagePropertyPNGDictionary)
        properties.removeValue(forKey: "{PNG}" as CFString)
        properties.removeValue(forKey: "{JFIF}" as CFString)
        properties.removeValue(forKey: "{GIF}" as CFString)
        properties.removeValue(forKey: "{HEIF}" as CFString)
        properties.removeValue(forKey: kCGImagePropertyColorModel)
        properties.removeValue(forKey: "IsIndexed" as CFString)
        properties.removeValue(forKey: "HasAlpha" as CFString)
        properties.removeValue(forKey: kCGImagePropertyProfileName)
        properties.removeValue(forKey: "ProfileName" as CFString)
        properties.removeValue(forKey: kCGImagePropertyDepth)
        properties.removeValue(forKey: kCGImagePropertyDPIWidth)
        properties.removeValue(forKey: kCGImagePropertyDPIHeight)
        removeUnsafeDerivedValues(&properties)
        if !preserveLocation { removeLocationValues(&properties) }
        return !properties.isEmpty
    }

    public static func hasLocationData(at url: URL) -> Bool {
        guard let properties = sourceProperties(at: url) else { return false }
        if properties[kCGImagePropertyGPSDictionary] != nil { return true }
        if let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any],
           iptc.keys.contains(where: { isLocationIPTCKey($0 as String) }) { return true }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) else { return false }
        return !paths(in: metadata, where: isLocationTag).isEmpty
    }

    public static func removeOrientationValues(_ properties: inout [CFString: Any]) {
        for key in Array(properties.keys) {
            let name = (key as String).lowercased()
            if name == "orientation" || name.hasSuffix(":orientation") || name.contains("orientation") {
                properties.removeValue(forKey: key)
                continue
            }
            guard var nested = properties[key] as? [CFString: Any] else { continue }
            removeOrientationValues(&nested)
            properties[key] = nested
        }
    }

    public static func removeLocationValues(_ properties: inout [CFString: Any]) {
        properties.removeValue(forKey: kCGImagePropertyGPSDictionary)
        properties.removeValue(forKey: "MakerNote" as CFString)
        properties.removeValue(forKey: "{MakerNote}" as CFString)
        if var iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
            for key in Array(iptc.keys) where isLocationIPTCKey(key as String) { iptc.removeValue(forKey: key) }
            properties[kCGImagePropertyIPTCDictionary] = iptc
        }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            // MakerNote is an opaque vendor blob. It can contain a second GPS
            // record and offsets that refer to the source file, so retaining it
            // while claiming to strip location is unsafe.
            exif.removeValue(forKey: "MakerNote" as CFString)
            properties[kCGImagePropertyExifDictionary] = exif
        }
        removeLocationValuesFromXMPKeys(&properties)
    }

    private static func removeLocationValuesFromXMPKeys(_ dictionary: inout [CFString: Any]) {
        for key in Array(dictionary.keys) {
            let parts = (key as String).split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, isLocationTag(prefix: parts[0], name: parts[1]) {
                dictionary.removeValue(forKey: key)
            } else if var nested = dictionary[key] as? [CFString: Any] {
                removeLocationValuesFromXMPKeys(&nested)
                dictionary[key] = nested
            }
        }
    }

    private static func removeUnsafeDerivedValues(_ properties: inout [CFString: Any]) {
        // These values describe the source storage or an HDR gain map. They
        // would point at offsets and auxiliary images that are absent in the
        // newly encoded result.
        properties.removeValue(forKey: "ThumbnailData" as CFString)
        properties.removeValue(forKey: "PixelXDimension" as CFString)
        properties.removeValue(forKey: "PixelYDimension" as CFString)
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif.removeValue(forKey: "ThumbnailData" as CFString)
            exif.removeValue(forKey: "PixelXDimension" as CFString)
            exif.removeValue(forKey: "PixelYDimension" as CFString)
            // MakerNote offsets and embedded previews point into source
            // storage. They are invalid after re-encoding at a new size.
            exif.removeValue(forKey: "MakerNote" as CFString)
            properties[kCGImagePropertyExifDictionary] = exif
        }
        properties.removeValue(forKey: "MakerNote" as CFString)
        properties.removeValue(forKey: "{MakerNote}" as CFString)
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            var copy = tiff
            copy.removeValue(forKey: kCGImagePropertyTIFFXResolution)
            copy.removeValue(forKey: kCGImagePropertyTIFFYResolution)
            copy.removeValue(forKey: kCGImagePropertyTIFFResolutionUnit)
            properties[kCGImagePropertyTIFFDictionary] = copy
        }
        for key in Array(properties.keys) {
            let name = (key as String).lowercased()
            if name.contains("gainmap") || name.contains("auxiliary") || name.contains("makerapple") {
                properties.removeValue(forKey: key)
            }
        }
    }

    /// Resize a staged image without passing it through FFmpeg. FFmpeg's image
    /// scaler converts wide-gamut input to its default RGB space, after which a
    /// P3 tag would merely mislabel already-converted channel values.
    public static func resizePNG(
        from sourceURL: URL, to destinationURL: URL, width: Int, height: Int,
        colorSpace: CGColorSpace, bitsPerComponent: Int = 8
    ) throws {
        guard width > 0, height > 0, [8, 16].contains(bitsPerComponent),
              let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary),
              let destination = CGImageDestinationCreateWithURL(
                destinationURL as CFURL, "public.png" as CFString, 1, nil
              ) else {
            throw ProcessorError.outputValidationFailed("无法缩放图片")
        }
        let sourceHasAlpha = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyHasAlpha] as? Bool
        let hasAlpha = sourceHasAlpha == true ||
            ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let alphaInfo = hasAlpha ? CGImageAlphaInfo.premultipliedLast : CGImageAlphaInfo.noneSkipLast
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: bitsPerComponent,
            bytesPerRow: 0, space: colorSpace,
            bitmapInfo: (bitsPerComponent == 16 ? CGBitmapInfo.byteOrder16Big.rawValue : CGBitmapInfo.byteOrder32Big.rawValue) | alphaInfo.rawValue
        ) else { throw ProcessorError.outputValidationFailed("无法缩放图片") }
        context.interpolationQuality = .high
        // Real-ESRGAN emits untagged RGB. Assign the remembered working space
        // before drawing so CoreGraphics does not reinterpret those values as
        // sRGB and convert them a second time.
        let sourceDepth = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyDepth] as? Int ?? image.bitsPerComponent
        let drawable = sourceDepth <= 8 && image.bitsPerComponent == 8
            ? retaggedImage(image, as: colorSpace)
            : (image.copy(colorSpace: colorSpace) ?? image)
        context.draw(drawable, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let resized = context.makeImage() else {
            throw ProcessorError.outputValidationFailed("无法生成缩放图片")
        }
        CGImageDestinationAddImage(destination, resized, [
            kCGImagePropertyOrientation: 1,
            kCGImagePropertyPixelWidth: width,
            kCGImagePropertyPixelHeight: height
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ProcessorError.outputValidationFailed("无法写入缩放图片")
        }
    }

    /// Reinterpret RGB channel bytes in a new ICC space without converting
    /// them. Real-ESRGAN writes an sRGB chunk even though its input pixels were
    /// deliberately kept in the selected working space.
    public static func retaggedImage(_ image: CGImage, as colorSpace: CGColorSpace) -> CGImage {
        guard image.colorSpace?.model == .rgb,
              colorSpace.model == .rgb,
              let providerData = image.dataProvider?.data,
              let provider = CGDataProvider(data: providerData) else {
            return image.copy(colorSpace: colorSpace) ?? image
        }
        return CGImage(
            width: image.width, height: image.height,
            bitsPerComponent: image.bitsPerComponent,
            bitsPerPixel: image.bitsPerPixel,
            bytesPerRow: image.bytesPerRow,
            space: colorSpace,
            bitmapInfo: image.bitmapInfo,
            provider: provider,
            decode: image.decode,
            shouldInterpolate: image.shouldInterpolate,
            intent: image.renderingIntent
        ) ?? (image.copy(colorSpace: colorSpace) ?? image)
    }
}
