import AppKit
import Foundation
import JiGuangVisionCore
import SwiftUI
@testable import JiGuangVisionMac

@MainActor
private func need(_ value: Bool, _ message: String) throws {
    guard value else { throw ProcessorError.invalidMedia(message) }
}

/// Match ContentView's result identity change so each arrow replaces the
/// focused canvas, rather than testing only the standalone Swift state.
private struct ReviewHost: View {
    @ObservedObject var model: AppModel
    let controller: ComparisonFullscreenController
    var body: some View {
        if let result = model.selectedImageResult {
            ResultComparisonView(result: result, model: model, fullscreen: controller)
                .id(result.id)
        }
    }
}

@MainActor
private func waitFor(_ message: String, _ satisfied: () -> Bool) async throws {
    for _ in 0..<400 {
        if satisfied() { return }
        try await Task.sleep(for: .milliseconds(25))
    }
    throw ProcessorError.invalidMedia(message)
}

@MainActor
private func sendKey(_ code: UInt16, to window: NSWindow, down: Bool = true,
                     modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) throws {
    let character: String
    switch code {
    case 49: character = " "
    case 53: character = "\u{1b}"
    case 123: character = "\u{f702}"
    case 124: character = "\u{f703}"
    default: throw ProcessorError.invalidOptions("不支持的测试按键")
    }
    guard let event = NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: modifiers,
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, characters: character, charactersIgnoringModifiers: character, isARepeat: repeated, keyCode: code) else {
        throw ProcessorError.invalidMedia("无法创建原生键盘事件")
    }
    NSApp.sendEvent(event)
}

