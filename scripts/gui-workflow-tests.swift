import AppKit
import ImageIO
import JiGuangVisionCore

/// Runs the real workspace model without a visible window or AX permission.
/// The AX suite separately verifies how the controls expose these actions.
@main
@MainActor
private enum WorkspaceWorkflowTest {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func main() async {
        do {
            let environment = ProcessInfo.processInfo.environment
            guard let path = environment["JGV_UI_SMOKE_TEST_ROOT"], !path.isEmpty,
                  environment["CFFIXED_USER_HOME"] == path, environment["HOME"] == path,
                  environment["JGV_DISABLE_UPDATES"] == "1" else { throw Failure("需要隔离家目录并禁用更新") }
            let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            for kind: FileManager.SearchPathDirectory in [.applicationSupportDirectory, .cachesDirectory] {
                guard let url = FileManager.default.urls(for: kind, in: .userDomainMask).first,
                      url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
                    throw Failure("系统用户目录未隔离")
                }
            }
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
            try verifyPasteboardSelection(root: path)
            let model = AppModel()
            guard model.processInstanceLease.isHeld else { throw Failure("隔离实例锁未获得") }
            if environment["JGV_DISABLE_COREML_UPSCALE"] == "1" {
                try await verifyContinuation(model, root: root)
            } else {
                try await verifyPhoto(model, root: root)
                try await verifyVideo(model, root: root)
            }
        } catch {
            FileHandle.standardError.write(Data("工作台流程验收失败：\(error)\n".utf8))
            exit(1)
        }
    }

    private static func verifyPasteboardSelection(root: String) throws {
        let token = UUID().uuidString
        let prefix = "--jgv-ui-smoke-token="
        let valid = prefix + token.lowercased()
        let invalid = [
            [], [prefix], [prefix + "invalid"], [valid, valid],
            [prefix + "11111111-1111-1111-8111-111111111111"],
            [prefix + "11111111-1111-4111-C111-111111111111"],
        ]
        guard [nil, "", "  ", "/", "relative"].allSatisfy({ GUISmokeSession(root: $0, arguments: [valid]) == nil }),
              invalid.allSatisfy({ GUISmokeSession(root: root, arguments: $0) == nil }),
              GUISmokeSession(root: root, arguments: [valid])?.diagnosticPasteboardName
                == "com.jiguang.visionmac.diagnostics." + token else {
            throw Failure("诊断剪贴板隔离条件有误")
        }
        print("通过：仅测试根目录与唯一合法 UUIDv4 参数同时存在时选择专属剪贴板")
    }

    private static func wait(
        _ model: AppModel, _ title: String, seconds: Int = 12, until ready: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !ready() {
            guard ContinuousClock.now < deadline else {
                let detail = model.live.logLines.suffix(5).joined(separator: "\n")
                model.cancel()
                throw Failure("\(title)超时，\(model.alertMessage ?? "")\n\(detail)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private static func assertImage(_ url: URL, width: Int, height: Int) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height else { throw Failure("输出无法解码或尺寸错误") }
    }

    private static func verifyPhoto(_ model: AppModel, root: URL) async throws {
        let camera = root.appendingPathComponent("camera.png")
        guard let counts = GUISmokeSession.current?.cacheCountsURL else { throw Failure("缺少测试令牌") }
        model.openExternalURLs([camera])
        try await wait(model, "大图估时") { model.imageUpscaleEstimate?.suggestsFastModel == true }
        guard let before = model.imageUpscaleEstimate, before.inputMegapixels == 24.385536,
              let preset = model.availablePresets.first(where: { $0.name == "照片 2× 极速" }) else {
            throw Failure("缺少估时或预设")
        }
        model.useFastImageModel()
        try await wait(model, "改用快速模型") { model.imageUpscaleEstimate?.seconds == before.fastModelSeconds }
        model.restoreDefaultSettings()
        try await wait(model, "恢复默认估时") { model.imageUpscaleEstimate == before }
        model.applyPreset(preset)
        try await wait(model, "极速预设估时") { model.imageUpscaleEstimate?.seconds == before.fastModelSeconds }
        let lookups = try String(contentsOf: counts, encoding: .utf8).split(separator: " ").compactMap { Int($0) }
        guard let fast = model.imageUpscaleEstimate, fast.fastModelSeconds == nil, model.options.scale == 2,
              model.options.model == .photoFast, model.selectedPresetID == preset.id, model.canStart,
              lookups.count == 2, lookups[0] == 1, lookups[1] >= 3 else {
            throw Failure("预设映射或缓存复用错误 \(lookups)")
        }
        guard await model.beginProcessing(preservingCompletedOutputs: false) else { throw Failure("无法开始大图处理") }
        try await wait(model, "Core ML 大图输出", seconds: 150) { !model.isProcessing }
        guard model.completedOutputs.count == 1, model.failedItems.isEmpty,
              model.live.logLines.contains(where: { $0.contains("span-photo-x2") }),
              !FileManager.default.fileExists(atPath: root.appendingPathComponent("ncnn-calls").path) else {
            throw Failure("未通过 SPAN 完成大图任务 \(model.live.logLines.suffix(10))")
        }
        try assertImage(model.completedOutputs[0], width: 12096, height: 8064)
        try Data(contentsOf: root.appendingPathComponent("cancel-fast/fast.png")).write(to: camera, options: .atomic)
        model.openExternalURLs([camera])
        try await wait(model, "同路径图片替换") { model.imageUpscaleEstimate?.inputMegapixels == 0.00048 }
        let updated = try String(contentsOf: counts, encoding: .utf8)
        guard updated.hasPrefix("2 ") else { throw Failure("同路径替换未使缓存失效 \(updated)") }
        print("通过：6048×4032 → 12096×8064，SPAN，估时 \(before.seconds) → \(fast.seconds) 秒，图像头读取/命中 \(lookups)，替换后 \(updated)")
        model.clearFiles()
    }

    private static func verifyVideo(_ model: AppModel, root: URL) async throws {
        let url = root.appendingPathComponent("cache-probe.mp4")
        let calls = root.appendingPathComponent("probe-calls")
        func probes() throws -> Int { try String(contentsOf: calls, encoding: .utf8).split(separator: "\n").count }
        model.openExternalURLs([url])
        try await wait(model, "视频估时") { model.videoUpscaleEstimate?.frameCount == 10 }
        model.mode = .videoInterpolate
        guard model.videoUpscaleEstimate == nil else { throw Failure("切出估时后仍有旧值") }
        model.mode = .videoUpscale
        try await wait(model, "视频缓存") { model.videoUpscaleEstimate?.frameCount == 10 }
        guard try probes() == 1 else { throw Failure("同版本切换后重复探测视频") }
        model.clearFiles()
        try Data(contentsOf: root.appendingPathComponent("replacement.mp4")).write(to: url, options: .atomic)
        model.openExternalURLs([url])
        try await wait(model, "同路径视频替换") { model.videoUpscaleEstimate?.frameCount == 20 }
        guard try probes() == 2 else { throw Failure("替换视频后未精确探测一次") }
        print("通过：10 帧切换模式后仍只有 1 次 ffprobe，原路径替换为 20 帧后共 2 次")
    }

    private static func verifyContinuation(_ model: AppModel, root: URL) async throws {
        let fast = root.appendingPathComponent("cancel-fast/fast.png")
        let slow = root.appendingPathComponent("cancel-slow/slow.png")
        let ready = root.appendingPathComponent("slow.ready")
        let release = root.appendingPathComponent("slow.release")
        model.openExternalURLs([fast, slow])
        guard model.toolStatus.coreMLUpscaleModels == nil, model.canStart,
              await model.beginProcessing(preservingCompletedOutputs: false) else { throw Failure("ncnn 未就绪") }
        try await wait(model, "首个输出和慢任务", seconds: 60) {
            FileManager.default.fileExists(atPath: ready.path) && model.completedOutputs.count == 1
        }
        let first = model.completedOutputs[0]
        let original = try Data(contentsOf: first)
        model.cancel()
        try await wait(model, "取消并保存进度") { !model.isProcessing }
        let expected = [slow.resolvingSymlinksInPath()]
        guard model.isTaskConfigurationLocked, model.canStart,
              model.selectedFiles.map({ $0.resolvingSymlinksInPath() }) == expected,
              model.interruptedSession?.remainingInputs.map({ $0.resolvingSymlinksInPath() }) == expected else {
            throw Failure("取消后队列或恢复点不正确 \(model.selectedFiles) / \(expected)，\(model.live.stageDetail)，"
                          + "锁定 \(model.isTaskConfigurationLocked)，可启动 \(model.canStart)")
        }
        try Data().write(to: release)
        model.start()
        try await wait(model, "恢复处理", seconds: 60) { !model.isProcessing && model.completedOutputs.count == 2 }
        guard try Data(contentsOf: first) == original, model.interruptedSession == nil,
              model.selectedFiles.isEmpty, model.failedItems.isEmpty else { throw Failure("续跑重复或遗漏输出") }
        for output in model.completedOutputs { try assertImage(output, width: 48, height: 40) }
        print("通过：真实 ncnn 首项提交，次项受控阻塞、取消、锁定并续跑，2 个 48×40 输出，首项字节未变")
    }
}
