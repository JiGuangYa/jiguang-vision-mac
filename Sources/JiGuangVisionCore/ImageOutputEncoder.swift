import CoreGraphics
import Foundation
import ImageIO

public struct EncodedImageOutput: Sendable {
    public let url: URL
    public let format: ImageOutputFormat
    public let fellBackToPNGForTransparency: Bool
    /// Nil for a PNG passthrough: its pixels are deliberately never inspected.
    public let sourceHasTransparentPixels: Bool?
}

/// Quality auditing stays on the lossless staging image. Encoding and full
/// decoding happen afterwards, still inside the hidden working directory.
public enum ImageOutputEncoder {
    public static func encode(
        stagedPNG: URL,
        into workDirectory: URL,
        format: ImageOutputFormat,
        quality: ImageOutputQuality
    ) throws -> EncodedImageOutput {
        if format == .png {
            return EncodedImageOutput(url: stagedPNG, format: .png, fellBackToPNGForTransparency: false, sourceHasTransparentPixels: nil)
        }
        return try autoreleasepool {
            let (_, image) = try decodedImage(at: stagedPNG)
            let sourceHasTransparency = try containsTransparentPixels(image)
            if format == .jpeg, sourceHasTransparency {
                return EncodedImageOutput(url: stagedPNG, format: .png, fellBackToPNGForTransparency: true, sourceHasTransparentPixels: true)
            }
            guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
                  let tagged = image.copy(colorSpace: srgb) else {
                throw ProcessorError.outputValidationFailed("无法标记 sRGB 色彩空间")
            }
            let output = workDirectory.appendingPathComponent("encoded-\(UUID().uuidString)")
                .appendingPathExtension(format.fileExtension)
            guard let destination = CGImageDestinationCreateWithURL(
                output as CFURL, format.typeIdentifier as CFString, 1, nil
            ) else {
                throw ProcessorError.outputValidationFailed("此 Mac 无法写入 \(format.title)")
            }
            CGImageDestinationAddImage(destination, tagged, [
                kCGImagePropertyOrientation: 1,
                kCGImageDestinationLossyCompressionQuality: quality.compressionQuality,
            ] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                try? FileManager.default.removeItem(at: output)
                throw ProcessorError.outputValidationFailed("无法编码 \(format.title)")
            }
            return EncodedImageOutput(url: output, format: format, fellBackToPNGForTransparency: false, sourceHasTransparentPixels: sourceHasTransparency)
        }
    }

    public static func hasTransparentPixels(at url: URL) throws -> Bool {
        try autoreleasepool {
            let (_, image) = try decodedImage(at: url)
            return try containsTransparentPixels(image)
        }
    }

    public static func validateEncoded(
        _ url: URL,
        expectedWidth: Int,
        expectedHeight: Int,
        expectsAlpha: Bool
    ) throws {
        try autoreleasepool {
            let (source, image) = try decodedImage(at: url)
            guard image.width == expectedWidth, image.height == expectedHeight else {
                throw ProcessorError.outputValidationFailed("编码后的图片尺寸不符")
            }
            let expectedFormat = ImageOutputFormat.allCases.first { $0.fileExtension == url.pathExtension.lowercased() }
            guard let expectedFormat,
                  (CGImageSourceGetType(source) as String?) == expectedFormat.typeIdentifier else {
                throw ProcessorError.outputValidationFailed("编码后的图片格式与扩展名不符")
            }
            // decodedImage requests immediate full decoding, including opaque
            // images. Only inspect alpha pixels when transparency is expected.
            let hasTransparency = expectsAlpha && expectedFormat.supportsAlpha
                ? try containsTransparentPixels(image) : false
            guard CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
                throw ProcessorError.outputValidationFailed("编码后的图片未完整解码")
            }
            if expectsAlpha, expectedFormat.supportsAlpha, !hasTransparency {
                throw ProcessorError.outputValidationFailed("编码后的图片丢失透明像素")
            }
        }
    }

    private static func decodedImage(at url: URL) throws -> (CGImageSource, CGImage) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCache: true,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary),
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw ProcessorError.outputValidationFailed("无法完整读取编码图片")
        }
        return (source, image)
    }

    private static func containsTransparentPixels(_ image: CGImage) throws -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
              ), let data = context.data else {
            throw ProcessorError.outputValidationFailed("无法解码图片像素")
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        for y in 0..<image.height {
            for x in 0..<image.width where bytes[y * context.bytesPerRow + x * 4 + 3] < 255 {
                return true
            }
        }
        return false
    }
}
