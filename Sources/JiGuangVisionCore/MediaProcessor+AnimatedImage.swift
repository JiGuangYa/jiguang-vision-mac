import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

/// Animations run through the still-picture pipeline in groups of frames, so
/// strength, transparency and the quality gate are the same as for a picture.
extension MediaProcessor {
    static let animationFramesPerGroup = 32

    func processAnimatedImage(
        _ input: URL,
        animation: AnimatedImage,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        recoveryCheckpointHandler: RecoveryCheckpointHandler?,
        progress: @escaping ProgressHandler
    ) async throws -> URL {
        if let issue = options.animatedImageIssue(for: input) { throw ProcessorError.invalidOptions(issue) }
        guard let ffmpeg = tools.ffmpeg else {
            throw ProcessorError.missingTools(tools.missingSummary(for: .imageUpscale, options: options))
        }
        let format = options.animatedImageFormat ?? animation.format
        func log(_ detail: String) {
            progress(ProgressUpdate(fraction: 0, stage: "动图", detail: detail, kind: .log, input: input))
        }
        if options.imageOutputFormat != .png {
            log("静态图片格式不适用于动图，成品保存为 \(format.title)")
        }
        if options.imageCompression != ImageCompression() {
            log("数值质量、无损开关和 TIFF 压缩仅影响静态图片。动图按原有设置处理，WebP 动图使用“\(options.imageOutputQuality.title)”档。")
        }
        if format == .gif, animation.format != .gif { log("GIF 每帧最多 256 色，半透明像素会变成全透明或不透明") }

        let date = Date()
        let outputDirectory = try prepareOutputDirectory(for: input, override: options.outputDirectory, options: options)
        try preflightAnimationSpace(animation, format: format, scale: options.scale, outputDirectory: outputDirectory)
        let workRoot = outputDirectory.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        try checkpointWorkingDirectory(workRoot, input: input, handler: recoveryCheckpointHandler, progress: progress)
        defer { try? FileManager.default.removeItem(at: workRoot) }

        let frames = try await upscaledFrames(
            of: input, animation: animation, in: workRoot, options: options, tools: tools, progress: progress
        )
        let output = workRoot.appendingPathComponent("animation").appendingPathExtension(format.fileExtension)
        progress(ProgressUpdate(fraction: 0.92, stage: "合成动图", detail: "\(animation.frameCount) 帧 · \(format.title)", input: input))
        try await encodeAnimation(frames, of: animation, as: format, quality: options.imageOutputQuality, to: output, in: workRoot, ffmpeg: ffmpeg, progress: progress)

        let name = outputBaseName(for: input, mode: .imageUpscale, options: options,
                                  width: animation.width * options.scale, height: animation.height * options.scale, date: date)
        let committed = try commitValidatedOutput(
            stagedOutput: output,
            preferredDestination: outputDirectory.appendingPathComponent(name).appendingPathExtension(format.fileExtension),
            input: input, recoveryCheckpointHandler: recoveryCheckpointHandler
        )
        applyPreservedFileDates(output: committed, input: input, options: options, progress: progress)
        progress(ProgressUpdate(fraction: 1, stage: "已完成", detail: committed.path, kind: .completedFile, input: input))
        return committed
    }

    private struct AnimationFrames {
        /// One picture per frame; equal frames share a file.
        var files: [URL] = []
        var haveAlpha = false
    }

