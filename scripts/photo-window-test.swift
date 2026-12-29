import AppKit
import CoreGraphics
import Foundation
import JiGuangVisionCore
import SwiftUI
@testable import JiGuangVisionMac

private func require(_ success: Bool, _ message: String) throws {
    if !success { throw ProcessorError.invalidMedia(message) }
}

/// Real Debug AppModel, native inspector, canvas and queue. Events stay in
/// this isolated process, with no access to a user's own document/settings.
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
        let child = env["JGV_PHOTO_WINDOW_CHILD"] == "1"
        let bundle = root.appendingPathComponent("PhotoHarness.app", isDirectory: true)
        let log = root.appendingPathComponent("window.log")
        let marker = root.appendingPathComponent("window.passed")
        if child {
            guard Bundle.main.bundleURL.standardizedFileURL == bundle else { exit(2) }
            let fd = open(log.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { exit(2) }
            _ = dup2(fd, STDOUT_FILENO)
            _ = dup2(fd, STDERR_FILENO)
            close(fd)
            alarm(170)
        }
        let app = NSApplication.shared
        _ = app.setActivationPolicy(child ? .regular : .accessory)
        Task { @MainActor in
            do {
                if !child {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    configuration.createsNewApplicationInstance = true
                    configuration.addsToRecentItems = false
                    configuration.arguments = inputs.map(\.path)
                    var environment = env.filter {
                        $0.key.hasPrefix("JGV_") || ["PATH", "HOME", "CFFIXED_USER_HOME", "TMPDIR"].contains($0.key)
                    }
                    environment["JGV_PHOTO_WINDOW_CHILD"] = "1"
                    configuration.environment = environment
                    let previous = NSWorkspace.shared.frontmostApplication
                    let instance = try await NSWorkspace.shared.openApplication(at: bundle, configuration: configuration)
                    try require(instance.bundleURL?.standardizedFileURL == bundle, "未能启动隔离测试应用")
                    instance.activate(options: [])
                    for _ in 0..<1800 where !instance.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
                    if !instance.isTerminated { instance.forceTerminate() }
                    if instance.isActive { previous?.activate(options: []) }
                    if let data = try? Data(contentsOf: log) { FileHandle.standardOutput.write(data) }
                    try require(instance.isTerminated && FileManager.default.fileExists(atPath: marker.path),
                                "隔离照片窗口验收未完成")
                    exit(0)
                }
                try await run(root: root, normal: inputs[0], rotated: inputs[1])
                try Data("OK".utf8).write(to: marker, options: .atomic)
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
        try await checkFocusCanvas(model, input: normal)
        // LocalPerformance observes objectWillChange and can schedule a
        // replacement for the first, debounced estimate after this turn.
        func settledEstimate() async throws -> ImageUpscaleEstimateSummary {
            for _ in 0..<480 {
                try await Task.sleep(for: .milliseconds(25))
                if model.imageWorkloadTask == nil, let estimate = model.imageUpscaleEstimate,
                   model.imageQueueTimeEstimate?.seconds(selected: model.selectedFiles, queued: model.selectedFiles,
                       mode: model.mode, options: model.options, tools: model.toolStatus, computing: false,
                       retrying: false) == estimate.seconds { return estimate }
            }
            throw ProcessorError.invalidMedia("等待当前配方的整批估时超时，\(model.options.photoAdjustments.summary)")
        }
        let firstEstimate = try await settledEstimate()
        let pixels = 108*192 + 144*256
        try require(firstEstimate.imageCount == 2 && firstEstimate.inputMegapixels == Double(pixels) / 1e6 &&
                    model.imageQueueTimeEstimate != nil, "估时没有按定向后的保留像素计算")
        model.options.photoAdjustments.crop.ratio = .square
        let square = try await settledEstimate()
        try require(square.imageCount == 2 && square.inputMegapixels == 2 * 193 * 193 / 1e6 &&
                    square.seconds != firstEstimate.seconds, "切换画幅没有刷新估时 \(firstEstimate) → \(square)")
        model.options.photoAdjustments = shared.photoAdjustments
        model.options.photoAdjustments.grainSeed = 101
        let changedSeed = try await settledEstimate()
        try require(changedSeed == firstEstimate, "仅改变种子不应改变推理时间")
        try require(model.imageQueueTimeEstimate?.seconds(selected: model.selectedFiles, queued: model.selectedFiles,
            mode: model.mode, options: model.options, tools: model.toolStatus, computing: false, retrying: false) != nil,
            "仅改变照片参数后，整批估时未绑定新配方")
        model.options.photoAdjustments = shared.photoAdjustments
        print("定向裁切估时 \(pixels) → \(2 * 193 * 193) 像素，更新种子仍使用当前配方")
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
        try require(model.imageWorkloadTask == nil && model.imageUpscaleEstimate == nil &&
                    model.imageQueueTimeEstimate == nil, "单项锁错误复用了全局估时")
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
        let global = model.options
        model.options.imageEngine = .generative
        for _ in 0..<1000 where model.isAnalyzingRecommendation { try await Task.sleep(for: .milliseconds(15)) }
        try require(model.canGeneratePreview, "全局引擎错误阻止锁定的忠实照片预览")
        model.options = global
        for _ in 0..<1000 where !model.canGeneratePreview { try await Task.sleep(for: .milliseconds(15)) }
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
        try require(preview.leftModel == .photoFast && preview.photoOutput.contains("386×386"),
                    "预览未使用当前锁定的模型或尺寸说明")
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
        try await checkAutomaticProtection(root)
    }

    @MainActor private static func checkFocusCanvas(_ model: AppModel, input: URL) async throws {
        let canvas = WorkspaceCanvas(url: input, crop: model.options.photoAdjustments.crop,
            scale: model.options.scale, canPoint: model.canPointPhotoFocus(for: input),
            onFocus: { model.setPhotoFocus($0, for: input) },
            onLoadStarted: { model.workspacePreviewDidStart(input) }, onTimeChanged: { _ in },
            onLoadCompleted: { model.workspacePreviewDidFinish(input, media: $0) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: canvas)
        let previous = NSWorkspace.shared.frontmostApplication
        window.center()
        if #available(macOS 14, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        defer {
            window.orderOut(nil)
            if NSApp.isActive { previous?.activate(options: []) }
        }
        for _ in 0..<100 where !window.isKeyWindow { try await Task.sleep(for: .milliseconds(25)) }
        try require(window.isKeyWindow, "隔离照片原图窗口未获得键盘焦点")
        try await Task.sleep(for: .milliseconds(350))
        window.contentView?.layoutSubtreeIfNeeded()
        try require(model.canPointPhotoFocus(for: input), "照片预览完成后无法选择焦点")
        for (n, type) in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp].enumerated() {
            let point = n == 0 ? CGPoint(x: 210, y: 140) : CGPoint(x: 500, y: 310)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: n + 1, clickCount: 1, pressure: 1) else {
                throw ProcessorError.invalidMedia("无法创建照片画布拖动事件")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(250))
        let crop = model.options.photoAdjustments.crop
        try require((0.75...0.85).contains(crop.x) && (0.15...0.35).contains(crop.y),
                    "原图画布拖动未到达焦点 \(crop.x), \(crop.y)")
        print("原图画布接收拖动，从左 \(crop.x)，从上 \(crop.y)")
    }

    @MainActor private static func checkAutomaticProtection(_ root: URL) async throws {
        for faces in [false, true] {
            let name = faces ? "人脸" : "文字"
            let input = root.appendingPathComponent(name + ".png")
            var found = false
            for glyph in (faces ? ["👨🏻", "👩🏽", "🧑🏼‍🦱", "👩", "👨🏽‍💼", "🧔🏻", "😐", "👩🏼‍🦳", "🧑"] : ["PHOTO 2026"]) {
                let image = NSImage(size: NSSize(width: 320, height: 320))
                image.lockFocus()
                NSColor.gray.setFill()
                NSRect(x: 0, y: 0, width: 320, height: 320).fill()
                let ink = NSAttributedString(string: glyph, attributes: [
                    .font: NSFont.boldSystemFont(ofSize: faces ? 240 : 38), .foregroundColor: NSColor.white])
                ink.draw(at: CGPoint(x: (320 - ink.size().width)/2, y: (320 - ink.size().height)/2))
                image.unlockFocus()
                guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                      let bytes = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else {
                    throw ProcessorError.invalidMedia("无法生成本机字体样本")
                }
                try bytes.write(to: input)
                let source = try PhotoFidelityProcessor.orientedImage(at: input)
                let detected = try faces ? PhotoFidelityProcessor.detectFaces(in: source)
                                         : PhotoFidelityProcessor.detectText(in: source)
                guard let box = detected.first else { continue }
                var settings = ProcessingOptions(scale: 2, model: .photoFast, outputDirectory: root,
                                                 imageAIStrength: 0, imageProtectionFeatherRadius: 0)
                settings.photoAdjustments.crop = PhotoCrop(ratio: .free, position: .focus,
                                                         x: 1, y: 1, width: 0.84, height: 0.87)
                func export(_ recipe: ProcessingOptions) async throws -> [UInt8] {
                    let results = try await MediaProcessor().process(inputs: [input], mode: .imageUpscale, options: recipe) { _ in }
                    guard let file = results.first else { throw ProcessorError.invalidMedia("自动保护未生成结果") }
                    let image = try PhotoFidelityProcessor.orientedImage(at: file)
                    let w = image.width, h = image.height
                    guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
                        let data = context.data else { throw ProcessorError.invalidMedia("无法读取自动保护画布") }
                    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                    return withExtendedLifetime(context) {
                        Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: w*h*4))
                    }
                }
                let base = try await export(settings)
                settings.protectImageFaces = faces
                settings.protectImageText = !faces
                settings.imageAIStrength = 0.73
                settings.photoAdjustments.preDenoise = .standard
                settings.photoAdjustments.grainPercent = 100
                settings.photoAdjustments.sharpen = .standard
                let actual = try await export(settings)
                let w = Int((Double(source.width) * 0.84).rounded())
                let h = Int((Double(source.height) * 0.87).rounded())
                func edge(_ value: Double, _ size: Int, _ kept: Int) -> Int {
                    min(2*kept, max(0, Int((2 * (value * Double(size) - Double(size - kept))).rounded())))
                }
                let left = edge(box.x, source.width, w), right = edge(box.x + box.width, source.width, w)
                let top = edge(box.y, source.height, h), bottom = edge(box.y + box.height, source.height, h)
                try require(actual.count == w*h*16 && base.count == actual.count && base != actual &&
                            left < right && top < bottom, "\(name) 自动保护缺少有效对照")
                for y in top..<bottom {
                    let range = (y*w*2 + left)*4..<(y*w*2 + right)*4
                    try require(base[range] == actual[range], "\(name) 保护区第 \(y) 行被改变")
                }
                print("Vision 自动\(name) 实测 \((right-left)*(bottom-top)) 个框内像素与无调整插值一致，框外发生变化")
                found = true
                break
            }
            try require(found, "本机 Vision 未发现有效\(name)正例")
        }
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
