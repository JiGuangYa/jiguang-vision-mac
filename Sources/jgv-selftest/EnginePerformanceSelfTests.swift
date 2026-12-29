import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore
import os

extension SelfTest {
    static func runEnginePerformanceTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-performance-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let processor = MediaProcessor()
        let m4 = EnginePerformanceProfile(physicalMemory: 16 << 30, activeProcessorCount: 10)
        let small = EnginePerformanceProfile(physicalMemory: 8 << 30, activeProcessorCount: 4)
        func value(_ flag: String, _ arguments: [String]) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        func engine(_ directory: Bool, profile: EnginePerformanceProfile) -> [String] {
            processor.realESRGANArguments(input: root, output: root, models: root,
                options: ProcessingOptions(), inferenceScale: 4, outputIsDirectory: directory, profile: profile)
        }
        check(value("-j", engine(false, profile: m4)) == "1:2:2"
              && value("-j", engine(true, profile: m4)) == "4:2:4"
              && value("-j", engine(true, profile: small)) == "1:2:2",
              "Real-ESRGAN 单图、目录和小内存线程参数", into: &failures)
        func rife(_ width: Int, _ height: Int, _ profile: EnginePerformanceProfile) -> [String] {
            MediaProcessor.rifeArguments(input: root, output: root, generatedFrameCount: 32, model: root,
                                         width: width, height: height, profile: profile)
        }
        check(!rife(2_999, 1_799, m4).contains("-u") && rife(3_000, 1_080, m4).contains("-u")
              && rife(1_080, 1_800, m4).contains("-u"), "RIFE 按实际帧宽高触发 UHD", into: &failures)
        check(value("-j", rife(1_920, 1_080, m4)) == "4:2:4" && value("-j", rife(3_840, 2_160, m4)) == "2:2:4"
              && value("-j", rife(1_920, 1_080, small)) == "1:2:2", "RIFE 线程参数匹配硬件", into: &failures)

        let mailbox = ProgressUpdateMailbox()
        let key = AIUpscaleCostKey(model: .fidelity, requestedScale: 2, usesTTA: true)
        let sample = AIUpscaleCostSample(key: key, secondsPerInputMegapixel: 1.25)
        mailbox.submit(ProgressUpdate(fraction: 0.90, stage: "AI", aiCostSample: sample))
        mailbox.submit(ProgressUpdate(fraction: 0.91, stage: "resize"))
        mailbox.submit(ProgressUpdate(fraction: 0.97, stage: "audit"))
        let updates = mailbox.drain()
        check(updates.map(\.stage) == ["AI", "audit"] && updates.first?.aiCostSample == sample,
              "质量进度不会覆盖唯一的图片测速样本", into: &failures)

