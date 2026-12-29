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

    /// Only immutable ImageIO property-list values and copied metadata cross
    /// tasks. Editing always takes place on a fresh mutable copy.
    struct Capture: @unchecked Sendable {
        let url: URL
        let properties: [CFString: Any]
        let metadata: CGImageMetadata?

        init?(at url: URL) {
            if CameraRAW.isCandidate(url) {
                guard let properties = ImageMetadata.sourceProperties(at: url) else { return nil }
                self.init(raw: properties, url: url)
                return
            }
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
            self.init(url: url, source: source, properties: properties)
        }

        init(url: URL, source: CGImageSource, properties: [CFString: Any]) {
            self.url = url
            self.properties = properties
            metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil)
        }

        init(raw properties: [CFString: Any], url: URL) {
            self.url = url
            // DNG private data, maker dictionaries, embedded previews and
            // camera editing instructions are not output metadata. Avoid
            // copying an unfiltered second copy of GPS in the RAW XMP block.
            var capture = properties.filter { key, _ in
                [kCGImagePropertyTIFFDictionary, kCGImagePropertyExifDictionary,
                 kCGImagePropertyExifAuxDictionary, kCGImagePropertyIPTCDictionary,
                 kCGImagePropertyGPSDictionary].contains(key)
            }
            if var tiff = capture[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                tiff.removeValue(forKey: kCGImagePropertyTIFFCompression)
                tiff.removeValue(forKey: kCGImagePropertyTIFFPhotometricInterpretation)
                capture[kCGImagePropertyTIFFDictionary] = tiff
            }
            if var exif = capture[kCGImagePropertyExifDictionary] as? [CFString: Any] {
                exif.removeValue(forKey: kCGImagePropertyExifCFAPattern)
                exif.removeValue(forKey: kCGImagePropertyExifColorSpace)
                exif.removeValue(forKey: "MakerNote" as CFString)
                capture[kCGImagePropertyExifDictionary] = exif
            }
            self.properties = capture
            metadata = nil
        }

        var hasLocationData: Bool {
            if properties[kCGImagePropertyGPSDictionary] != nil { return true }
            if let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any],
               iptc.keys.contains(where: { isLocationIPTCKey($0 as String) }) { return true }
            guard let metadata else { return false }
            return !paths(in: metadata, where: isLocationTag).isEmpty
        }
    }

    package struct Input: Sendable {
        let url: URL
        let isCameraRAW: Bool
        let cameraRevision: CameraRAW.Revision?
        let orientedSize: (width: Int, height: Int)
        let orientation: Int
        let workingColorSpace: CGColorSpace
        let hasNonSRGBColorProfile: Bool
        let hasLocationData: Bool
        let capture: Capture?

        package init(at url: URL, options: ProcessingOptions, rawSnapshot: URL? = nil) throws {
            isCameraRAW = CameraRAW.isCandidate(url)
            if isCameraRAW {
                let raw = try CameraRAW.Negative(rawSnapshot ?? url)
                cameraRevision = raw.revision
                self.url = url
                orientation = raw.orientation
                orientedSize = raw.orientedSize
                workingColorSpace = options.imageColorSpace == .source ? CameraRAW.workingSpace : sRGB
                hasNonSRGBColorProfile = true
                let original = options.preserveMetadata ? Capture(raw: raw.properties, url: url) : nil
                hasLocationData = original?.hasLocationData == true
                capture = original
                return
            }
            cameraRevision = nil
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int else {
                throw ImageQualityAuditError.cannotDecode(url.lastPathComponent)
            }
            self.url = url
            orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
            orientedSize = ImageQualityAuditor.orientedPixelSize(width: width, height: height, orientation: orientation)
            let info = colorInfo(source: source, properties: properties)
            workingColorSpace = options.imageColorSpace == .source ? info.space : sRGB
            hasNonSRGBColorProfile = info.nonSRGB
            let original = options.preserveMetadata ? Capture(url: url, source: source, properties: properties) : nil
            hasLocationData = original?.hasLocationData == true
            capture = hasPreservableMetadata(properties, preserveLocation: options.preserveLocation) ? original : nil
        }

        var megapixels: Double { Double(orientedSize.width) * Double(orientedSize.height) / 1_000_000 }
        var longestEdge: Int { max(orientedSize.width, orientedSize.height) }

        func finalizeDuringResize(options: ProcessingOptions) -> Bool {
            options.imageOutputFormat == .png && !options.requiresPhotoFidelityProcessing(for: url)
                && (capture != nil || workingColorSpace.name != CGColorSpace.sRGB || options.imageColorSpace == .sRGB)
        }

        var requiresNormalization: Bool {
            orientation != 1 || !SupportedMedia.nativeUpscaleExtensions.contains(url.pathExtension.lowercased())
                || hasNonSRGBColorProfile || workingColorSpace.name != CGColorSpace.sRGB
        }
    }

    /// A copy of the source's tags without those that no longer apply.
    static func tags(in capture: Capture, preserveLocation: Bool) -> CGMutableImageMetadata? {
        guard let metadata = capture.metadata, let copy = CGImageMetadataCreateMutableCopy(metadata) else { return nil }
        for path in paths(in: metadata, where: {
            isStorageTag(prefix: $0, name: $1) || (!preserveLocation && isLocationTag(prefix: $0, name: $1))
        }) {
            CGImageMetadataRemoveTagWithPath(copy, nil, path as CFString)
        }
        return copy
    }

    private static var sRGB: CGColorSpace {
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    }

    static func colorInfo(at url: URL) -> (space: CGColorSpace, nonSRGB: Bool) {
        if CameraRAW.isCandidate(url) { return (CameraRAW.workingSpace, true) }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return (sRGB, false)
        }
        return colorInfo(source: source, properties: properties)
    }

    private static func colorInfo(
        source: CGImageSource, properties: [CFString: Any]
    ) -> (space: CGColorSpace, nonSRGB: Bool) {
        let srgb = sRGB
        // Vendor sRGB profiles can have different ICC bytes. A missing name,
        // on the other hand, does not rule out a wide-gamut ICC or HDR signal.
        let name = properties[kCGImagePropertyProfileName] as? String
        if name?.localizedCaseInsensitiveContains("sRGB") == true { return (srgb, false) }
        guard let space = CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCache: false] as CFDictionary
        )?.colorSpace else { return (srgb, false) }
        let different = space.name != CGColorSpace.sRGB && !CFEqual(space, srgb)
        guard space.model == .rgb else { return (srgb, name != nil && different) }
        if CGColorSpaceUsesITUR_2100TF(space) || CGColorSpaceUsesExtendedRange(space) {
            return (CGColorSpace(name: CGColorSpace.displayP3) ?? srgb, true)
        }
        return (space.isWideGamutRGB ? space : srgb, different)
    }

    public static func workingColorSpace(at url: URL, preference: ImageColorSpace) -> CGColorSpace {
        preference == .source ? colorInfo(at: url).space : sRGB
    }

    public static func sourceProperties(at url: URL) -> [CFString: Any]? {
        if CameraRAW.isCandidate(url) { return try? CameraRAW.Negative(url).properties }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    }

    /// Returns metadata suitable for an output of `size`. Orientation and
    /// dimensions are always rewritten because the output pixels are upright.
    public static func sanitizedProperties(
        sourceURL: URL?, size: (width: Int, height: Int), preserveLocation: Bool
    ) -> [CFString: Any] {
        if let sourceURL, CameraRAW.isCandidate(sourceURL) {
            return sanitizedProperties(Capture(at: sourceURL)?.properties, size: size, preserveLocation: preserveLocation)
        }
        return sanitizedProperties(sourceURL.flatMap(sourceProperties), size: size, preserveLocation: preserveLocation)
    }

    static func sanitizedProperties(
        _ original: [CFString: Any]?, size: (width: Int, height: Int), preserveLocation: Bool
    ) -> [CFString: Any] {
        guard var properties = original else {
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
        guard let properties = sourceProperties(at: url) else { return false }
        return hasPreservableMetadata(properties, preserveLocation: preserveLocation)
    }

    static func hasPreservableMetadata(_ original: [CFString: Any], preserveLocation: Bool) -> Bool {
        var properties = original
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
        Capture(at: url)?.hasLocationData == true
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
        let resized = try resizedImage(from: sourceURL, width: width, height: height,
                                       colorSpace: colorSpace, bitsPerComponent: bitsPerComponent)
        try ImageOutputEncoder.write(resized, to: destinationURL, format: .png, quality: .standard,
                                     capture: nil, preserveLocation: false)
    }

    static func resizedImage(
        from sourceURL: URL, width: Int, height: Int, colorSpace: CGColorSpace, bitsPerComponent: Int
    ) throws -> CGImage {
        guard width > 0, height > 0, [8, 16].contains(bitsPerComponent),
              let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            throw ProcessorError.outputValidationFailed("无法缩放图片")
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let sourceHasAlpha = properties?[kCGImagePropertyHasAlpha] as? Bool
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
        let sourceDepth = properties?[kCGImagePropertyDepth] as? Int ?? image.bitsPerComponent
        let drawable = sourceDepth <= 8 && image.bitsPerComponent == 8
            ? retaggedImage(image, as: colorSpace)
            : (image.copy(colorSpace: colorSpace) ?? image)
        context.draw(drawable, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let resized = context.makeImage() else {
            throw ProcessorError.outputValidationFailed("无法生成缩放图片")
        }
        return resized
    }

    /// Reinterpret RGB channel bytes in a new ICC space without converting
    /// them. Real-ESRGAN writes an sRGB chunk even though its input pixels were
    /// deliberately kept in the selected working space.
    public static func retaggedImage(_ image: CGImage, as colorSpace: CGColorSpace) -> CGImage {
        if let current = image.colorSpace, CFEqual(current, colorSpace) { return image }
        guard image.colorSpace?.model == .rgb,
              colorSpace.model == .rgb,
              let provider = image.dataProvider else {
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
