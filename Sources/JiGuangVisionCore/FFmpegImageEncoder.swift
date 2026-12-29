import CoreGraphics
import Foundation
import ImageIO

extension MediaProcessor {
    /// Both external codecs consume exactly one already-oriented frame. Use
    /// pipe demuxers/muxers so percent signs in user paths stay literal.
    func encodeFFmpegImage(
        _ png: URL, into workDirectory: URL, options: ProcessingOptions, ffmpeg: URL?, colorSpace: CGColorSpace,
        capture: ImageMetadata.Capture?, width: Int, height: Int
    ) async throws -> EncodedImageOutput {
        let format = options.imageOutputFormat
        guard let ffmpeg else { throw ProcessorError.missingTools("缺少 FFmpeg，无法编码 \(format.title)") }
        let compression = options.imageCompression
        let quality = options.imageOutputQuality
        let output = workDirectory.appendingPathComponent("encoded-\(UUID().uuidString)")
            .appendingPathExtension(format.fileExtension)
        let codec: [String]
        var source = png
        switch format {
        case .webp:
            let limit = ImageCompression.webPMaximumDimension
            guard (1...limit).contains(width), (1...limit).contains(height) else {
                throw ProcessorError.invalidOptions("WebP 每边最多 16383 像素，请减小输出尺寸或改选 PNG")
            }
            // Feeding subsampled YUV to libwebp would irreversibly lose
            // chroma before its lossless encoder even sees the picture.
            codec = ["-c:v", "libwebp", "-pix_fmt", "bgra", "-lossless", compression.lossless ? "1" : "0",
                     "-quality", String(compression.percent(quality)), "-f", "webp"]
        case .jpegXL:
            if colorSpace.name != CGColorSpace.sRGB {
                // The inference PNG may say sRGB even though its channel
                // values belong to the original wide-gamut working space.
                source = try ImageOutputEncoder.encode(
                    stagedPNG: png, into: workDirectory, format: .png, quality: quality,
                    capture: nil, preserveLocation: false, colorSpace: colorSpace
                ).url
            }
            codec = ["-c:v", "libjxl", "-distance", String(compression.jpegXLDistance(quality)), "-f", "image2pipe"]
        default: throw ProcessorError.invalidOptions("所选格式不适用于外部图片编码器")
        }
        defer { if source != png { try? FileManager.default.removeItem(at: source) } }
        try checkCancellation()
        let hasAlpha = try ImageOutputEncoder.hasTransparentPixels(at: source)
        try checkCancellation()
        do {
            try await runner.run(executable: ffmpeg, arguments: [
                "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "png_pipe", "-i", source.path,
                "-map_metadata", "-1", "-frames:v", "1",
            ] + codec + [output.path], maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes)
        } catch ProcessorError.processFailed(_, _, let detail) where detail.contains("Unknown encoder") {
            throw ProcessorError.missingTools("当前 FFmpeg 不含 \(format.title) 编码器，请改选 PNG 或检查本机工具")
        }
        try checkCancellation()
        if format == .webp {
            try WebPOutput.finish(output, width: width, height: height, hasAlpha: hasAlpha, lossless: compression.lossless,
                                  space: colorSpace, capture: capture, preserveLocation: options.preserveLocation,
                                  check: checkCancellation)
        }
        return EncodedImageOutput(url: output, format: format, fellBackToPNGForTransparency: false,
                                  sourceHasTransparentPixels: hasAlpha)
    }
}
