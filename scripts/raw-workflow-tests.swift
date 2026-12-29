import AppKit
import CoreImage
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
            try checkFinder([input, level])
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
