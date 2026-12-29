import AppKit
import CoreImage
import CoreML
import Foundation
import ImageIO
import JiGuangVisionCore

/// Linked against the tested SwiftPM product and the actual workspace loader.
@main
struct CameraRAWWorkflow {
    static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ProcessorError.invalidMedia(message) }
    }

    static func save(_ image: CGImage, to url: URL) throws {
        guard let file = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(file, image, nil)
        try require(CGImageDestinationFinalize(file), "无法写出实测像素")
    }

    static func main() async {
        do {
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
            let tools = ToolLocator.discover()
            let options = ProcessingOptions(model: .photoFast)
            try require(tools.imageReady && tools.isReady(for: .imageUpscale, options: options)
                        && tools.coreMLModelURL(for: options, inferenceScale: 2) != nil,
                        "未发现本轮照片 Core ML 模型")
            let input = root.appendingPathComponent("inputs/vertical.dNg")
            let level = root.appendingPathComponent("inputs/nested/level.DNG")
            try FileManager.default.createDirectory(at: level.deletingLastPathComponent(), withIntermediateDirectories: true)
            try CameraRAWFixture.write(input)
            try CameraRAWFixture.write(level, orientation: 1)
            try CameraRAWFixture.write(root.appendingPathComponent("cancel.DNG"), width: 3072, height: 2048)
            try CameraRAWFixture.write(root.appendingPathComponent("camera24.DNG"), width: 6048, height: 4032)
            // Two full bands plus a partial one. Independently write the
            // same camera raster with ImageIO for a whole-pixel comparison.
            try autoreleasepool {
                let bands = root.appendingPathComponent("bands.dng")
                try CameraRAWFixture.write(bands, orientation: 1, width: 1024, height: 640)
                try save(CameraRAW.render(at: bands).image, to: root.appendingPathComponent("reference.png"))
                try ImageQualityAuditor.writeOrientationNormalizedPNG(from: bands, to: root.appendingPathComponent("bands.png"))
            }
            for orientation in [2, 3, 4, 5, 7, 8] {
                try autoreleasepool {
                    let alternative = root.appendingPathComponent("direction.dng")
                    defer { try? FileManager.default.removeItem(at: alternative) }
                    try CameraRAWFixture.write(alternative, orientation: orientation)
                    let frame = try CameraRAW.render(at: alternative)
                    try save(frame.image, to: root.appendingPathComponent("direction-\(orientation).png"))
                }
            }
            try checkFinder([input, level])
            let sizes = try await WorkspaceImageMetadata.shared.sourceSizes(for: [input, level])
            let loads = await WorkspaceImageMetadata.shared.workloads(for: [input, level])
            try require(sizes[input] == ComparisonPixelSize(width: 256, height: 384) &&
                        sizes[level] == ComparisonPixelSize(width: 384, height: 256) &&
                        loads == [ImageWorkload(width: 256, height: 384), ImageWorkload(width: 384, height: 256)],
                        "工作区估时或目标尺寸误用缩略图")
            guard let filter = CIRAWFilter(imageURL: input), let preview = filter.previewImage else {
                throw ProcessorError.invalidMedia("缺少原生相机解码器或内嵌预览")
            }
            try require(filter.nativeSize == CGSize(width: 384, height: 256) &&
                        preview.extent.size == CGSize(width: 96, height: 64) && filter.orientation.rawValue == 6,
                        "DNG 传感器和嵌图不符合预期")
            print("CIRAWFilter \(filter.decoderVersion.rawValue) · 本机列举 \(CIRAWFilter.supportedCameraModels.count) 种机型 · 主图 384×256 · 嵌图 96×64")
            let workspace = WorkspaceMediaLoader()
            let row = try await workspace.load(input, maximumPixel: 120)
            let full = try await workspace.load(input)
            try require(row.image.width == 80 && row.image.height == 120 && !row.isVideo && !row.hasAlpha &&
                        row.pixelWidth == 256 && row.pixelHeight == 384 && full.image.width == 256 &&
                        full.image.height == 384 && full.image.bitsPerComponent == 16 &&
                        workspace.cachedMedia(for: input, maximumPixel: 120) != nil, "工作区图像预览异常")
            try save(row.image, to: root.appendingPathComponent("row.png"))
            try save(full.image, to: root.appendingPathComponent("workspace.png"))
            guard let review = await ComparisonImagePipeline.shared.raster(at: input, maximumPixelDimension: 180) else {
                throw ProcessorError.invalidMedia("无法读取结果对比原图")
            }
            try require(review.pixelSize == ComparisonPixelSize(width: 256, height: 384) &&
                        review.image.width == 120 && review.image.height == 180, "结果对比缩略尺寸异常")
            try save(review.image, to: root.appendingPathComponent("review.png"))
            try ImageQualityAuditor.writeOrientationNormalizedPNG(from: input, to: root.appendingPathComponent("normalized.png"))
            try ImageQualityAuditor.writeOrientationNormalizedPNG(from: level, to: root.appendingPathComponent("level.png"))
            try writeTensor(in: root)
            try await generativeBoundary(in: root, input: input)
            try await changedSource(in: root, input: input, replacement: level)
            try save(PhotoFidelityProcessor.orientedImage(at: input), to: root.appendingPathComponent("fidelity.png"))
            try await checkQueue(in: root, first: input)
            // An asymmetric box in the oriented image. The independent reader
            // compares its interior to the all-interpolation TIFF pixel by pixel.
            let selection = ImageProtectionSelection(input: input, sourceSHA256: try PhotoFidelityProcessor.sourceSHA256(input),
                rectangles: [ImageProtectionRectangle(x: 0.25, y: 0.125, width: 0.5, height: 0.25)])
            let protected = ProcessingOptions(imageOutputFormat: .tiff, model: .photoFast,
                outputDirectory: root.appendingPathComponent("protected"), imageProtectionSelections: [selection])
            _ = try await MediaProcessor().process(inputs: [input], mode: .imageUpscale, options: protected) { _ in }
            print("工作区、原图对比、保真原片、队列锁、重试及历史复用通过")
        } catch {
            FileHandle.standardError.write(Data("RAW 验收失败：\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func changedSource(in root: URL, input: URL, replacement: URL) async throws {
        let file = root.appendingPathComponent("replaced.dng")
        let output = root.appendingPathComponent("replaced")
        let data = try Data(contentsOf: replacement)
        try FileManager.default.copyItem(at: input, to: file)
        do {
            _ = try await MediaProcessor().process(inputs: [file], mode: .imageUpscale, options: .init(outputDirectory: output)) {
                if $0.stage == "相机 RAW 显影" { try? data.write(to: file, options: .atomic) }
            }
            throw ProcessorError.invalidMedia("未拒绝显影中的原件替换")
        } catch {
            try require(error.localizedDescription.contains("原图在读取期间发生变化") &&
                        (try FileManager.default.contentsOfDirectory(atPath: output.path)).isEmpty,
                        "替换相机文件后错误使用旧尺寸或旧元数据")
        }
        let media = try await WorkspaceMediaLoader.shared.load(file, maximumPixel: 96)
        try require(media.image.width == 96 && media.image.height == 64, "工作区未在替换后重新读图")
        print("检查信息后替换原件已拒绝，临时目录清理且工作区读到新版本")
    }

    // Exercise the same decoder and tile writer as both prediction lanes.
    // The independent FFmpeg/NumPy reader verifies every channel and sample.
    private static func writeTensor(in root: URL) throws {
        let url = root.appendingPathComponent("normalized.png")
        let image = try CoreMLUpscaleImage.decode(url, scale: 4, cameraRGB16: true)
        let tensor = try MLMultiArray(shape: [1, 3, 384, 256], dataType: .float16)
        let tile = CoreMLTilePlan(width: 256, height: 384, tileWidth: 256, tileHeight: 384).tiles[0]
        CoreMLUpscalePixels.prepare(tensor, image: image, tile: tile, transform: 0)
        let strides = tensor.strides.map(\.intValue)
        let samples = tensor.withUnsafeBytes { raw -> Data in
            let values = raw.bindMemory(to: Float16.self)
            var result = Data(capacity: 384 * 256 * 6)
            for channel in 0..<3 {
                for row in 0..<384 {
                    for column in 0..<256 {
                        let offset = channel * strides[1] + row * strides[2] + column * strides[3]
                        var value = values[offset].bitPattern.littleEndian
                        withUnsafeBytes(of: &value) { result.append(contentsOf: $0) }
                    }
                }
            }
            return result
        }
        try samples.write(to: root.appendingPathComponent("input.f16"))
    }

    // Empty, isolated model directories let the real generative entry reach
    // its header check. Model loading must fail, leaving no published file.
    private static func generativeBoundary(in root: URL, input: URL) async throws {
        let fm = FileManager.default
        let output = root.appendingPathComponent("generative")
        let observed = root.appendingPathComponent("generative-input.png")
        let options = ProcessingOptions(imageEngine: .generative, scale: 4, outputDirectory: output)
        var rejected = false
        do {
            _ = try await MediaProcessor().process(inputs: [input], mode: .imageUpscale, options: options) { progress in
                let fm = FileManager.default
                guard progress.stage == "加载生成式模型",
                      let work = try? fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
                        .first(where: { $0.lastPathComponent.hasPrefix(".jgv-image-") }) else { return }
                try? fm.copyItem(at: work.appendingPathComponent("oriented-input.png"), to: observed)
            }
        } catch { rejected = true }
        try require(rejected && fm.fileExists(atPath: observed.path) && (try fm.contentsOfDirectory(atPath: output.path)).isEmpty,
                    "生成式引擎未收到相机工作图或加载失败后未清理")
        do {
            _ = try await MediaProcessor().process(inputs: [root.appendingPathComponent("cancel.DNG")],
                                                    mode: .imageUpscale, options: options) { _ in }
            throw ProcessorError.invalidMedia("生成式画布超限未拒绝")
        } catch {
            try require(error.localizedDescription.contains("生成式工作画布过大") &&
                        (try fm.contentsOfDirectory(atPath: output.path)).isEmpty,
                        "生成式超限原片未在显影前拒绝")
        }
        print("生成式入口已读取转正工作图，空模型目录加载失败后清理，6 MP 输入按上限拒绝")
    }

    @MainActor
    private static func checkFinder(_ files: [URL]) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try require(board.writeObjects(files as [NSURL]), "无法创建测试拖入数据")
        var received = [URL]()
        let service = JiGuangServiceProvider { received = $0 }
        var error: NSString?
        service.processService(board, userData: "", error: &error)
        try require(error == nil && received.map(\.standardizedFileURL) == files,
                    "访达服务没有收到 RAW 原图文件")
        try require(PasteboardIntake.classify(PasteboardSnapshot(reading: board)) == .files(received),
                    "拖入的 RAW 原件被当成粘贴位图")
    }

    private static func checkQueue(in root: URL, first: URL) async throws {
        let broken = root.appendingPathComponent("retry.dng")
        try Data([0x49, 0x49, 42, 0]).write(to: broken)
        let files = [first, broken]
        let base = ProcessingOptions(model: .photoFast, outputDirectory: root.appendingPathComponent("queue"))
        let local = ProcessingOptions(imageOutputFormat: .jpeg, model: .photoFast, imageColorSpace: .sRGB)
        let file = root.appendingPathComponent("camera.jgvpreset")
        let presets = ProcessingPresetStore(fileURL: root.appendingPathComponent("presets.json"))
        try presets.export(ProcessingPreset(name: "相机兼容色彩", mode: .imageUpscale, options: local), to: file)
        let preset = try presets.preset(fromReference: file.path)
        var locks = QueuePresetLocks()
        locks.assign(preset, to: [broken])
        let history = ProcessingHistoryStore(fileURL: root.appendingPathComponent("history.json"))
        let writer = QueueHistoryWriter(store: history, ffprobe: nil)
        func run(_ session: PendingProcessingSession) async throws -> BatchProcessingReport {
            let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("\(session.identifier).json"))
            try store.save(session)
            guard let loaded = try store.load() else { throw CocoaError(.fileReadCorruptFile) }
            let queue = RunningQueue(session: loaded, store: store) { writer.submit($0) }
            return try await MediaProcessor().processQueue(queue, mode: loaded.mode, options: loaded.options) { _ in }
        }
        let report = try await run(PendingProcessingSession(mode: .imageUpscale, options: base,
                                                            remainingInputs: files, presetLocks: locks))
        guard report.completions.map(\.input) == [first], report.failures.map(\.input) == [broken],
              let retry = FailedRetryPlan(queue: MediaQueueState(files: files, locks: locks),
                                          failures: report.failures, mode: .imageUpscale) else {
            throw ProcessorError.invalidMedia("RAW 失败隔离异常：\(report.failures)")
        }
        try CameraRAWFixture.write(broken, orientation: 1)
        let retried = try await run(PendingProcessingSession(mode: .imageUpscale, options: base, remainingInputs: retry.inputs,
            presetLocks: retry.remainingQueue(after: report.failures).locks, retryPlan: retry))
        try require(retried.completions.map(\.input) == [broken] && retried.outputs.first?.pathExtension == "jpg",
                    "RAW 重试未沿用该项 JPEG 配方")
        try require(await writer.finish() == nil, "最近任务写入失败")
        let records = try await history.load()
        guard records.count == 2, let locked = records.first(where: { $0.input == broken }),
              let initial = records.first(where: { $0.input == first }) else { throw CocoaError(.fileReadCorruptFile) }
        let reused = locked.reusing(on: base, inputs: [broken])
        try require(initial.inputSize?.description == "256×384" && initial.outputSize?.description == "512×768" &&
                    initial.options.imageOutputFormat == .png && locked.inputSize?.description == "384×256" &&
                    locked.outputSize?.description == "768×512" && locked.presetName == preset.name &&
                    reused.imageOutputFormat == .jpeg && reused.imageColorSpace == .sRGB && reused.outputDirectory == base.outputDirectory,
                    "RAW 历史尺寸或复用配方错误")
    }
}
