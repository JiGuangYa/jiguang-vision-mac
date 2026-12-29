import AppKit
import CoreGraphics
import Foundation
import JiGuangVisionCore
import SwiftUI
@testable import JiGuangVisionMac

private func require(_ success: Bool, _ message: String) throws {
    if !success { throw ProcessorError.invalidMedia(message) }
}

/// Real Debug AppModel, native inspector and queue. No installed app, event
/// injection, panel automation or changes to a user's own document/settings.
@main
struct PhotoWindowTests {
    @MainActor static func main() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["JGV_UI_SMOKE_TEST_ROOT"], path == env["HOME"], path == env["CFFIXED_USER_HOME"],
              env["JGV_ISOLATED_TOOL_DISCOVERY"] == "1", CommandLine.arguments.count == 3 else { exit(2) }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let inputs = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0).standardizedFileURL }
        guard root.lastPathComponent.hasPrefix("photo-tests-"),
              inputs.allSatisfy({ $0.deletingLastPathComponent() == root }) else { exit(2) }
        let app = NSApplication.shared
        _ = app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await run(root: root, normal: inputs[0], rotated: inputs[1])
                print("原生照片状态验收通过")
                exit(0)
            } catch {
                print("原生照片状态验收失败 \(error)")
                exit(1)
            }
        }
        app.run()
    }

    @MainActor private static func run(root: URL, normal: URL, rotated: URL) async throws {
        let model = AppModel()
        try require(model.processInstanceLease.isHeld, "隔离应用实例锁不可用")
        let destination = root.appendingPathComponent("成品", isDirectory: true)
        var shared = ProcessingOptions(scale: 2, model: .photoFast, outputDirectory: destination)
        shared.photoAdjustments.crop = PhotoCrop(ratio: .portrait9, position: .focus)
        shared.photoAdjustments.grainPercent = 18
        shared.photoAdjustments.grainSeed = 108
        shared.photoAdjustments.sharpen = .light
        model.options = shared
        model.addURLs([normal, rotated])
        model.selectQueueItems([normal])
        let loaded = try await WorkspaceMediaLoader.shared.load(normal)
        model.workspacePreviewDidFinish(normal, media: loaded)
        let panel = InspectorPanel(model: model, displayCatalog: DisplayCatalog(), openImageProtectionEditor: {})
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 370, height: 780),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: panel)
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        window.contentView?.layoutSubtreeIfNeeded()
        try require((window.contentView?.fittingSize.width ?? 0) > 0 && model.canPointPhotoFocus(for: normal), "检查器或点选不可用")
        model.setPhotoFocus(CGPoint(x: 1.01, y: -0.1), for: normal)
        shared.photoAdjustments.crop.x = 1
        shared.photoAdjustments.crop.y = 0
        try require(model.options == shared && model.workspacePreviewPixelSize == CGSize(width: 323, height: 193),
                    "边缘焦点没有正确限位，或原图像素尺寸不正确")
        model.selectQueueItems([rotated])
        let original = try await WorkspaceMediaLoader.shared.load(rotated)
        model.workspacePreviewDidFinish(rotated, media: original)
        var locked = shared
        locked.imageOutputFormat = .tiff
        locked.imageAIStrength = 0.55
        locked.photoAdjustments.crop = PhotoCrop(ratio: .square, position: .focus, x: 0, y: 1)
        locked.photoAdjustments.preDenoise = .standard
        locked.photoAdjustments.sharpen = .standard
        locked.photoAdjustments.grainPercent = 82
        locked.photoAdjustments.grainSeed = 3189
        let preset = ProcessingPreset(name: "右图单独设置", mode: .imageUpscale, options: locked)
        let presetFile = root.appendingPathComponent("单项.jgvpreset")
        let store = ProcessingPresetStore(fileURL: root.appendingPathComponent("test-presets.json"))
        try store.export(preset, to: presetFile)
        model.lockQueueSelection(to: try store.importPreset(from: presetFile))
        model.setPhotoFocus(CGPoint(x: 0.8, y: 0.3), for: rotated)
        try require(model.options == shared && model.queuePresetLocks[rotated]?.options.photoAdjustments == locked.photoAdjustments,
                    "单项锁被全局点选覆盖")
        let manual = ImageProtectionSelection(input: rotated, sourceSHA256: try PhotoFidelityProcessor.sourceSHA256(rotated),
            rectangles: [.init(x: 0.125, y: 0.125, width: 0.5, height: 0.375)])
        model.isEditingImageProtection = true
        try require(model.saveImageProtection(manual, featherRadius: 7), "无法保存原图框选")
        model.isEditingImageProtection = false
        for _ in 0..<1000 where !model.canGeneratePreview { try await Task.sleep(for: .milliseconds(15)) }
        try require(model.canGeneratePreview, "局部比较入口不可用")
        model.generatePreview()
        model.cancelPreview()
        await model.previewTask?.value
        try require(model.previewComparison == nil && model.canGeneratePreview, "取消预览后未释放处理器")
        model.generatePreview()
        await model.previewTask?.value
        guard let preview = model.previewComparison else {
            throw ProcessorError.invalidMedia("局部比较失败 \(model.alertMessage ?? "")")
        }
        try require(preview.cropKind.contains("手动保护区") && preview.cropKind.contains("左上 0,64 · 193×193"),
                    "选区预览没有按锁定配方取交集 \(preview.cropKind)")
        for url in [preview.leftURL, preview.rightURL] {
            try require(ComparisonImagePipeline.pixelSize(at: url) == .init(width: 386, height: 386),
                        "保护区预览尺寸不符")
            try checkProtectedPixel(url)
        }
        print("双模型预览 \(preview.cropKind)，均保留受保护的 P3 原图 16 位通道值")
        model.closePreview()
        try require(!FileManager.default.fileExists(atPath: preview.workingDirectory.path), "关闭预览后遗留文件")

        // Trigger a real fingerprint failure on the locked item without ever
        // touching an external file. Restore the fixture for a genuine retry.
        let bytes = try Data(contentsOf: rotated)
        var changed = bytes
        changed.append(0)
        try changed.write(to: rotated, options: .atomic)
        try require(await model.beginProcessing(preservingCompletedOutputs: false), "首轮任务未启动")
        await model.processingTask?.value
        await model.reviewTask?.value
        guard let retry = model.retryPlan, retry.inputs == [rotated], model.queuePresetLocks[rotated] != nil,
              model.imageResults.count == 1, let first = model.imageResults.first else {
            throw ProcessorError.invalidMedia("首轮未正确隔离失败 \(model.failedItems.map(\.message))")
        }
        try require(first.outputSize == .init(width: 216, height: 384) &&
                    first.sourceRegion == CGRect(x: 215.0/323, y: 0, width: 108.0/323, height: 192.0/193) &&
                    first.output.lastPathComponent.contains("crop9x16-p1.0_0.0"), "全局配方裁切成品或原图映射不符")
        try bytes.write(to: rotated, options: .atomic)
        model.options.photoAdjustments.grainSeed = 999
        try require(await model.beginProcessing(retry: retry, preservingCompletedOutputs: true), "失败重试未启动")
        await model.processingTask?.value
        await model.reviewTask?.value
        guard model.failedItems.isEmpty, let second = model.imageResults.first(where: { $0.input == rotated }) else {
            throw ProcessorError.invalidMedia("锁定原图重试失败 \(model.failedItems.map(\.message))")
        }
        try require(second.outputSize == .init(width: 386, height: 386) &&
                    second.sourceRegion == CGRect(x: 0, y: 64.0/257, width: 1, height: 193.0/257) &&
                    second.output.lastPathComponent.contains("crop1x1-p0.0_1.0"), "重试时丢失锁定配方或方向")
        try checkProtectedPixel(second.output)
        let records = try await model.historyStore.load()
        guard records.count == 2, let saved = records.first(where: { $0.input == rotated }),
              let other = records.first(where: { $0.input == normal }) else {
            throw ProcessorError.invalidMedia("历史没有准确记录两个成品")
        }
        try require(saved.options.photoAdjustments == locked.photoAdjustments &&
                    saved.options.imageProtectionSelections == [manual] && saved.presetName == preset.name &&
                    saved.inputSize?.description == "193×257" && saved.outputSize?.description == "386×386" &&
                    other.options.photoAdjustments == shared.photoAdjustments, "历史参数或尺寸与实际成品不一致")
        model.addURLs([rotated])
        model.reuseHistory(saved)
        try require(model.options.photoAdjustments == locked.photoAdjustments && model.options.outputDirectory == destination &&
                    model.options.imageProtectionSelections == [manual], "复用历史时丢失文件保护或照片配方")
        print("全局 216×384，锁定项重试 386×386，结果区域、文件名、历史记录、保护指纹和复用配方一致")
    }

    private static func checkProtectedPixel(_ url: URL) throws {
        let image = try PhotoFidelityProcessor.orientedImage(at: url)
        let format = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard image.bitsPerComponent == 16, let colorSpace = CGColorSpace(name: CGColorSpace.displayP3),
              let context = CGContext(data: nil, width: 386, height: 386, bitsPerComponent: 16, bytesPerRow: 386*8,
                                      space: colorSpace, bitmapInfo: format),
              let data = context.data else { throw ProcessorError.invalidMedia("无法读取 16 位保护区") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: 386, height: 386))
        let pixels = data.assumingMemoryBound(to: UInt16.self)
        // Source (44, 76) is in block index 5 + 17 after the EXIF 6 turn.
        let i = 4 * ((76 - 64) * 2 * 386 + 44 * 2)
        try require(pixels[i] == 35573 && pixels[i+1] == 2396 && pixels[i+2] == 4276, "裁切交集保护区低位丢失")
    }
}
