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
        guard let ffmpeg, FileManager.default.isExecutableFile(atPath: ffmpeg.path) else {
            throw ProcessorError.missingTools("缺少可运行的 FFmpeg，无法编码 \(format.title)，请改选 PNG 或检查本机工具")
        }
        let compression = options.imageCompression
        let quality = options.imageOutputQuality
        let output = workDirectory.appendingPathComponent("encoded-\(UUID().uuidString)")
            .appendingPathExtension(format.fileExtension)
        let codec: [String]
        var source = png
        var finished = false
        defer {
            if source != png { try? FileManager.default.removeItem(at: source) }
            if !finished { try? FileManager.default.removeItem(at: output) }
        }
        switch format {
        case .webp:
            // Feeding subsampled YUV to libwebp would irreversibly lose
            // chroma before its lossless encoder even sees the picture.
            codec = ["-c:v", "libwebp", "-pix_fmt", "bgra", "-lossless", compression.lossless ? "1" : "0",
                     "-quality", String(compression.lossless ? ImageOutputQuality.high.percent : compression.percent(quality)),
                     "-f", "webp"]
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
        try checkCancellation()
        let hasAlpha = try ImageOutputEncoder.hasTransparentPixels(at: source)
        try checkCancellation()
        let deep = compression.lossless &&
            (ImageMetadata.sourceProperties(at: source)?[kCGImagePropertyDepth] as? Int ?? 8) > 8
        guard format != .webp || !deep else {
            throw ProcessorError.invalidOptions("WebP 只能保存 8 位通道，保留 16 位像素请选择 TIFF")
        }
        let exact = try format == .webp && compression.lossless && hasAlpha && ExactWebP.writeIfNeeded(
            source, to: output, width: width, height: height, check: checkCancellation
        )
        if !exact {
            do {
                try await runner.run(executable: ffmpeg, arguments: [
                    "-nostdin", "-hide_banner", "-loglevel", "error", "-y", "-f", "png_pipe", "-i", source.path,
                    "-map_metadata", "-1", "-frames:v", "1",
                ] + codec + [output.path], maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes)
            } catch ProcessorError.processFailed(_, _, let detail) where
                    ["Unknown encoder", "Encoder not found", "Error selecting an encoder"].contains(where: detail.contains) {
                throw ProcessorError.missingTools("当前 FFmpeg 不含 \(format.title) 编码器，请改选 PNG 或检查本机工具")
            }
        }
        try checkCancellation()
        let attributes = try? output.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes?.isRegularFile == true, attributes?.isSymbolicLink != true,
              let size = attributes?.fileSize, size > 0 else {
            throw ProcessorError.outputValidationFailed("\(format.title) 编码器没有生成有效图片，无法保存")
        }
        guard width > 0, height > 0, width <= (Int.max - (16 << 20)) / 16 / height,
              size <= width * height * 16 + (16 << 20) else {
            throw ProcessorError.outputValidationFailed("\(format.title) 文件体积或像素尺寸异常")
        }
        if format == .webp {
            try WebPOutput.finish(output, width: width, height: height, hasAlpha: hasAlpha, lossless: compression.lossless,
                                  space: colorSpace, capture: capture, preserveLocation: options.preserveLocation,
                                  check: checkCancellation)
        }
        try await validateExternalImage(output, ffmpeg: ffmpeg, width: width, height: height,
                                        expectsAlpha: hasAlpha, format: format,
                                        losslessSource: compression.lossless ? source : nil, deep: deep)
        finished = true
        return EncodedImageOutput(url: output, format: format, fellBackToPNGForTransparency: false,
                                  sourceHasTransparentPixels: hasAlpha)
    }

    /// ImageIO can report statusComplete for a partially decoded JPEG XL
    /// and can premultiply away invisible RGB. Require a complete second
    /// decode, and compare straight channels for explicit lossless requests.
    /// Only hashes, never whole frames, pass through ProcessRunner.
    package func validateExternalImage(
        _ output: URL, ffmpeg: URL, width: Int, height: Int, expectsAlpha: Bool,
        format: ImageOutputFormat, losslessSource: URL? = nil, deep: Bool = false
    ) async throws {
        try checkCancellation()
        try ImageOutputEncoder.validateEncoded(output, expectedWidth: width, expectedHeight: height, expectsAlpha: expectsAlpha)
        try checkCancellation()
        let mismatch = ProcessorError.outputValidationFailed(losslessSource == nil
            ? "\(format.title) 图片未完整解码，请改选 PNG 或 TIFF"
            : "\(format.title) 无损像素校验失败，请改选 PNG 或 TIFF")
        let channels = deep ? 8 : 4
        guard width > 0, height > 0, width <= Int.max / channels / height else { throw mismatch }
        var args = ["-nostdin", "-hide_banner", "-loglevel", "error", "-xerror"]
        if let losslessSource { args += ["-f", "png_pipe", "-i", losslessSource.path] }
        args += ["-f", format == .webp ? "webp_pipe" : "jpegxl_pipe", "-i", output.path, "-map", "0:v:0"]
        if losslessSource != nil { args += ["-map", "1:v:0"] }
        args += ["-c:v", "rawvideo", "-threads", "1", "-pix_fmt", deep ? "rgba64le" : "rgba",
                 "-f", "framehash", "-hash", "sha256", "pipe:1"]
        let text: String
        do {
            text = try await runner.run(executable: ffmpeg, arguments: args, maximumCapturedOutputBytes: 4096,
                                        separatesStandardError: true)
        } catch ProcessorError.processFailed {
            try checkCancellation()
            throw mismatch
        }
        try checkCancellation()
        let lines = text.split(separator: "\n").filter { !$0.hasPrefix("#") }
        var hashes = [Int: String]()
        for line in lines {
            let fields = line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 6, let index = Int(fields[0]), index == 0 || index == 1,
                  hashes[index] == nil, Int(fields[4]) == width * height * channels,
                  fields[5].count == 64, fields[5].allSatisfy(\.isHexDigit) else { throw mismatch }
            hashes[index] = fields[5]
        }
        guard hashes[0] != nil, hashes[1] == (losslessSource == nil ? nil : hashes[0]) else { throw mismatch }
    }
}
