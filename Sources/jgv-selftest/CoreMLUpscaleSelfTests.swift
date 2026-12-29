import CoreGraphics
import CoreML
import Foundation
import ImageIO
import JiGuangVisionCore
import os

extension SelfTest {
    static func runCoreMLUpscaleTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-coreml-upscale-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try testUpscaleRouting(root, into: &failures)
            try testUpscaleTiles(into: &failures)
            let directories = [
                URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("vendor/models/coreml"),
                URL(fileURLWithPath: "/Users/jiguang/Projects/jiguang-vision-mac/vendor/models/coreml")
            ]
            if let models = directories.first(where: {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent("span-photo-x2.mlmodelc").path)
            }) {
                try await testRealUpscale(root: root, models: models, into: &failures)
            }
        } catch {
            failures.append("Core ML 超分自检：\(error.localizedDescription)")
        }
    }

    private static func testUpscaleRouting(_ root: URL, into failures: inout [String]) throws {
        let fm = FileManager.default
        let models = root.appendingPathComponent("models/coreml", isDirectory: true)
        let tools = root.appendingPathComponent("tools")
        try fm.createDirectory(at: tools, withIntermediateDirectories: true)
        for tool in ["ffmpeg", "ffprobe"] {
            try fm.createSymbolicLink(at: tools.appendingPathComponent(tool), withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        }
        let cases: [(UpscaleModel, [Int], [String], [Double])] = [
            (.photoFast, [2, 4, 4], ["span-photo-x2", "realesr-general-wdn-x4v3"], [0.16, 0.26, 0.26]),
            (.fidelity, [2, 4, 4], ["realesrgan-x2plus", "realesrnet-x4plus"], [0.82, 3.2, 3.2]),
            (.general, [4, 4, 4], ["realesrgan-x4plus"], [3.2, 3.2, 3.2]),
            (.animeDetailed, [4, 4, 4], ["realesrgan-x4plus-anime"], [1, 1, 1]),
            (.anime, [2, 3, 4], (2...4).map { "realesr-animevideov3-x\($0)" }, [0.15, 0.15, 0.15])
        ]
        for (model, scales, names, costs) in cases {
            for name in names {
                try fm.createDirectory(at: models.appendingPathComponent(name + ".mlmodelc"), withIntermediateDirectories: true)
            }
            check(model.coreMLModelFilenames == names.map { $0 + ".mlmodelc" } && model.isCoreMLAvailable(in: models),
                  "Core ML 模型清单 \(model.rawValue)", into: &failures)
            for i in 0..<3 {
                let scale = model.inferenceScale(for: i + 2)
                let key = AIUpscaleCostKey(model: model, requestedScale: i + 2, usesTTA: false)
                let fallback = AIUpscaleCostKey(model: model, requestedScale: i + 2, usesTTA: false, usesCoreML: false)
                check(scale == scales[i] && model.coreMLModelName(forInferenceScale: scale) == names[min(i, names.count - 1)]
                      && key.storageKey.hasPrefix("coreml-") && key.storageKey != fallback.storageKey
                      && VideoUpscaleEstimate.referenceSecondsPerInputMegapixel(for: key) == costs[i],
                      "\(model.rawValue) \(i + 2)× Core ML 路由、参考速度和校准隔离", into: &failures)
            }
        }
        var env = ["JGV_RESOURCES_DIR": root.path, "JGV_ISOLATED_TOOL_DISCOVERY": "1", "PATH": ""]
        let status = ToolLocator.discover(environment: env, applicationSupport: nil)
        let options = ProcessingOptions(scale: 2, model: .photoFast)
        check(status.coreMLUpscaleModels == models && status.realESRGAN == nil && status.realESRGANModels == nil
              && status.imageReady && status.videoUpscaleReady && status.isReady(for: .imageUpscale, options: options)
              && status.isReady(for: .videoUpscale, options: options)
              && status.missingSummary(for: .videoUpscale, options: options) == "环境已准备完成",
              "仅 Core ML 和媒体工具时图片与视频就绪", into: &failures)
        let legacy = InMemorySettingsBackend()
        legacy.set(["photo-fast-x2": 28], forKey: "JiGuangVisionMac.aiUpscaleSecondsPerMegapixel.v1")
        let store = AIUpscaleCalibrationStore(backend: legacy)
        let fastKey = AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: false)
        let ncnnKey = AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: false, usesCoreML: false)
        store.record(AIUpscaleCostSample(key: ncnnKey, secondsPerInputMegapixel: 8))
        check(store.secondsPerInputMegapixel(for: fastKey) == nil && store.secondsPerInputMegapixel(for: ncnnKey) == 8,
              "旧校准和新 ncnn 校准均不会污染 Core ML 估时", into: &failures)
        let record = CustomModelRecord(id: "demo", name: "demo", nativeScale: 2, paramBytes: 3, binBytes: 4,
                                       paramSHA256: "", binSHA256: "", importedAt: .distantPast)
        let custom = ProcessingOptions(scale: 2, model: .photoFast, customModelName: record.name)
        let both = ToolchainStatus(ffmpeg: tools, ffprobe: tools, realESRGAN: tools, realESRGANModels: nil,
                                   rife: nil, rifeModel: nil, coreMLUpscaleModels: models, customModels: [record])
        check(both.coreMLModelURL(for: custom, inferenceScale: 2) == nil && !status.isReady(for: .imageUpscale, options: custom)
              && both.isReady(for: .imageUpscale, options: custom), "自定义模型始终使用独立 ncnn 工具与用户模型目录", into: &failures)

        let span = models.appendingPathComponent("span-photo-x2.mlmodelc")
        try fm.removeItem(at: span)
        try Data().write(to: span)
        check(!UpscaleModel.photoFast.isCoreMLAvailable(in: models)
              && !status.isReady(for: .imageUpscale, options: options)
              && status.coreMLModelURL(for: options, inferenceScale: 4) != nil,
              "普通文件不能冒充编译模型，缺少 2× 不影响 4×", into: &failures)
        try fm.removeItem(at: span)
        try fm.createDirectory(at: span, withIntermediateDirectories: false)
        env["JGV_DISABLE_COREML_UPSCALE"] = "1"
        try fm.createDirectory(at: root.appendingPathComponent("models/realesrgan"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: tools.appendingPathComponent("realesrgan-ncnn-vulkan"),
                                  withDestinationURL: URL(fileURLWithPath: "/usr/bin/true"))
        let disabled = ToolLocator.discover(environment: env, applicationSupport: nil)
        let estimate = ImageUpscaleEstimate.summary(for: [ImageWorkload(width: 1000, height: 1000)],
                                                    options: options, tools: disabled, measured: { _ in nil })
        check(disabled.coreMLModelURL(for: options, inferenceScale: 2) == nil
              && disabled.isReady(for: .imageUpscale, options: options) && estimate?.seconds == 28 / 3.2,
              "JGV_DISABLE_COREML_UPSCALE=1 回退 ncnn 推理和参考速度", into: &failures)
    }

    private static func testUpscaleTiles(into failures: inout [String]) throws {
        for (w, h, count) in [(1, 1, 1), (253, 255, 1), (256, 256, 1), (448, 672, 6), (449, 673, 12)] {
            let plan = CoreMLTilePlan(width: w, height: h, tileWidth: 256, tileHeight: 256)
            var coverage = [Int](repeating: 0, count: w * h)
            for tile in plan.tiles {
                for row in tile.y {
                    for col in tile.x { coverage[row * w + col] += 1 }
                }
            }
            check(plan.tiles.count == count && coverage.allSatisfy { $0 == 1 }
                  && (w <= 256 || plan.tiles.allSatisfy { $0.left == 16 && $0.x.count <= 224 })
                  && (h <= 256 || plan.tiles.allSatisfy { $0.top == 16 && $0.y.count <= 224 }),
                  "Core ML 分块 \(w)×\(h) 覆盖一次且重叠区不写回", into: &failures)
        }
        check((-3...6).map { CoreMLTilePlan.reflect($0, length: 4) } == [3, 2, 1, 0, 1, 2, 3, 2, 1, 0]
              && CoreMLTilePlan.reflect(-511, length: 1) == 0, "Core ML 边缘及单像素镜像填充", into: &failures)
        check(CoreMLUpscalePixels.normalized.enumerated().allSatisfy { index, value in
            value == Float16(Float(index) / 255) && Int((Float(value) * 255).rounded()) == index
        }, "256 项 UInt8 / Float16 查表无损往返", into: &failures)

        let w = 19, h = 17
        let tiles = CoreMLTilePlan(width: w, height: h, tileWidth: 8, tileHeight: 8, overlap: 2).tiles
        let storage = UnsafeMutablePointer<Float16>.allocate(capacity: 480)
        storage.initialize(repeating: -1, count: 480)
        let tensor = try MLMultiArray(dataPointer: storage, shape: [1, 3, 8, 8], dataType: .float16,
                                      strides: [480, 160, 19, 2], deallocator: { $0.deallocate() })
        var rgba = Data(repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            rgba[4 * i] = UInt8(truncatingIfNeeded: i)
            rgba[4 * i + 1] = UInt8(i % w)
            rgba[4 * i + 2] = UInt8(i / w)
        }
        for passes in [1, 8] {
            var reconstructed = Data(repeating: 255, count: rgba.count)
            var orientations = Set<[Float16]>()
            for (index, tile) in tiles.enumerated() {
                var sums = [Float](repeating: 0, count: passes == 1 ? 0 : tile.x.count * tile.y.count * 3)
                for transform in 0..<passes {
                    CoreMLUpscalePixels.prepare(tensor, rgba: rgba, width: w, height: h, tile: tile, transform: transform)
                    if index == 1 {
                        orientations.insert([storage[0], storage[14], storage[7 * 19], storage[7 * 19 + 14]])
                    }
                    CoreMLUpscalePixels.write(tensor, tile: tile, transform: transform, scale: 1,
                                              width: w, rgba: &reconstructed, sums: &sums)
                }
            }
            check(reconstructed == rgba && storage[1] == -1 && orientations.count == passes,
                  "非连续 FP16 张量 \(passes) 方向变换、逆变换与跨块像素连续性", into: &failures)
        }
        let square = CoreMLTilePlan(width: 8, height: 8, tileWidth: 8, tileHeight: 8, overlap: 2).tiles[0]
        let constant = Data(repeating: 127, count: 8 * 8 * 4)
        var averaged = Data(repeating: 127, count: constant.count)
        var sums = [Float](repeating: 0, count: 8 * 8 * 3)
        for transform in 0..<8 {
            CoreMLUpscalePixels.prepare(tensor, rgba: constant, width: 8, height: 8, tile: square, transform: transform)
            CoreMLUpscalePixels.write(tensor, tile: square, transform: transform, scale: 1, width: 8, rgba: &averaged, sums: &sums)
        }
        check(averaged == constant && sums.allSatisfy { $0 == 8 * Float(CoreMLUpscalePixels.normalized[127]) },
              "恒定图像八方向 TTA 在浮点空间求和后精确还原", into: &failures)
        check(try CoreMLUpscalePixels.scaledAlpha(rgba, width: w, height: h, scale: 2) == nil,
              "全不透明输入跳过 Alpha 放大", into: &failures)
        for i in 0..<(w * h) { rgba[i * 4 + 3] = i % w < 5 ? 0 : (i % w < 12 ? 127 : 255) }
        let alpha = try CoreMLUpscalePixels.scaledAlpha(rgba, width: w, height: h, scale: 3)
        check(alpha?.count == w * h * 9 && alpha?.first == 0 && alpha?.last == 255 && alpha?.contains(127) == true,
              "Lanczos 放大独立透明、半透明和不透明平面", into: &failures)
    }

    private static func testRealUpscale(root: URL, models: URL, into failures: inout [String]) async throws {
        let input = root.appendingPathComponent("frames")
        let output = root.appendingPathComponent("upscaled")
        for folder in [input, output] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let width = 541, height = 103
        let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                               space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        func frame(_ index: Int, in folder: URL) -> URL { folder.appendingPathComponent("\(index).png") }
        for index in 0...1 {
            bitmap.clear(CGRect(x: 0, y: 0, width: width, height: height))
            for x in 0..<width {
                let t = CGFloat(x) / CGFloat(width)
                bitmap.setFillColor(red: t, green: 1 - t, blue: 0.25 + 0.2 * sin(t * 30),
                                    alpha: index == 0 ? 1 : min(1, max(0, (t - 0.1) * 2)))
                bitmap.fill(CGRect(x: x, y: 0, width: 1, height: height))
            }
            let target = CGImageDestinationCreateWithURL(frame(index, in: input) as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(target, bitmap.makeImage()!, nil)
            guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
        }
        let tools = ToolchainStatus(ffmpeg: nil, ffprobe: nil, realESRGAN: nil, realESRGANModels: nil,
                                    rife: nil, rifeModel: nil, coreMLUpscaleModels: models)
        let options = ProcessingOptions(scale: 2, model: .photoFast)
        let events = OSAllocatedUnfairLock(initialState: [ProgressUpdate]())
        let processor = MediaProcessor()
        try await processor.runFaithfulUpscale(tools: tools, input: input, output: output, outputIsDirectory: true,
                                               options: options, inferenceScale: 2, start: 0, end: 1, stage: "测试",
                                               inputMegapixels: nil, longestEdge: width) { event in
            events.withLock { $0.append(event) }
        }
        let updates = events.withLock { $0 }
        check(updates.contains { $0.fraction > 0 && $0.fraction < 0.5 }
              && updates.last?.aiCostSample?.key.usesCoreML == true
              && (updates.last?.aiCostSample?.secondsPerInputMegapixel ?? 0) > 0,
              "真实 SPAN 目录流水线逐块进度与纯推理测速", into: &failures)
        for index in 0...1 {
            let original = frame(index, in: input), result = frame(index, in: output)
            let audit = try ImageQualityAuditor.audit(input: original, output: result, profile: .faithful)
            let size = try ImageQualityAuditor.orientedPixelSize(at: result)
            let transparent = try ImageOutputEncoder.hasTransparentPixels(at: result)
            check(size.width == width * 2 && size.height == height * 2 && transparent == (index == 1)
                  && audit.alphaMeanAbsoluteError < 0.02 && audit.lumaCorrelation > 0.98
                  && ImageMetadata.workingColorSpace(at: result, preference: .source).name == CGColorSpace.displayP3,
                  "真实 SPAN 2× 保留 Display P3 和透明度并通过结构审计（帧 \(index)）", into: &failures)
        }
        func pixels(_ file: URL) throws -> [UInt8] {
            guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
            bitmap.interpolationQuality = .high
            bitmap.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return Array(UnsafeBufferPointer(start: bitmap.data!.assumingMemoryBound(to: UInt8.self), count: width * height * 4))
        }
        let before = try pixels(frame(0, in: input)), after = try pixels(frame(0, in: output))
        var error = 0.0
        for i in before.indices where i % 4 != 3 {
            let delta = Double(before[i]) - Double(after[i])
            error += delta * delta
        }
        let psnr = 10 * log10(255 * 255 * Double(width * height * 3) / max(error, 1e-9))
        check(psnr > 30, String(format: "真实 SPAN 缩回原尺寸的 RGB PSNR %.2f dB", psnr), into: &failures)

        let cancelled = root.appendingPathComponent("cancelled.png")
        do {
            try await processor.runFaithfulUpscale(tools: tools, input: frame(0, in: input), output: cancelled,
                                                   options: options, inferenceScale: 2, start: 0, end: 1, stage: "取消",
                                                   inputMegapixels: nil, longestEdge: width) { update in
                if update.fraction > 0 { processor.cancel() }
            }
            check(false, "真实 SPAN 应在首块完成后取消", into: &failures)
        } catch ProcessorError.cancelled {
            check(!FileManager.default.fileExists(atPath: cancelled.path), "真实 SPAN 首块后取消并清理输出", into: &failures)
        }
    }
}