        func probe(_ codec: String, interlaced: Bool = false, pixelFormat: String = "yuv420p") -> MediaProbe {
            let color = VideoColorTraits(pixelFormat: pixelFormat, bitDepth: 8, matrix: "bt709", primaries: "bt709",
                                         transfer: "bt709", range: "tv", width: 1920, height: 1080)
            return MediaProbe(width: 1920, height: 1080, fps: 25, duration: 12, frameCount: 300,
                audioStreamCount: 0, source: VideoSourceTraits(isFlaggedInterlaced: interlaced, color: color, codecName: codec))
        }
        check(MediaProcessor.supportsHardwareDecoding(probe: probe("hevc", pixelFormat: "yuv420p10le"), fieldOrder: nil)
              && !MediaProcessor.supportsHardwareDecoding(probe: probe("h264", interlaced: true), fieldOrder: nil)
              && !MediaProcessor.supportsHardwareDecoding(probe: probe("h264"), fieldOrder: .topFirst)
              && !MediaProcessor.supportsHardwareDecoding(probe: probe("hevc", pixelFormat: "yuv444p"), fieldOrder: nil)
              && !MediaProcessor.supportsHardwareDecoding(probe: probe("prores", pixelFormat: "yuv422p10le"), fieldOrder: nil),
              "硬解仅用于已验证的逐行视频与像素格式", into: &failures)
        if let chunk = MediaProcessor.videoChunkFrameRange(index: 1, chunkCount: 3, framesPerChunk: 100) {
            let disk = MediaProcessor.videoChunkExtractionArguments(input: root, chunk: chunk, probe: probe("h264"), outputDirectory: root)
            let direct = MediaProcessor.rawExtractionArguments(input: root, chunk: chunk, probe: probe("hevc"),
                                                               fieldOrder: nil, handling: VideoInputHandling())
            let software = MediaProcessor.videoChunkExtractionArguments(input: root, chunk: chunk, probe: probe("h264"),
                                                                         outputDirectory: root, allowHardwareDecoding: false)
            check([disk, direct].allSatisfy {
                value("-hwaccel", $0) == "videotoolbox" && ($0.firstIndex(of: "-hwaccel") ?? .max) < ($0.firstIndex(of: "-i") ?? 0)
                    && value("-ss", $0) == value("-ss", software)
                    && value("-vf", $0)?.hasPrefix("format=yuv420p," + (value("-vf", software) ?? "")) == true
            } && !software.contains("-hwaccel") && !software.contains("-xerror"),
                  "磁盘与直连硬解保持输入寻址和窗口裁切，先恢复源像素布局", into: &failures)
        }

        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            check(try await checkDecodeRetries(in: root), "硬解失败或缺帧后清理局部结果，软解只重试一次，取消不重试", into: &failures)
            try verifyAlphaLayouts(into: &failures)
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            let context = CGContext(data: nil, width: 40, height: 24, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let levels = [0, 0, 1, 1, 0, 1, 1, 1, 0]
            var signatures: [InterpolationSceneSignature] = []
            for (index, level) in levels.enumerated() {
                context.setFillColor(gray: CGFloat(level), alpha: 1)
                context.fill(CGRect(x: 0, y: 0, width: 40, height: 24))
                let file = root.appendingPathComponent(String(format: "%08d.png", index + 1))
                let destination = CGImageDestinationCreateWithURL(file as CFURL, "public.png" as CFString, 1, nil)!
                CGImageDestinationAddImage(destination, context.makeImage()!, nil)
                guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
                signatures.append(try MediaProcessor.interpolationSceneSignature(at: file))
            }
            for leading in [nil, signatures[2]] {
                let parallel = try await processor.interpolationSceneCutPairPositions(
                    in: root, frameCount: levels.count, leadingSignature: leading
                )
                let serial = leading.map { [$0] + signatures } ?? signatures
                let cuts = (1..<serial.count).compactMap {
                    MediaProcessor.isInterpolationSceneCut(serial[$0 - 1], serial[$0]) ? $0 - 1 : nil
                }
                check(!cuts.isEmpty && parallel.pairStartPositions == cuts && parallel.trailingSignature == signatures.last,
                      "并行切镜与串行结果及末帧签名一致，带前段上下文 \(leading != nil)", into: &failures)
            }
            let original = root.appendingPathComponent("00000001.png")
            try await checkEnergyPolicy(in: root, profile: m4, into: &failures)
            let png = try Data(contentsOf: original)
            let bad = root.appendingPathComponent("truncated.png")
            var flipped = png
            if let idat = png.range(of: Data("IDAT".utf8)) { flipped[idat.upperBound] ^= 1 }
            let bogus = root.appendingPathComponent("missing-ffmpeg")
            try await processor.validateImageDecodability(original, ffmpeg: bogus)
            for bytes in [png.prefix(png.count / 2), png.dropLast(12), flipped] {
                try bytes.write(to: bad)
                do {
                    try await processor.validateImageDecodability(bad, ffmpeg: bogus)
                    check(false, "拒绝损坏 PNG", into: &failures)
                } catch ProcessorError.outputValidationFailed {
                    check(true, "无需 FFmpeg 即拦截截短、缺少 IEND 或 CRC 错误的 PNG", into: &failures)
                }
            }
            let tagged = try ImageOutputEncoder.encode(stagedPNG: original, into: root, format: .png, quality: .high,
                metadataSource: nil, preserveMetadata: false, preserveLocation: false, colorSpace: space)
            check(tagged.url != original && tagged.sourceHasTransparentPixels == nil,
                  "需要写入配置文件的 PNG 也跳过透明扫描", into: &failures)
        } catch {
            check(false, "管线性能自检：\(error.localizedDescription)", into: &failures)
        }
    }

    private static func checkEnergyPolicy(
        in root: URL, profile: EnginePerformanceProfile, into failures: inout [String]
    ) async throws {
        let ffmpeg = URL(fileURLWithPath: "/tools/ffmpeg")
        let command = ["-threads:v", "2", "-ss", "3", "-i", "a", "-i", "b", "-vf", "scale=320:-2",
                       "-c:v", "libx265", "-x265-params", "max-cll=1000,400", "out.mov"]
        let saving = QueueExecutionPolicy.energySaving
        check(QueueExecutionPolicy.standard.mediaArguments(executable: ffmpeg, arguments: command) == command &&
              saving.mediaArguments(executable: ffmpeg, arguments: command) == [
                "-filter_threads", "1", "-filter_complex_threads", "1", "-ss", "3", "-threads", "1", "-i", "a",
                "-threads", "1", "-i", "b", "-vf", "scale=320:-2", "-c:v", "libx265",
                "-x265-params", "max-cll=1000,400:pools=1:frame-threads=1", "-threads", "1", "out.mov"
              ], "低打扰分别约束多输入解码、编码、滤镜和 x265 工作池，保留 HDR 参数", into: &failures)
        let attachment = ["-dump_attachment:1", "image.jpg", "-i", "input.mkv"]
        check(saving.mediaArguments(executable: ffmpeg, arguments: attachment).suffix(4) == ["-threads", "1", "-i", "input.mkv"] &&
              saving.mediaArguments(executable: root.appendingPathComponent("rife-ncnn-vulkan"), arguments: command) == command,
              "无输出封面提取不追加编码选项，其他工具不套用 FFmpeg 参数", into: &failures)

        // Read the same real sequence in two independent tasks. This also
        // exercises task-local propagation through detached and grouped work.
        @Sendable func analyze(_ policy: QueueExecutionPolicy) async throws -> (Bool, [Int], [Int]) {
            let waves = OSAllocatedUnfairLock(initialState: [Int]())
            return try await QueueExecutionPolicy.$observe.withValue({ stage, count in
                if stage == .sceneWave { waves.withLock { $0.append(count) } }
            }) {
                try await policy.run {
                    try await QueueExecutionPolicy.detached {
                        let analysis = try await MediaProcessor().interpolationSceneCutPairPositions(
                            in: root, frameCount: 9, leadingSignature: nil)
                        let normal = policy == .standard
                        let matches = QueueExecutionPolicy.current == policy && Task.currentPriority == policy.priority
                            && profile.realESRGANJobs(outputIsDirectory: true) == (normal ? "4:2:4" : "1:1:1")
                            && profile.rifeJobs(width: 3840, height: 2160) == (normal ? "2:2:4" : "1:1:1")
                            && profile.mayOverlapImageEncoding(bytes: 1024) == normal
                            && DirectInterpolationPipeline.destinationBatchLimit(width: 1920, height: 1080) == (normal ? 8 : 1)
                        return (matches, analysis.pairStartPositions, waves.withLock { $0 })
                    }.value
                }
            }
        }
        async let ordinary = analyze(.standard)
        async let reduced = analyze(.energySaving)
        let (a, b) = try await (ordinary, reduced)
        check(a.0 && b.0 && QueueExecutionPolicy.current == .standard && QueueExecutionPolicy.observe == nil,
              "并行队列与独立任务各自保有引擎资源策略和任务优先级", into: &failures)
        check(!a.1.isEmpty && a.1 == b.1 && a.2.reduce(0, +) == 9 &&
              a.2.max() == min(4, max(1, ProcessInfo.processInfo.activeProcessorCount / 2)) &&
              b.2 == Array(repeating: 1, count: 9), "低打扰按单帧分析九张真实 PNG，切镜与普通队列一致", into: &failures)
    }

    nonisolated private static func checkDecodeRetries(in root: URL) async throws -> Bool {
        for directory in [false, true] {
            let partial = root.appendingPathComponent(directory ? "frames" : "segment")
            let file = directory ? partial.appendingPathComponent("old.png") : partial
            let logs = OSAllocatedUnfairLock(initialState: 0)
            var hardware = true
            var calls: [Bool] = []
            let clean = try await MediaProcessor().decodeVideoChunk(hardware: &hardware, partialOutput: partial,
                directory: directory, fraction: 0.1, progress: { update in
                    if update.kind == .log { logs.withLock { $0 += 1 } }
                }) { enabled -> Bool in
                calls.append(enabled)
                if enabled {
                    if directory { try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true) }
                    try Data([42]).write(to: file)
                    if directory { throw ProcessorError.noFrames }
                    throw ProcessorError.processFailed(command: "FFmpeg（解码）", code: 1, output: "unsupported")
                }
                return !FileManager.default.fileExists(atPath: file.path)
            }
            guard clean, calls == [true, false], !hardware, logs.withLock({ $0 }) == 1 else { return false }
        }
        var hardware = true
        var calls = 0
        do {
            try await MediaProcessor().decodeVideoChunk(hardware: &hardware, partialOutput: root.appendingPathComponent("cancel"),
                directory: false, fraction: 0, progress: { _ in }) { _ -> Void in
                calls += 1
                throw ProcessorError.cancelled
            }
        } catch ProcessorError.cancelled { return hardware && calls == 1 }
        return false
    }

    private static func verifyAlphaLayouts(into failures: inout [String]) throws {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        for (layout, order, alpha) in [(CGImageAlphaInfo.first, CGBitmapInfo.byteOrder32Big, 0),
                                       (.last, .byteOrder32Big, 3), (.first, .byteOrder32Little, 3),
                                       (.last, .byteOrder32Little, 0)] {
            var bytes = Data(repeating: 0, count: 32 * 17)
            for y in 0..<17 {
                for x in 0..<5 { bytes[y * 32 + x * 4 + alpha] = 255 }
            }
            func transparent(_ data: Data) throws -> Bool {
                let image = CGImage(width: 5, height: 17, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 32,
                    space: space, bitmapInfo: order.union(CGBitmapInfo(rawValue: layout.rawValue)),
                    provider: CGDataProvider(data: data as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
                return try ImageOutputEncoder.containsTransparentPixels(image)
            }
            let opaque = try !transparent(bytes)
            bytes[16 * 32 + 16 + alpha] = 254
            check(try opaque && transparent(bytes), "透明扫描按字节序读取 alpha，忽略行尾填充并覆盖最后一行", into: &failures)
        }
    }
}
