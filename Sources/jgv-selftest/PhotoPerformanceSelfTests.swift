import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runPhotoPerformanceTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-photo-performance-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try verifyBenchmarkStorage(at: root, into: &failures)
            verifyPhotoEXIFBounds(into: &failures)
            let memory = EnginePerformanceProfile(physicalMemory: 16 << 30, activeProcessorCount: 10)
            check(memory.mayOverlapImageEncoding(bytes: 1920 * 1080 * 4)
                  && !memory.mayOverlapImageEncoding(bytes: 12096 * 8064 * 4)
                  && !memory.mayOverlapImageEncoding(bytes: 19136 * 12768 * 4),
                  "帧级小图允许重叠编码，24 至 61 MP 照片独占输出画布", into: &failures)
            let tools = ToolLocator.discover()
            let options = ProcessingOptions(scale: 2, model: .photoFast)
            let input = root.appendingPathComponent("camera.png")
            guard let span = tools.coreMLModelURL(for: options, inferenceScale: 2) else { return }
            check(MediaProcessor.directPhotoModel(for: input, options: options, tools: tools) == span,
                  "照片原生倍率启用直写", into: &failures)
            for strength in [0.0, 0.5, 1.0] {
                var protected = options
                protected.imageAIStrength = strength
                protected.protectImageText = strength == 1
                check(MediaProcessor.directPhotoModel(for: input, options: protected, tools: tools) == nil,
                      "强度与保护操作不被直写绕过", into: &failures)
            }
            var masked = options
            masked.imageProtectionSelections = [ImageProtectionSelection(input: input, sourceSHA256: "",
                rectangles: [ImageProtectionRectangle(x: 0.1, y: 0.2, width: 0.3, height: 0.4)])]
            check(MediaProcessor.directPhotoModel(for: input, options: masked, tools: tools) == nil,
                  "手动框选保护时不直写", into: &failures)
            for format in [ImageOutputFormat.tiff, .jpegXL] {
                var recipe = options
                recipe.imageOutputFormat = format
                check(MediaProcessor.directPhotoModel(for: input, options: recipe, tools: tools) == nil,
                      "\(format.title) 继续使用原有编码通道", into: &failures)
            }
            try await verifyWarmup(span, tools: tools, into: &failures)
            if tools.ffmpeg != nil {
                try await verifyDirectOutput(input, tools: tools, into: &failures)
                try await verifyPhotoAlpha(root, into: &failures)
                try await verifyConcurrentPhotoCaptures(root, into: &failures)
                try await verifySerialTTA(root, modelURL: span, into: &failures)
            }
            await CoreMLUpscaleRunner.releaseModels()
        } catch {
            failures.append("照片性能与本机校准自检：\(error.localizedDescription)")
        }
    }

    private static func verifyBenchmarkStorage(at root: URL, into failures: inout [String]) throws {
        let store = BenchmarkStore(environment: ["JGV_UI_SMOKE_TEST_ROOT": root.path])
        check(store.load() == nil, "隔离校准不读取用户目录", into: &failures)
        let samples = try UpscaleModel.allCases.flatMap(\.coreMLModelFilenames).map {
            try EngineBenchmarkReport.Measurement(String($0.dropLast(".mlmodelc".count)), width: 500, height: 500,
                                                  count: 4, seconds: 0.25, frames: false)
        }
        let rates = try InterpolationEngine.allCases.map {
            try EngineBenchmarkReport.Measurement($0.rawValue, width: 1280, height: 720, count: 24,
                                                  seconds: $0 == .rife ? 2 : 1, frames: true)
        }
        let report = EngineBenchmarkReport(models: samples, interpolation: rates, elapsedSeconds: 10)
        try store.save(report)
        let calibration = AIUpscaleCalibrationStore(defaults: nil)
        let key = AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: false)
        calibration.apply(store.load())
        let recipe = ProcessingOptions(scale: 2, model: .photoFast)
        let photo = ImageUpscaleEstimate.summary(for: [ImageWorkload(width: 6000, height: 4000)],
            options: recipe, measured: calibration.secondsPerInputMegapixel)
        let workload = [VideoWorkload(frameCount: 300, width: 1280, height: 720, duration: 10)]
        let movie = VideoUpscaleEstimate.summary(for: workload, options: recipe, measured: calibration.secondsPerInputMegapixel)
        let tools = ToolLocator.discover()
        let files = [root.appendingPathComponent("sample.mp4")]
        let seed = QueueTimeEstimate(inputs: files, mode: .videoEnhance, options: recipe, tools: tools,
                                         workloads: workload, upscale: movie, interpolation: 200)
        func initial(
            selected: [URL] = files, queue: [URL]? = files, mode: TaskMode = .videoEnhance,
            options: ProcessingOptions = recipe, computing: Bool = false, retrying: Bool = false
        ) -> Double? {
            seed?.seconds(selected: selected, queued: queue, mode: mode, options: options,
                          tools: tools, computing: computing, retrying: retrying)
        }
        var changed = recipe
        changed.interpolationFactor = 4
        check(abs((initial() ?? 0) - 269.12) < 0.001 && initial(queue: nil) == nil
              && initial(computing: true) == nil && initial(retrying: true) == nil,
              "仅完整且就绪的视频估时进入计时器，排除试做和重试", into: &failures)
        let photos = QueueTimeEstimate(inputs: files, options: recipe, tools: tools, image: photo)
        func photoSeed(_ options: ProcessingOptions, queue: [URL]?, retry: Bool = false) -> Double? {
            photos?.seconds(selected: files, queued: queue, mode: .imageUpscale, options: options, tools: tools,
                            computing: false, retrying: retry)
        }
        check(photoSeed(recipe, queue: files) == 6 && photoSeed(changed, queue: files) == nil
              && photoSeed(recipe, queue: nil) == nil && photoSeed(recipe, queue: files, retry: true) == nil
              && QueueTimeEstimate(inputs: files + files, options: recipe, tools: tools, image: photo) == nil,
              "照片估时按实际队列与配方匹配，拒绝试做、重试和元数据不全的队列", into: &failures)
        var timer = ProcessingTimeEstimate(start: 0, estimatedSeconds: initial())
        var uncalibrated = ProcessingTimeEstimate(start: 0, estimatedSeconds: initial(queue: nil))
        let observed = uncalibrated.sample(progress: 0.1, at: 4).remaining
        let calibrated = timer.sample(progress: 0.1, at: 4).remaining
        check(observed == 36 && (calibrated ?? 0) > 200,
              "完整视频先验进入计时器并实际改变任务剩余时间", into: &failures)
        let other = [root.appendingPathComponent("other.mp4")]
        check(initial(selected: other) == nil && initial(queue: other) == nil
              && initial(mode: .videoUpscale) == nil && initial(options: changed) == nil,
              "素材、运行队列、任务或参数变化后拒绝旧估时", into: &failures)
        let extra = Array(repeating: files[0], count: 501)
        let tooMany = Array(repeating: workload[0], count: 501)
        check(QueueTimeEstimate(inputs: extra, mode: .videoInterpolate, options: recipe, tools: tools,
                  workloads: tooMany, upscale: nil, interpolation: 10) == nil
              && QueueTimeEstimate(inputs: files, mode: .videoInterpolate, options: recipe, tools: tools,
                  workloads: [], upscale: nil, interpolation: 10) == nil
              && QueueTimeEstimate(inputs: files, mode: .videoEnhance, options: recipe, tools: tools,
                  workloads: workload, upscale: movie, interpolation: nil) == nil,
              "拒绝超过 500 项、元数据不全或补帧未测的初始估时", into: &failures)
        check(photo?.seconds == 6 && photo?.isMeasuredOnThisMac == true && movie?.isMeasuredOnThisMac == true
              && abs((movie?.seconds ?? 0) - 69.12) < 0.001, "校准同时驱动照片与视频超分估时", into: &failures)
        let excluded = [AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: true),
                        AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: false, usesCoreML: false)]
        check(excluded.allSatisfy { calibration.secondsPerInputMegapixel(for: $0) == nil },
              "基准不会覆盖 TTA 或 ncnn 速度", into: &failures)
        var settings = recipe
        settings.interpolationFactor = 2
        for engine in InterpolationEngine.allCases {
            settings.interpolationSettings.engine = engine
            let duration = VideoUpscaleEstimate.interpolationSeconds(for: workload, mode: .videoInterpolate,
                options: settings, report: calibration.benchmarkReport)
            let enhanced = VideoUpscaleEstimate.interpolationSeconds(for: workload, mode: .videoEnhance,
                options: settings, report: calibration.benchmarkReport)
            check(duration == (engine == .rife ? 50 : 25) && enhanced == (engine == .rife ? 200 : 100),
                  "补帧按引擎、帧率与实际放大面积估时", into: &failures)
        }
        calibration.record(AIUpscaleCostSample(key: key, secondsPerInputMegapixel: 0.3))
        check(calibration.secondsPerInputMegapixel(for: key) == 0.3, "后续真实任务校准优先", into: &failures)
        let invalid = EngineBenchmarkReport(models: [], interpolation: rates, elapsedSeconds: 1)
        do {
            try store.save(invalid)
            check(false, "不完整的基准不能覆盖原有数据", into: &failures)
        } catch {
            check(store.load()?.models == samples, "拒绝不完整的校准并保留原有数据", into: &failures)
        }
    }

    private static func verifyWarmup(_ span: URL, tools: ToolchainStatus, into failures: inout [String]) async throws {
        await CoreMLUpscaleRunner.releaseModels()
        let cancelled = Task(priority: .background) { try await CoreMLUpscaleRunner.prewarm(span) }
        cancelled.cancel()
        _ = await cancelled.result
        check(await CoreMLUpscaleRunner.cachedModels().isEmpty, "模型选择防抖允许取消", into: &failures)
        await CoreMLUpscaleRunner.setMemoryConstrained(true)?.value
        try? await CoreMLUpscaleRunner.prewarm(span, delay: .zero)
        CoreMLUpscaleRunner.setMemoryConstrained(false)
        check(await CoreMLUpscaleRunner.cachedModels().isEmpty, "内存压力解除前禁止预热重新占用缓存", into: &failures)
        try await CoreMLUpscaleRunner.prewarm(span, delay: .zero)
        check(await CoreMLUpscaleRunner.cachedModels() == [span], "预热实际加载并执行 SPAN", into: &failures)
        let anime = ProcessingOptions(scale: 2, model: .anime)
        if let two = tools.coreMLModelURL(for: anime, inferenceScale: 2),
           let three = tools.coreMLModelURL(for: anime, inferenceScale: 3) {
            for url in [two, span, three] { try await CoreMLUpscaleRunner.prewarm(url, delay: .zero) }
            check(await CoreMLUpscaleRunner.cachedModels() == [span, three],
                  "预热与前台模型共享两项最近使用缓存", into: &failures)
        }
        await CoreMLUpscaleRunner.setMemoryConstrained(true)?.value
        check(await CoreMLUpscaleRunner.cachedModels().isEmpty, "内存紧张时释放预热模型", into: &failures)
        CoreMLUpscaleRunner.setMemoryConstrained(false)
    }

    private static func verifyDirectOutput(_ input: URL, tools: ToolchainStatus, into failures: inout [String]) async throws {
        let root = input.deletingLastPathComponent()
        let width = 1051, height = 1013
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for x in 0..<width {
            context.setFillColor(red: CGFloat(x) / CGFloat(width), green: 0.35, blue: CGFloat(x % 257) / 256, alpha: 1)
            context.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        let destination = CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil)!
        let metadata: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "本机测试"],
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.02],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N"]
        ]
        CGImageDestinationAddImage(destination, context.makeImage()!, metadata as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.noFrames }
        var recipe = ProcessingOptions(scale: 2, model: .photoFast)
        recipe.outputDirectory = root
        let processor = MediaProcessor()
        let results = try await processor.process(inputs: [input], mode: .imageUpscale, options: recipe) { _ in }
        guard let output = results.first else { throw ProcessorError.noFrames }
        let reference = root.appendingPathComponent("reference.png")
        try await processor.runFaithfulUpscale(tools: tools, input: input, output: reference, options: recipe,
            inferenceScale: 2, start: 0, end: 1, stage: "校验", inputMegapixels: nil, longestEdge: width, progress: { _ in })
        func pixels(_ file: URL) throws -> Data {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  image.width == width * 2, image.height == height * 2,
                  let buffer = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                    bytesPerRow: image.width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { throw ProcessorError.noFrames }
            buffer.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return Data(bytes: buffer.data!, count: image.width * image.height * 4)
        }
        check(try pixels(output) == pixels(reference), "分段 PNG 与原生 ImageIO 路径逐像素一致", into: &failures)
        let properties = ImageMetadata.sourceProperties(at: output)
        let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
        check(exif?[kCGImagePropertyExifExposureTime] != nil && !ImageMetadata.hasLocationData(at: output)
              && (exif?[kCGImagePropertyExifPixelXDimension] as? Int) == width * 2
              && (exif?[kCGImagePropertyExifPixelYDimension] as? Int) == height * 2,
              "分段 PNG 保留拍摄信息、重写 EXIF 尺寸并默认剔除位置", into: &failures)
        try ImageOutputEncoder.validateEncoded(output, expectedWidth: width * 2, expectedHeight: height * 2, expectsAlpha: false)
        let metrics = try ImageQualityAuditor.audit(input: input, output: output, profile: .faithful)
        check(metrics.lumaCorrelation > 0.95, "直写落盘结果可完整解码并通过质量审计", into: &failures)
        try verifyPhotoCorruption(input: input, output: output, into: &failures)
    }

    private static func verifyPhotoAlpha(_ root: URL, into failures: inout [String]) async throws {
        let input = root.appendingPathComponent("alpha.png")
        let context = CGContext(data: nil, width: 160, height: 80, bitsPerComponent: 8, bytesPerRow: 640,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.clear(CGRect(x: 0, y: 0, width: 160, height: 80))
        context.setFillColor(red: 0.8, green: 0.2, blue: 0.25, alpha: 1)
        context.fill(CGRect(x: 30, y: 5, width: 100, height: 70))
        let destination = CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.noFrames }
        var options = ProcessingOptions(imageOutputFormat: .jpeg, scale: 2, model: .photoFast)
        options.imageColorSpace = .source
        options.outputDirectory = root.appendingPathComponent("alpha-out")
        let processor = MediaProcessor()
        let results = try await processor.process(inputs: [input], mode: .imageUpscale, options: options) { _ in }
        guard let file = results.first else { throw ProcessorError.noFrames }
        try ImageOutputEncoder.validateEncoded(file, expectedWidth: 320, expectedHeight: 160, expectsAlpha: true)
        check(file.pathExtension == "png" && ImageMetadata.workingColorSpace(at: file, preference: .source).isWideGamutRGB,
              "实际直写保留 P3 与透明像素，JPEG 回退 PNG", into: &failures)
        let cancelled = root.appendingPathComponent("cancelled")
        options.outputDirectory = cancelled
        do {
            _ = try await processor.process(inputs: [input], mode: .imageUpscale, options: options) { update in
                if update.stage == "质量闸门" && update.fraction >= 0.99 { processor.cancel() }
            }
            check(false, "质量审计后取消必须阻止发布", into: &failures)
        } catch ProcessorError.cancelled {
            check(try FileManager.default.contentsOfDirectory(atPath: cancelled.path).isEmpty,
                  "最终质量审计后取消仍不发布且无暂存残留", into: &failures)
        }
    }
}