    private func upscaledFrames(
        of input: URL,
        animation: AnimatedImage,
        in workRoot: URL,
        options: ProcessingOptions,
        tools: ToolchainStatus,
        progress: @escaping ProgressHandler
    ) async throws -> AnimationFrames {
        let source = try animationSource(input, animation: animation)
        let total = animation.frameCount
        let upscaledDirectory = workRoot.appendingPathComponent("upscaled", isDirectory: true)
        var frameOptions = options
        frameOptions.imageOutputFormat = .png
        frameOptions.imageCompression = .init()
        frameOptions.outputDirectory = upscaledDirectory
        frameOptions.outputNaming = OutputNaming()

        var result = AnimationFrames()
        var upscaled: [SHA256.Digest: URL] = [:]
        for start in stride(from: 0, to: total, by: Self.animationFramesPerGroup) {
            let group = start..<min(total, start + Self.animationFramesPerGroup)
            let extracted = workRoot.appendingPathComponent("frames-\(start)", isDirectory: true)
            try FileManager.default.createDirectory(at: extracted, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: extracted) }
            var digests: [SHA256.Digest] = [], newFrames: [(digest: SHA256.Digest, index: Int, file: URL)] = []
            for index in group {
                try checkCancellation()
                let file = extracted.appendingPathComponent(String(format: "frame-%08d.png", index + 1))
                let hasAlpha = try autoreleasepool { try writeAnimationFrame(source, index: index, to: file) }
                result.haveAlpha = result.haveAlpha || hasAlpha
                let digest = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe))
                digests.append(digest)
                if upscaled[digest] == nil, !newFrames.contains(where: { $0.digest == digest }) { newFrames.append((digest, index, file)) }
            }
            if !newFrames.isEmpty {
                let inputs = newFrames.map(\.file)
                let report = try await upscaleAnimationFrames(inputs, options: frameOptions, tools: tools, outputDirectory: upscaledDirectory) { update in
                    // Frames are not files of the batch; only their stages show.
                    guard update.kind == .stage || update.kind == .log else { return }
                    progress(ProgressUpdate(
                        fraction: 0.9 * (Double(start) + update.fraction * Double(group.count)) / Double(total),
                        stage: "动图逐帧超分 · 第 \(start + 1)–\(group.upperBound) / \(total) 帧",
                        detail: "\(update.stage) · \(update.detail)", kind: update.kind, input: input, aiCostSample: update.aiCostSample
                    ))
                }
                if let failure = report.failures.first {
                    let frame = newFrames.first { $0.file == failure.input }.map { "第 \($0.index + 1) 帧" } ?? "有一帧"
                    throw ProcessorError.invalidMedia("动图\(frame)处理失败：\(failure.message)")
                }
                let outputs = Dictionary(report.completions.map { ($0.input, $0.output) }, uniquingKeysWith: { first, _ in first })
                for frame in newFrames { upscaled[frame.digest] = outputs[frame.file] }
            }
            result.files += digests.compactMap { upscaled[$0] }
            guard result.files.count == group.upperBound else {
                throw ProcessorError.outputValidationFailed("动图有帧没有生成放大结果")
            }
        }
        progress(ProgressUpdate(fraction: 0.9, stage: "动图逐帧超分", detail: "共 \(total) 帧，实际处理 \(upscaled.count) 张", kind: .log, input: input))
        return result
    }

    private func upscaleAnimationFrames(
        _ inputs: [URL], options: ProcessingOptions, tools: ToolchainStatus, outputDirectory: URL, progress: @escaping ProgressHandler
    ) async throws -> BatchProcessingReport {
        // As for pictures: without AI there is no model load to share.
        if options.imageAIStrength > 0 {
            return try await processFaithfulImageBatch(
                inputs: inputs, options: options, tools: tools, outputDirectory: outputDirectory,
                recoveryCheckpointHandler: nil, progress: progress
            )
        }
        return try await processBatchIndividually(
            inputs: inputs, mode: .imageUpscale, options: options, tools: tools, encoderFallbackHandler: nil,
            recoveryCheckpointHandler: nil, progress: progress
        )
    }

    /// ImageIO hands out every frame as the full picture a viewer shows,
    /// whatever part of it the file stores.
    private func animationSource(_ url: URL, animation: AnimatedImage) throws -> CGImageSource {
        let source = animation.hasCoverPicture
            ? CGImageSourceCreateWithData(try AnimatedImage.withoutCoverPicture(Data(contentsOf: url)) as CFData, nil)
            : CGImageSourceCreateWithURL(url as CFURL, nil)
        guard let source, CGImageSourceGetCount(source) == animation.frameCount else {
            throw ProcessorError.invalidMedia("动图文件 \(url.lastPathComponent) 的帧数与文件记录不一致")
        }
        return source
    }

    /// Returns whether any pixel is transparent.
    private func writeAnimationFrame(_ source: CGImageSource, index: Int, to url: URL) throws -> Bool {
        guard var image = CGImageSourceCreateImageAtIndex(source, index, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, index) == .statusComplete else {
            throw ProcessorError.invalidMedia("动图第 \(index + 1) 帧无法解码")
        }
        // GIF and WebP output carry no color profile.
        if let name = image.colorSpace?.name, name != CGColorSpace.sRGB {
            image = try sRGBImage(image, width: image.width, height: image.height)
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法写入动图的帧")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("无法写入动图的帧") }
        // Many GIF frames only declare a transparent color. Treating those as
        // opaque lets the encoder store just what changes.
        return try ImageOutputEncoder.hasTransparentPixels(at: url)
    }

    private func sRGBImage(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw ProcessorError.outputValidationFailed("无法转换动图的帧")
        }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw ProcessorError.outputValidationFailed("无法转换动图的帧") }
        return result
    }

    /// Upscaled frames stay on disk until the animation is written, for a GIF
    /// in two copies.
    private func preflightAnimationSpace(_ animation: AnimatedImage, format: AnimatedImage.Format, scale: Int, outputDirectory: URL) throws {
        let pixels = Double(animation.width * scale) * Double(animation.height * scale) * Double(animation.frameCount)
        let required = pixels * 3 * 0.72 * (format == .gif ? 2 : 1) + Double(Self.faithfulImageSpaceHeadroomBytes)
        let available = Double(availableSpace(at: outputDirectory))
        guard required <= available else {
            throw ProcessorError.insufficientSpace(requiredGB: required / 1_000_000_000, availableGB: available / 1_000_000_000)
        }
    }

    private func encodeAnimation(
        _ frames: AnimationFrames,
        of animation: AnimatedImage,
        as format: AnimatedImage.Format,
        quality: ImageOutputQuality,
        to output: URL,
        in workRoot: URL,
        ffmpeg: URL,
        progress: @escaping ProgressHandler
    ) async throws {
        var files = frames.files, delays = animation.delays(for: format)
        let plays = min(animation.plays, AnimatedImage.maximumPlays(format))
        if format == .webp {
            // The encoder joins equal neighbours, so their times are added up.
            var joined: [(file: URL, delay: AnimatedImage.Delay)] = []
            for (file, delay) in zip(files, delays) {
                if let last = joined.last, last.file == file {
                    joined[joined.count - 1].delay = AnimatedImage.delay(seconds: last.delay.shownSeconds + delay.shownSeconds, for: .webp)
                } else {
                    joined.append((file, delay))
                }
            }
            guard joined.count > 1 else { throw ProcessorError.outputValidationFailed("动图的每一帧都相同，无法存为动态 WebP，请改用 GIF 或 APNG") }
            (files, delays) = (joined.map(\.file), joined.map(\.delay))
        }
        let sequence = workRoot.appendingPathComponent("sequence", isDirectory: true)
        try FileManager.default.createDirectory(at: sequence, withIntermediateDirectories: true)
        for (index, file) in files.enumerated() {
            try stageBatchInput(from: file, to: sequence.appendingPathComponent(String(format: "%08d.png", index + 1)))
        }
        func encode(_ source: [String], _ arguments: [String], to file: URL) async throws {
            try checkCancellation()
            _ = try await runner.run(
                executable: ffmpeg,
                arguments: ["-hide_banner", "-loglevel", "warning", "-y"] + source + ["-fps_mode", "passthrough"] + arguments + [file.path],
                maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
                onOutput: logForwarder(stage: "合成动图", progress: progress)
            )
        }
        var source = ["-framerate", "10", "-i", Self.frameSequencePattern(in: sequence)]
        if format == .gif {
            // Some frames come with an alpha channel and some without. FFmpeg
            // restarts its filters at every such change, and then pairs
            // pictures with the palettes of other frames.
            let uniform = workRoot.appendingPathComponent("uniform.nut")
            try await encode(source, ["-vf", "format=rgba", "-c:v", "png", "-f", "nut"], to: uniform)
            source = ["-i", uniform.path]
        }
        try await encode(source, Self.animationEncodingArguments(format, plays: plays, hasAlpha: frames.haveAlpha, quality: quality), to: output)
        try AnimatedImage.store(delays, plays: plays, in: output, clearsFrames: format == .gif && frames.haveAlpha)
        try auditAnimation(output, files: files, delays: delays, plays: plays, format: format, quality: quality)
    }

    private static func animationEncodingArguments(_ format: AnimatedImage.Format, plays: Int, hasAlpha: Bool, quality: ImageOutputQuality) -> [String] {
        switch format {
        case .gif:
            // One palette per frame. Transparent frames are stored whole,
            // because each is cleared before the next.
            let palette = "[0:v]format=rgba,split[a][b];[a]palettegen=stats_mode=single:reserve_transparent=\(hasAlpha ? 1 : 0)[p];[b][p]paletteuse=new=1:dither=sierra2_4a:alpha_threshold=128"
            // The file counts repeats after the first run; -1 leaves the field out.
            let repeats = plays == 0 ? 0 : plays == 1 ? -1 : plays - 1
            return ["-filter_complex", palette, "-c:v", "gif", "-gifflags", hasAlpha ? "0" : "+offsetting+transdiff", "-loop", String(repeats), "-f", "gif"]
        case .apng:
            return ["-vf", hasAlpha ? "format=rgba" : "format=rgb24", "-c:v", "apng", "-plays", String(min(plays, 65_535)), "-f", "apng"]
        case .webp:
            return quality == .maximum
                ? ["-vf", "format=bgra", "-c:v", "libwebp_anim", "-lossless", "1", "-loop", String(plays), "-f", "webp"]
                : ["-vf", hasAlpha ? "format=yuva420p" : "format=yuv420p", "-c:v", "libwebp_anim", "-lossless", "0",
                   "-quality", String(Int((quality.compressionQuality * 100).rounded())), "-loop", String(plays), "-f", "webp"]
        }
    }

    /// Reads the finished file back: its fields, and at the start, middle and
    /// end the picture itself, where a frame left standing would show.
    private func auditAnimation(_ output: URL, files: [URL], delays: [AnimatedImage.Delay], plays: Int, format: AnimatedImage.Format, quality: ImageOutputQuality) throws {
        guard let written = try AnimatedImage.read(output), written.format == format else { throw ProcessorError.outputValidationFailed("成品不是\(format.title)动图") }
        guard written.delays == delays else { throw ProcessorError.outputValidationFailed("动图的帧数或帧延迟不符") }
        guard written.plays == plays else { throw ProcessorError.outputValidationFailed("动图循环次数应为 \(plays)，实际为 \(written.plays)") }
        let source = try animationSource(output, animation: written)
        // Measured on noise and colored pixel patterns: nothing for the
        // lossless formats, up to 8 for a GIF, up to 50 for a small lossy WebP,
        // which stores color at half the resolution.
        let limit: Double = switch format {
        case .gif: 20
        case .apng: 3
        case .webp: quality == .maximum ? 3 : 64
        }
        for index in Set([0, files.count / 2, files.count - 1]) {
            try checkCancellation()
            try autoreleasepool {
                guard let expectedSource = CGImageSourceCreateWithURL(files[index] as CFURL, nil),
                      let expected = CGImageSourceCreateImageAtIndex(expectedSource, 0, nil),
                      let actual = CGImageSourceCreateImageAtIndex(source, index, nil),
                      actual.width == expected.width, actual.height == expected.height else {
                    throw ProcessorError.outputValidationFailed("动图第 \(index + 1) 帧无法读取或尺寸不符")
                }
                let difference = try Self.largestAreaDifference(
                    sRGBImage(expected, width: 128, height: 128), sRGBImage(actual, width: 128, height: 128),
                    skipsHalfTransparent: format == .gif
                )
                guard difference <= limit else { throw ProcessorError.outputValidationFailed("动图第 \(index + 1) 帧与放大结果不符") }
            }
        }
    }

    /// The mean difference of the worst of 8 × 8 areas. A GIF cannot keep
    /// half-transparent pixels, so they are left out for one.
    package static func largestAreaDifference(_ expected: CGImage, _ actual: CGImage, skipsHalfTransparent: Bool) throws -> Double {
        guard let a = expected.dataProvider?.data as Data?, let b = actual.dataProvider?.data as Data?, a.count == b.count else {
            throw ProcessorError.outputValidationFailed("无法比较动图的帧")
        }
        let width = expected.width, height = expected.height
        var sums = [Int](repeating: 0, count: 64), counts = sums
        for y in 0..<height {
            for x in 0..<width {
                let at = (y * width + x) * 4, area = y * 8 / height * 8 + x * 8 / width
                if skipsHalfTransparent, (8...247).contains(a[at + 3]) { continue }
                for channel in 0..<4 { sums[area] += abs(Int(a[at + channel]) - Int(b[at + channel])) }
                counts[area] += 4
            }
        }
        // A few pixels say nothing about an area.
        return zip(sums, counts).map { $1 < 64 ? 0 : Double($0) / Double($1) }.max() ?? 0
    }
}