@main
struct NativeReviewTests {
    @MainActor static func main() {
        let launcher = CommandLine.arguments.contains("--launch-window")
        guard let folder = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"] else { exit(1) }
        let dir = URL(fileURLWithPath: folder, isDirectory: true)
        let log = dir.appendingPathComponent("window.log")
        let marker = dir.appendingPathComponent("window.passed")
        if !launcher {
            guard ProcessInfo.processInfo.environment["JGV_REVIEW_CHILD"] == "1" else { exit(1) }
            let descriptor = open(log.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard descriptor >= 0 else { exit(1) }
            _ = dup2(descriptor, STDOUT_FILENO)
            _ = dup2(descriptor, STDERR_FILENO)
            close(descriptor)
            alarm(120)
        }
        let app = NSApplication.shared
        _ = app.setActivationPolicy(launcher ? .accessory : .regular)
        Task { @MainActor in
            do {
                if launcher {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = true
                    config.createsNewApplicationInstance = true
                    config.addsToRecentItems = false
                    var environment = ProcessInfo.processInfo.environment.filter {
                        $0.key.hasPrefix("JGV_") || ["PATH", "HOME", "CFFIXED_USER_HOME", "TMPDIR"].contains($0.key)
                    }
                    environment["JGV_REVIEW_CHILD"] = "1"
                    config.environment = environment
                    let previous = NSWorkspace.shared.frontmostApplication
                    let bundle = dir.appendingPathComponent("ReviewHarness.app", isDirectory: true)
                    let child = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
                    try need(child.bundleURL?.standardizedFileURL == bundle.standardizedFileURL, "启动了非隔离测试实例")
                    child.activate(options: [])
                    for _ in 0..<1150 where !child.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
                    if !child.isTerminated { child.forceTerminate() }
                    if child.isActive { previous?.activate(options: []) }
                    if let data = try? Data(contentsOf: log) { FileHandle.standardOutput.write(data) }
                    try need(child.isTerminated && FileManager.default.fileExists(atPath: marker.path), "独立窗口未完成")
                    exit(0)
                }
                try await run(root: dir)
                try Data("OK".utf8).write(to: marker, options: .atomic)
                print("AppModel 原生审片验收通过")
                exit(0)
            } catch {
                print("AppModel 原生审片失败 \(error)")
                exit(1)
            }
        }
        app.run()
    }

    @MainActor static func run(root: URL) async throws {
        let model = AppModel()
        var faceFound = false
        // Use the local system font as a deterministic input source without
        // shipping anyone's photo. Vision behavior may vary between OS builds.
        for glyph in ["👨🏻", "👩🏽", "🧑🏼‍🦱", "👩", "👨🏽‍💼", "🧔🏻", "😐", "👩🏼‍🦳", "👧", "🧑🏽‍🦲", "🧑"] {
            let image = NSImage(size: NSSize(width: 320, height: 320))
            image.lockFocus()
            NSColor.gray.setFill()
            NSRect(x: 0, y: 0, width: 320, height: 320).fill()
            let attributed = NSAttributedString(string: glyph, attributes: [.font: NSFont.systemFont(ofSize: 240)])
            attributed.draw(at: CGPoint(x: (320-attributed.size().width)/2, y: (320-attributed.size().height)/2))
            image.unlockFocus()
            guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
            let boxes = try PhotoFidelityProcessor.detectFaces(in: cg)
            print("本机字体人脸检测 \(glyph) \(boxes.count)")
            guard !boxes.isEmpty else { continue }
            let original = root.appendingPathComponent("faces.png")
            let ai = root.appendingPathComponent("opaque.png")
            let fused = root.appendingPathComponent("protected.png")
            try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!.write(to: original)
            guard let canvas = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                throw ProcessorError.invalidMedia("无法分配人脸对照画布")
            }
            canvas.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            canvas.fill(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            try NSBitmapImageRep(cgImage: canvas.makeImage()!).representation(using: .png, properties: [:])!.write(to: ai)
            let decoded = try PhotoFidelityProcessor.orientedImage(at: original)
            guard let box = try PhotoFidelityProcessor.detectFaces(in: decoded).first else { continue }
            let editor = try await ImageProtectionAnalysisService.shared.load(original, automatic: false, faces: true)
            let fingerprint = try PhotoFidelityProcessor.sourceSHA256(original)
            try need(!editor.detectionFailed && !editor.faces.isEmpty && editor.automatic.isEmpty &&
                     editor.hash == fingerprint, "编辑器未获取人脸或原图指纹")
            let cancelled = Task { try await ImageProtectionAnalysisService.shared.load(original, automatic: false, faces: true) }
            cancelled.cancel()
            do {
                _ = try await cancelled.value
                throw ProcessorError.invalidMedia("取消后仍返回过期的人脸框")
            } catch is CancellationError {}
            try need(ImageProtectionAnalysisService.shared.diagnostics.active == 0, "人脸请求未释放")
            let metrics = try PhotoFidelityProcessor.process(input: original, selectionInput: original, aiOutput: ai,
                output: fused, options: .init(protectImageFaces: true, imageProtectionFeatherRadius: 8))
            let result = try PhotoFidelityProcessor.orientedImage(at: fused)
            func sample(_ image: CGImage, _ x: Double, _ y: Double) -> [UInt8] {
                let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
                let rect = CGRect(x: floor(x * Double(image.width)), y: floor(y * Double(image.height)), width: 1, height: 1)
                context.draw(image.cropping(to: rect)!, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: 4))
            }
            let x = box.x + box.width / 2, y = box.y + box.height / 2
            let expected = sample(decoded, x, y)
            let protected = sample(result, x, y)
            let control = sample(result, 0, 0)
            print("Vision 人脸中心 \(protected)，原图 \(expected)，框外 \(control)")
            try need(metrics.faceRegionCount > 0 && expected == protected && protected != control
                     && control == [0, 0, 255, 255], "自动人脸保护与框外模型像素不符")
            faceFound = true
            break
        }
        try need(faceFound, "本机字体样本未识别人脸，需复核本系统 Vision")
        try need(model.processInstanceLease.isHeld, "未获取隔离实例锁")
        let f = FileManager.default
        guard let ffmpeg = ToolLocator.discover().ffmpeg else {
            throw ProcessorError.missingTools("缺少 FFmpeg")
        }
        let urls = ["a", "b", "c", "d", "extra"].map { root.appendingPathComponent("\($0).png") }
        let video = root.appendingPathComponent("v.mp4")
        for (i, url) in urls.enumerated() {
            _ = try await ProcessRunner().run(executable: ffmpeg, arguments: [
                "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=168x108:rate=1,hue=h=\(i * 57)",
                "-frames:v", "1", "-y", url.path
            ])
        }
        _ = try await ProcessRunner().run(executable: ffmpeg, arguments: [
            "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=256x144:rate=8:duration=2",
            "-c:v", "libx264", "-y", video.path
        ])
        let bad = root.appendingPathComponent("bad.png")
        try Data("bad".utf8).write(to: bad)
        model.options = ProcessingOptions(scale: 2, model: .photoFast, outputDirectory: root.appendingPathComponent("out"), imageAIStrength: 0)
        model.addURLs(Array(urls.prefix(4)) + [bad])
        model.isEditingImageProtection = true
        let selection = ImageProtectionSelection(input: urls[0], sourceSHA256: try PhotoFidelityProcessor.sourceSHA256(urls[0]),
            rectangles: [.init(x: 0.1, y: 0.2, width: 0.4, height: 0.4)])
        try need(model.saveImageProtection(selection, featherRadius: 12) &&
                 model.options.imageProtectionSelections == [selection] && model.options.imageProtectionFeatherRadius == 12,
                 "保存保护草稿未更新正式配方")
        model.isEditingImageProtection = false
        let started = await model.beginProcessing(preservingCompletedOutputs: false)
        try need(started, "首批未开始")
        await model.processingTask?.value
        await model.reviewTask?.value
        guard let report = model.batchReview else { throw ProcessorError.invalidMedia("首批缺少报告") }
        print("首批 \(report.succeeded)/\(report.failed), \(model.selectedFiles.count)")
        try need(report.failed == 1 && report.succeeded == 4 && model.selectedFiles == [bad], "首批不匹配")
        model.addURLs([urls[4]])
        guard let row = report.rows.first(where: { $0.input == urls[1].path }) else { throw ProcessorError.invalidMedia("无 B") }
        let pending = model.selectedFiles
        try need(model.stageReviewSelection([row.id], report: report) && model.selectedFiles == pending, "暂存选择改动队列")
        let lock = PendingProcessingSession(mode: .imageUpscale, options: model.options, remainingInputs: pending)
        model.interruptedSession = lock
        model.restoredSessionPendingTakeover = lock
        model.startReviewSelection(report)
        try need(!model.isProcessing && !model.preparingReviewRerun && model.selectedFiles == pending, "续跑锁失效")
        model.interruptedSession = nil
        model.restoredSessionPendingTakeover = nil
        model.startReviewSelection(report)
        model.options.imageAIStrength = 1
        while model.preparingReviewRerun { try await Task.sleep(for: .milliseconds(5)) }
        try need(!model.isProcessing && model.batchReview?.id == report.id && model.selectedFiles == pending &&
                 model.reviewSelection == [row.id], "预检期间设置变动却启动了过期的重跑")
        model.startReviewSelection(report)
        while model.preparingReviewRerun { try await Task.sleep(for: .milliseconds(5)) }
        await model.processingTask?.value
        await model.reviewTask?.value
        try need(model.selectedFiles == pending && model.batchReview?.rows.map(\.input) == [urls[1].path] &&
                 model.imageResults.count == 5 && model.completedOutputs.count == 5 &&
                 model.failedItems.map(\.input) == [bad] && model.retryPlan?.inputs == [bad] &&
                 model.imageResults.last?.reviewModelTitle == UpscaleModel.photoFast.title &&
                 !model.stageReviewSelection([row.id], report: report), "选中重跑失败、丢失未选失败项或旧报告仍可提交")
        let originalRun = model.imageResults[1].output
        let newRun = model.imageResults[4].output
        let oldPixels = try PhotoFidelityProcessor.orientedImage(at: originalRun)
        let newPixels = try PhotoFidelityProcessor.orientedImage(at: newRun)
        let oldBitmap = NSBitmapImageRep(cgImage: oldPixels).representation(using: .png, properties: [:])
        let newBitmap = NSBitmapImageRep(cgImage: newPixels).representation(using: .png, properties: [:])
        try need(oldBitmap != nil && newBitmap != nil && oldBitmap != newBitmap && originalRun != newRun,
                 "重跑参数改变后输出像素或路径未变")
        print("选中重跑后结果 \(model.imageResults.count)，未选仍排队 \(model.selectedFiles.count)")
        let added = root.appendingPathComponent("added-bad.png")
        let removed = root.appendingPathComponent("removed.png")
        try Data("not pixels".utf8).write(to: added)
        try f.copyItem(at: urls[0], to: removed)
        guard let retry = model.retryPlan, await model.beginProcessing(retry: retry, preservingCompletedOutputs: true) else {
            throw ProcessorError.invalidMedia("无法启动失败重试")
        }
        // These synchronous edits run before the processor can claim inputs.
        model.addURLs([added, removed])
        model.remove(removed)
        try need(model.runningQueue?.unstartedInputs == [bad, added], "增删未进入本次运行队列")
        await model.processingTask?.value
        await model.reviewTask?.value
        guard let failures = model.batchReview, let addedRow = failures.rows.first(where: { $0.input == added.path }) else {
            throw ProcessorError.invalidMedia("新增失败项未写入报告")
        }
        try need(failures.outcome == .failed && failures.failed == 2 && model.retryPlan?.inputs == [bad, added]
                 && model.selectedFiles == pending + [added], "运行中增加的失败项消失或已删除项复活")
        let earlierRecipe = ProcessingPreset(name: "先前锁定", mode: .imageUpscale, options: .init(scale: 3, model: .anime))
        model.queuePresetLocks.assign(earlierRecipe, to: [urls[4], added])
        try need(model.stageReviewSelection([addedRow.id], report: failures), "不能只选新增失败项")
        model.startReviewSelection(failures)
        while model.preparingReviewRerun { try await Task.sleep(for: .milliseconds(5)) }
        await model.processingTask?.value
        await model.reviewTask?.value
        guard let last = model.batchReview else { throw ProcessorError.invalidMedia("缺少重跑报告") }
        try need(model.reviewFailurePlan(last)?.inputs == [added] && model.retryPlan?.inputs == [bad, added]
                 && last.failed == 1, "本次失败与队列留存失败串批")
        try need(model.queuePresetLocks[urls[4]] == earlierRecipe && model.queuePresetLocks[added] == nil,
                 "按当前设置重跑时应仅替换选中项的锁定参数")
        try Data(contentsOf: urls[0]).write(to: added)
        model.retryReviewFailures(last)
        for _ in 0..<300 where model.batchReview?.id == last.id { try await Task.sleep(for: .milliseconds(5)) }
        await model.processingTask?.value
        await model.reviewTask?.value
        try need(model.batchReview?.rows.map(\.input) == [added.path] && model.batchReview?.succeeded == 1 &&
                 model.selectedFiles == pending && model.retryPlan?.inputs == [bad] &&
                 model.imageResults.last?.reviewModelTitle == UpscaleModel.photoFast.title &&
                 model.queuePresetLocks[urls[4]] == earlierRecipe, "报告重试处理了旧的失败项、套用了旧参数或影响无关队列")
        print("运行中增删及失败重试通过，重跑成功 1，保留其他失败 1、未选 1")
        model.showsImageResults = true
        let controller = ComparisonFullscreenController()
        controller.review.state.mode = .grid
        model.selectImageResult(model.imageResults[0].id)
        controller.hasComparison = { [weak model] in model?.selectedImageResult != nil }
        let content = ReviewHost(model: model, controller: controller)
        let view = NSHostingView(rootView: content)
        let rect = CGRect(x: 0, y: 0, width: 920, height: 646)
        let window = NSWindow(contentRect: rect, styleMask: [.titled, .resizable, .closable],
                              backing: .buffered, defer: false)
        window.collectionBehavior = [.fullScreenPrimary]
        defer {
            controller.detach()
            window.orderOut(nil)
        }
        window.contentView = view
        view.frame = rect
        window.center()
        if #available(macOS 14.0, *) { NSApp.activate() }
        else { NSApp.activate(ignoringOtherApps: true) }
        window.makeKeyAndOrderFront(nil)
        controller.attach(to: window)
        try await waitFor("审片窗口未获得键盘焦点") { window.isKeyWindow }
        print("真实窗口已获得键盘焦点，背板倍率 \(window.backingScaleFactor)")
        try await Task.sleep(for: .milliseconds(300))
        for eventType in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: eventType, location: CGPoint(x: 220, y: 210),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else {
                throw ProcessorError.invalidMedia("无法创建鼠标事件")
            }
            NSApp.postEvent(event, atStart: false)
        }
        try await Task.sleep(for: .milliseconds(150))
        var snapshots = Set<Data>()
        for scale in [0, 2, 4] {
            if scale > 0 { controller.review.state.actualPixels(scale) }
            if scale == 4 {
                try sendKey(49, to: window)
                try sendKey(49, to: window, repeated: true)
                try need(controller.review.state.holdingOriginal, "点击画布后空格或连发未生效")
            }
            try await Task.sleep(for: .milliseconds(600))
            view.layoutSubtreeIfNeeded()
            guard let rep = view.bitmapImageRepForCachingDisplay(in: rect) else { throw ProcessorError.invalidMedia("无法绘制审片窗口") }
            view.cacheDisplay(in: rect, to: rep)
            let samplePoints = [(0.25, 0.35), (0.75, 0.35), (0.25, 0.8), (0.75, 0.8)]
            let colors = Set(samplePoints.compactMap { u, v -> String? in
                guard let c = rep.colorAt(x: Int(Double(rep.pixelsWide) * u), y: Int(Double(rep.pixelsHigh) * v))?
                    .usingColorSpace(.sRGB) else { return nil }
                return "\(Int(c.redComponent * 255)),\(Int(c.greenComponent * 255)),\(Int(c.blueComponent * 255))"
            })
            try need(colors.count == 4, "四格渲染内容没有对应四张独立结果")
            snapshots.insert(rep.representation(using: .png, properties: [:])!)
            print("实窗 \(rep.pixelsWide)×\(rep.pixelsHigh)，倍率 \(scale)，四格采样 \(colors.sorted())")
        }
        try need(snapshots.count == 3, "修改缩放或原图状态后页面没有重绘")
        try sendKey(49, to: window, down: false, modifiers: [.shift])
        try need(!controller.review.state.holdingOriginal, "修改修饰键后空格未能释放")
        try sendKey(124, to: window)
        try await waitFor("方向键未切换到第二张或焦点丢失") {
            model.selectedImageResultID == model.imageResults[1].id && !controller.review.refocus
        }
        try sendKey(123, to: window)
        try await waitFor("更换结果视图后方向键不再可用") {
            model.selectedImageResultID == model.imageResults[0].id && !controller.review.refocus
        }
        controller.toggle()
        try await waitFor("未进入真实全屏") {
            window.styleMask.contains(.fullScreen) && controller.isComparingFullscreen &&
                !controller.isTransitioning && window.isKeyWindow
        }
        window.makeFirstResponder(nil)
        try sendKey(49, to: window)
        try need(controller.review.state.holdingOriginal, "全屏未接管空格")
        try sendKey(124, to: window)
        try sendKey(49, to: window, down: false)
        try await waitFor("全屏按住空格切换期间松键后仍停留在原图") {
            model.selectedImageResultID == model.imageResults[1].id && !controller.review.refocus &&
                !controller.review.state.holdingOriginal
        }
        try need(controller.review.state.pixelMultiplier == 4 && controller.review.state.mode == .grid,
                 "全屏导航丢失像素倍率或四宫格")
        controller.review.state.sameInputOnly = true
        controller.review.state.magnify(by: 4)
        try await Task.sleep(for: .milliseconds(250))
        try sendKey(124, to: window, modifiers: [.shift])
        try need(controller.review.state.pan.width == 64, "全屏换挡键平移未生效")
        try sendKey(124, to: window)
        try await waitFor("同图多模型误跳到其他原图") {
            model.selectedImageResultID == model.imageResults[4].id && !controller.review.refocus
        }
        try sendKey(49, to: window)
        try sendKey(53, to: window)
        try await waitFor("退出键未退出全屏或遗留按键状态") {
            !window.styleMask.contains(.fullScreen) && !controller.isComparingFullscreen &&
                !controller.isTransitioning && !controller.review.state.holdingOriginal
        }
        print("原生全屏进出、方向键跨视图、按住空格与松键、换挡键平移 64 点、同图多模型切换通过")
        window.orderOut(nil)
        controller.detach()
        model.mode = .videoUpscale
        model.addURLs([video])
        let loadedVideo = try await WorkspaceMediaLoader.shared.load(video)
        model.workspacePreviewDidFinish(video, media: loadedVideo)
        let timelineFrame = try await WorkspaceMediaLoader.shared.still(video, of: loadedVideo, at: 0.75)
        try need(timelineFrame.time == 0.75 && timelineFrame.sourceRevision == loadedVideo.sourceRevision,
                 "工作区视频解码器未返回选中帧")
        for _ in 0..<1400 where !model.canGeneratePreview { try await Task.sleep(for: .milliseconds(10)) }
        try need(model.canGeneratePreview, "没有视频预览入口")
        model.browsingVideoTime = timelineFrame.time
        var config = model.defaultVideoComparison()
        config.left.model = .photoFast
        config.right.model = .photoFast
        config.right.denoise = .light
        model.launchComparison(video: config)
        await model.previewTask?.value
        guard let preview = model.previewComparison else { throw ProcessorError.invalidMedia("视频预览未生成 \(model.alertMessage ?? "")") }
        print("视频对比 \(preview.cropKind)")
        try need(preview.cropKind.contains("第 7 帧"), "时间轴未生效")
        model.choosePreviewModel(left: false)
        try need(model.options.videoInputHandling.denoise == .light && !f.fileExists(atPath: preview.workingDirectory.path), "回填或清理失败")
        model.launchComparison(video: config)
        try need(model.isGeneratingPreview, "第二次视频对比未启动")
        model.cancelPreview()
        await model.previewTask?.value
        try need(model.previewComparison == nil && !model.isGeneratingPreview, "取消过期结果回写")
        try need(await model.beginProcessing(preservingCompletedOutputs: true), "无法启动取消对照")
        model.cancel()
        await model.processingTask?.value
        await model.reviewTask?.value
        try need(model.batchReview?.outcome == .cancelled && model.batchReview?.unfinished == 1 &&
                 model.batchReview?.succeeded == 0 && model.batchReview?.outputBytes == 0 &&
                 model.interruptedSession?.remainingInputs == [video], "无事件取消错误统计为成功或删除了续跑素材")
        print("启动即取消，成功 0，未完成 1，输出字节 0，续跑 1")
    }
}
