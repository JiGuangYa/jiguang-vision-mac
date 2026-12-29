import AppKit
import Foundation
import CoreGraphics
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runPresetTests(into failures: inout [String]) {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("jgv-presets-\(UUID().uuidString)", isDirectory: true)
        let file = root.appendingPathComponent("presets.json")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProcessingPresetStore(fileURL: file)
        let builtIns = store.builtInPresets()
        check(builtIns.count == 7 && builtIns.allSatisfy { $0.validationIssue == nil }, "预设内置场景与参数有效", into: &failures)
        check(builtIns[6].name == "照片 2× 极速" && builtIns[6].options.scale == 2 && builtIns[6].options.model == .photoFast,
              "新增极速预设使用原生 2× 轻量模型", into: &failures)
        check(store.builtInPresets().map(\.id) == builtIns.map(\.id), "内置预设 ID 固定", into: &failures)
        let custom = ProcessingPreset(name: "测试预设", mode: .imageUpscale,
                                      options: ProcessingOptions(scale: 4, outputDirectory: URL(fileURLWithPath: "/tmp/out")),
                                      reason: "保留原因")
        check(custom.options.outputDirectory == nil, "预设编码排除输出目录", into: &failures)
        do {
            try store.saveCustom(custom)
            check(store.preset(named: "测试预设") != nil, "自定义预设原子写入后可读取", into: &failures)
            let exported = root.appendingPathComponent("export.json")
            try store.export(custom, to: exported)
            let imported = try store.preset(fromReference: exported.path)
            check(imported.options.scale == 4, "预设 JSON 可导入导出", into: &failures)
            let missingIDURL = root.appendingPathComponent("missing-id.json")
            try Data("{\"name\":\"导入无 ID\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2}}".utf8).write(to: missingIDURL)
            let importedMissing = try store.importPreset(from: missingIDURL)
            let savedEntries = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]] ?? []
            let savedMissing = savedEntries.first { ($0["name"] as? String) == "导入无 ID" }
            check(savedMissing?["id"] as? String == importedMissing.id.uuidString && !store.isBuiltIn(importedMissing), "导入预设分配新 ID", into: &failures)
            let withUnknown = "{\"id\":\"B7B64A72-3E76-4F93-BF23-DA7EA7D76F09\",\"name\":\"未知字段保留\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2},\"futureSetting\":{\"x\":1}}"
            try Data("[\(withUnknown)]".utf8).write(to: file)
            let future = try JSONDecoder().decode(ProcessingPreset.self, from: Data(withUnknown.utf8))
            try store.saveCustom(future, replacingID: future.id)
            let rewritten = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            check(rewritten.contains("futureSetting"), "更新预设保留未知字段", into: &failures)
        } catch { check(false, "预设 JSON 导入导出与未知字段保留", into: &failures) }
        try? Data("[{\"name\":\"旧无 ID\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2}}]".utf8).write(to: file)
        let stableFirst = store.preset(named: "旧无 ID")?.id
        let stableSecond = store.preset(named: "旧无 ID")?.id
        check(stableFirst != nil && stableFirst == stableSecond, "旧无 ID 预设读取 ID 稳定", into: &failures)
        if let stableFirst {
            try? store.deleteCustom(id: stableFirst)
            check(store.preset(named: "旧无 ID") == nil, "旧无 ID 预设可删除", into: &failures)
        }
        try? Data("[{\"id\":\"A7B64A72-3E76-4F93-BF23-DA7EA7D76F01\",\"name\":\"改名内置副本\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2}}]".utf8).write(to: file)
        if let copiedBuiltIn = store.preset(named: "改名内置副本") {
            check(!store.isBuiltIn(copiedBuiltIn), "旧内置 ID 条目读取为可管理自定义预设", into: &failures)
            let renamed = ProcessingPreset(id: copiedBuiltIn.id, name: "内置副本二次改名", mode: copiedBuiltIn.mode, options: copiedBuiltIn.options)
            try? store.saveCustom(renamed, replacingID: copiedBuiltIn.id)
            check(store.preset(named: "内置副本二次改名")?.id == copiedBuiltIn.id, "旧内置 ID 条目可改名", into: &failures)
            try? store.deleteCustom(id: copiedBuiltIn.id)
            check(store.preset(named: "内置副本二次改名") == nil, "旧内置 ID 条目可删除", into: &failures)
        } else { check(false, "旧内置 ID 条目读取为可管理自定义预设", into: &failures) }
        let nested = "[{\"id\":\"B7B64A72-3E76-4F93-BF23-DA7EA7D76F19\",\"name\":\"嵌套未知\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2,\"futureOption\":123}}]"
        try? Data(nested.utf8).write(to: file)
        if let nestedPreset = store.preset(named: "嵌套未知") {
            let updatedNested = ProcessingPreset(id: nestedPreset.id, name: nestedPreset.name, mode: nestedPreset.mode, options: ProcessingOptions(scale: 4))
            try? store.saveCustom(updatedNested, replacingID: nestedPreset.id)
            let nestedText = String(decoding: (try? Data(contentsOf: file)) ?? Data(), as: UTF8.self)
            check(nestedText.contains("futureOption") && nestedText.contains("\"scale\" : 4") || nestedText.contains("\"scale\": 4"), "更新预设保留 options 未知字段", into: &failures)
        }
        do {
            let carried = root.appendingPathComponent("carried.json")
            try Data("{\"name\":\"带输出目录\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":3,\"outputDirectory\":\"file:///tmp/out/\"}}".utf8).write(to: carried)
            let imported = try store.importPreset(from: carried)
            let reread = store.preset(named: "带输出目录")
            check(reread?.id == imported.id && reread?.options.scale == 3 && reread?.options.outputDirectory == nil,
                  "带输出目录的预设导入后仍可读取", into: &failures)
        } catch { check(false, "带输出目录的预设导入后仍可读取", into: &failures) }
        var personal = ProcessingOptions(scale: 2, outputDirectory: URL(fileURLWithPath: "/tmp/mine"))
        personal.outputNaming.nameTemplate = "{name}-{date}"
        let recipe = ProcessingPreset(name: "命名测试", mode: .imageUpscale, options: personal)
        check(recipe.options.outputNaming == ProcessingOptions().outputNaming, "预设不保存命名设置", into: &failures)
        let applied = builtIns[1].applying(to: personal)
        check(applied.scale == 4 && applied.outputNaming == personal.outputNaming && applied.outputDirectory == personal.outputDirectory,
              "套用预设保留输出目录与命名设置", into: &failures)
        check(builtIns[5].options.interpolationSettings.target == .fps60 && !builtIns[5].options.interpolationSettings.isSlowMotion,
              "“流畅 60 帧”以 60 fps 为目标", into: &failures)
        let missing = try? JSONDecoder().decode(ProcessingPreset.self, from: Data("{\"name\":\"缺字段\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":3}}".utf8))
        check(missing?.options.scale == 3 && missing?.options.preserveMetadata == true, "缺少字段使用默认值", into: &failures)
        let unknown = try? JSONDecoder().decode(ProcessingPreset.self, from: Data("{\"name\":\"未知字段\",\"mode\":\"imageUpscale\",\"newField\":42}".utf8))
        check(unknown != nil, "未知预设字段被忽略", into: &failures)
        try? Data("[{\"name\":\"坏条目\"},{\"name\":\"健康\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2}}]".utf8).write(to: file)
        check(store.preset(named: "健康") != nil && store.load().count == builtIns.count + 1, "单个损坏预设不影响其他预设", into: &failures)
        do {
            let rename = ProcessingPreset(name: "改名 A", mode: .imageUpscale, options: ProcessingOptions())
            try store.saveCustom(rename)
            let conflict = ProcessingPreset(id: rename.id, name: builtIns[0].name, mode: rename.mode, options: rename.options)
            do { try store.saveCustom(conflict, replacingID: rename.id); check(false, "改名拒绝同名预设", into: &failures) }
            catch { check((error as? ProcessingPresetError).map { if case .duplicateName = $0 { true } else { false } } == true, "改名拒绝同名预设", into: &failures) }
        } catch { check(false, "改名拒绝同名预设", into: &failures) }
        try? Data("not-json".utf8).write(to: file)
        do {
            let next = ProcessingPreset(name: "损坏后新增", mode: .imageUpscale, options: ProcessingOptions())
            try store.saveCustom(next)
            let backups = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.filter { $0.lastPathComponent.contains("corrupt-") } ?? []
            check(!backups.isEmpty && store.preset(named: "损坏后新增") != nil, "整体损坏文件先备份再写入", into: &failures)
        } catch { check(false, "整体损坏文件先备份再写入", into: &failures) }
        try? Data(repeating: 0, count: ProcessingPresetStore.maximumFileBytes + 1).write(to: file)
        check(store.load().count == builtIns.count, "超大预设文件被拒绝读取", into: &failures)

        runStandalonePresetTests(folder: root, into: &failures)
        runPresetNameTests(folder: root, into: &failures)
        runPresetConcurrencyTests(folder: root, into: &failures)

        check(PasteboardIntake.classify(PasteboardSnapshot(fileURLs: [URL(string: "https://example.com/a.png")!], imageData: Data([1]), textPresent: true)) == .image,
              "HTTP 链接加图片数据优先识别图片", into: &failures)
        check(PasteboardIntake.classify(PasteboardSnapshot(fileURLs: [URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.png")])) == .files([URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.png")]),
              "多文件粘贴识别文件 URL", into: &failures)
        check(PasteboardIntake.classify(PasteboardSnapshot(textPresent: true)) == .text, "纯文本粘贴不入队", into: &failures)
        check(PasteboardIntake.classify(PasteboardSnapshot()) == .empty, "空剪贴板识别为空", into: &failures)
        check(PasteboardIntake.fileURLsOnly([URL(fileURLWithPath: "/tmp/folder", isDirectory: true), URL(string: "https://example.com")!]).count == 1,
              "服务和粘贴过滤非文件 URL", into: &failures)
        let tiff = makeMultiFrameTIFF()
        check(tiff.flatMap(PasteboardIntake.largestImageFrame)?.index == 1, "多分辨率 TIFF 选择像素最多的帧", into: &failures)
        check(tiff.flatMap { try? PasteboardIntake.frameToPaste($0, maximumPixels: 4) } == 1, "粘贴上限以内的图片照常解码", into: &failures)
        do {
            _ = try PasteboardIntake.frameToPaste(tiff ?? Data(), maximumPixels: 3)
            check(false, "超过粘贴上限的图片在解码前拒绝", into: &failures)
        } catch { check(error as? PasteboardIntakeError == .imageTooLarge(pixels: 4), "超过粘贴上限的图片在解码前拒绝", into: &failures) }
        runPasteboardReadingTests(tiff: tiff, folder: root, into: &failures)
    }

    private static func runStandalonePresetTests(folder: URL, into failures: inout [String]) {
        let store = ProcessingPresetStore(fileURL: folder.appendingPathComponent("exchange.json"))
        let url = folder.appendingPathComponent("example.jgvpreset")
        do {
            var preset = ProcessingPreset(name: "我的预设", mode: .imageUpscale, options: .init(scale: 3))
            preset.options.outputDirectory = folder
            preset.options.outputNaming.folderRoots = [folder]
            preset.options.setVideoRange(VideoRange(start: 1), for: folder.appendingPathComponent("private.mov"))
            try store.export(preset, to: url)
            let data = try Data(contentsOf: url)
            let text = String(decoding: data, as: UTF8.self)
            let imported = try store.importPreset(from: url)
            let copy = try store.importPreset(from: url, keepBoth: true)
            check(!text.contains("private.mov") && !text.contains("outputDirectory") && !text.contains("folderRoots")
                  && !text.contains("videoRangeSelections") && !text.contains("imageProtectionSelections")
                  && imported.options.scale == 3 && imported.id != preset.id,
                  "独立预设过滤单文件隐私路径并重新分配标识", into: &failures)
            check(copy.name == "我的预设（2）" && copy.id != imported.id && store.preset(named: imported.name) == imported
                  && (try? store.importPreset(from: url)) == nil, "导入冲突默认拒绝，可原子保留副本", into: &failures)
            let before = try Data(contentsOf: store.fileURL)
            let mutations = [
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3,\"sc\\u0061le\":3"),
                text.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":0"),
                text.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"schemaVersion\":2"),
                text.replacingOccurrences(of: "\"schemaVersion\":1", with: "\"future\":1"),
                text.replacingOccurrences(of: "\"kind\":\"scale\"", with: "\"kind\":\"unknown\""),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3,\"future\":true"),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3,\"outputDirectory\":\"file:///tmp\""),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3,\"customModelName\":\"../bad\""),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":999"),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":true"),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3.5"),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":null"),
                text.replacingOccurrences(of: "\"container\":\"auto\"", with: "\"container\":\"broken\""),
                text.replacingOccurrences(of: "\"scale\":3", with: "\"scale\":3,\"animatedImageFormat\":\"unknown\""),
                text.replacingOccurrences(of: "\"tileSize\":0", with: "\"tileSize\":9223372036854775807"),
                text.replacingOccurrences(of: "\"chunkStorageLimitGB\":6", with: "\"chunkStorageLimitGB\":65"),
                text.replacingOccurrences(of: "\"slowMotionFactor\":1", with: "\"slowMotionFactor\":0"),
                text.replacingOccurrences(of: "\"imageAIStrength\":1", with: "\"imageAIStrength\":1e309"),
                String(text.dropLast()) + ",}",
                #"{"schemaVersion":1,"mode":"imageUpscale","name":"缺参数"}"#,
            ]
            for (index, mutation) in mutations.enumerated() {
                try Data(mutation.utf8).write(to: url)
                check(mutation != text && (try? store.importPreset(from: url, keepBoth: true)) == nil
                      && (try? store.preset(fromReference: url.path)) == nil,
                      "严格校验独立预设变体 \(index)", into: &failures)
            }
            try Data(repeating: 32, count: ProcessingPresetStore.maximumFileBytes + 1).write(to: url)
            check((try? store.importPreset(from: url)) == nil && (try? Data(contentsOf: store.fileURL)) == before,
                  "拒绝超限或损坏的预设不改写库", into: &failures)
            let device = DisplayTarget(width: 320, height: 200, name: "私有设备名", displayUUID: "设备标识")
            preset.options.imageOutputSizing = .display(device, .fill)
            try store.export(preset, to: url)
            let exported = try String(contentsOf: url, encoding: .utf8)
            let display = try store.preset(fromReference: url.path)
            check(!exported.contains("设备标识") && !exported.contains("私有设备名")
                  && display.options.imageOutputSizing == .display(.init(width: 320, height: 200, name: "320×200"), .fill),
                  "共享的显示器预设保留尺寸，剔除设备 UUID 与设备名称", into: &failures)
            let pipe = folder.appendingPathComponent("blocked.jgvpreset")
            check(mkfifo(pipe.path, 0o600) == 0 && (try? store.importPreset(from: pipe)) == nil,
                  "拒绝读取非普通预设文件，不等待管道写端", into: &failures)
            let legacy = folder.appendingPathComponent("v112.json")
            try Data(#"{"name":"旧导入","mode":"imageUpscale","options":{"scale":4,"outputDirectory":"file:///private/secret/","videoRangeSelections":[{"input":"file:///private/secret/video.mp4","range":{"start":0.5}}]}}"#.utf8).write(to: legacy)
            let legacyResult = try store.importPreset(from: legacy)
            let library = try String(contentsOf: store.fileURL, encoding: .utf8)
            check(legacyResult.options.scale == 4 && legacyResult.options.videoRangeSelections.isEmpty
                  && !library.contains("secret"), "旧 JSON 可缺省字段，外部隐私路径不写入本机预设库", into: &failures)
            var long = ProcessingPreset(name: String(repeating: "甲", count: 80), mode: .imageUpscale, options: .init())
            long.options.videoRangeSelections = [.init(input: folder.appendingPathComponent("private.mov"), range: .init(start: 1))]
            try store.saveCustom(long)
            try store.export(long, to: url)
            let longDuplicate = try store.importPreset(from: url, keepBoth: true)
            let savedLibrary = try String(contentsOf: store.fileURL, encoding: .utf8)
            check(longDuplicate.name.count == 80 && longDuplicate.name.hasSuffix("（2）")
                  && !savedLibrary.contains("private.mov"),
                  "最长同名预设另存保留序号，保存时再次剔除修改后携带的路径", into: &failures)
        } catch {
            failures.append("独立预设交换失败，\(error.localizedDescription)")
        }
    }

    private static func runPresetNameTests(folder: URL, into failures: inout [String]) {
        check(ProcessingPreset.cleanName(" 甲\u{1B}[31m\u{0}乙\n丙\u{202E} ") == "甲[31m乙 丙"
              && ProcessingPreset.cleanName("👩‍👩‍👧 家庭 2×") == "👩‍👩‍👧 家庭 2×",
              "预设名称去掉控制字符和反向书写标记，保留表情", into: &failures)
        let store = ProcessingPresetStore(fileURL: folder.appendingPathComponent("names.json"))
        let source = folder.appendingPathComponent("hostile.json")
        do {
            try Data("{\"name\":\"坏\\u001b[2J名\\n字\",\"mode\":\"imageUpscale\",\"options\":{\"scale\":2}}".utf8).write(to: source)
            let imported = try store.importPreset(from: source)
            let saved = String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self)
            check(imported.name == "坏[2J名 字" && store.preset(named: imported.name)?.id == imported.id
                  && !saved.contains("u001b") && !saved.contains("\\n字"),
                  "导入的预设名称清理后再保存", into: &failures)
        } catch { check(false, "导入的预设名称清理后再保存：\(error)", into: &failures) }
        try? Data("{\"name\":\"\\u0000\\u0007\",\"mode\":\"imageUpscale\"}".utf8).write(to: source)
        check((try? store.importPreset(from: source)) == nil, "只含控制字符的预设名称被拒绝", into: &failures)
    }

    /// Every store value opens its own lock file, like a second copy of the app.
    private static func runPresetConcurrencyTests(folder: URL, into failures: inout [String]) {
        let file = folder.appendingPathComponent("shared.json")
        let count = 48
        DispatchQueue.concurrentPerform(iterations: count) { index in
            try? ProcessingPresetStore(fileURL: file)
                .saveCustom(ProcessingPreset(name: "并发 \(index)", mode: .imageUpscale, options: ProcessingOptions()))
        }
        let store = ProcessingPresetStore(fileURL: file)
        let saved = store.load().filter { !store.isBuiltIn($0) }
        check(saved.count == count, "同时保存的预设一个不丢（\(saved.count)/\(count)）", into: &failures)
        DispatchQueue.concurrentPerform(iterations: count) { index in
            guard index.isMultiple(of: 2) else { return }
            if let preset = saved.first(where: { $0.name == "并发 \(index)" }) {
                try? ProcessingPresetStore(fileURL: file).deleteCustom(id: preset.id)
            }
        }
        let remaining = Set(store.load().filter { !store.isBuiltIn($0) }.map(\.name))
        check(remaining == Set((0..<count).filter { !$0.isMultiple(of: 2) }.map { "并发 \($0)" }),
              "同时删除的预设都生效（剩 \(remaining.count)/\(count / 2)）", into: &failures)
    }

    /// Reads real but privately named pasteboards; the general one is untouched.
    private static func runPasteboardReadingTests(tiff: Data?, folder: URL, into failures: inout [String]) {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.jiguang.visionmac.selftest.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        func action(_ items: [NSPasteboardWriting]) -> PasteboardIntakeAction {
            pasteboard.clearContents()
            if !items.isEmpty { pasteboard.writeObjects(items) }
            return PasteboardIntake.classify(PasteboardSnapshot(reading: pasteboard))
        }
        func item(_ contents: [(NSPasteboard.PasteboardType, Data)]) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            for (type, data) in contents { item.setData(data, forType: type) }
            return item
        }
        guard let tiff, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            check(false, "剪贴板测试素材可生成", into: &failures)
            return
        }
        let first = folder.appendingPathComponent("a.png"), second = folder.appendingPathComponent("b.mov")
        check(action([]) == .empty, "读取空剪贴板", into: &failures)
        check(action(["一段文字" as NSString]) == .text, "读取纯文本剪贴板", into: &failures)
        check(action([first as NSURL, second as NSURL]) == .files([first, second]), "读取多个文件", into: &failures)
        check(action([folder as NSURL]) == .files([folder]) || action([folder as NSURL]) == .files([URL(fileURLWithPath: folder.path, isDirectory: true)]),
              "读取文件夹", into: &failures)
        check(action([item([(.png, png)])]) == .image, "读取 PNG", into: &failures)
        check(action([item([(.png, png), (.tiff, tiff)])]) == .image
              && PasteboardSnapshot(reading: pasteboard).imageData.flatMap(PasteboardIntake.largestImageFrame)?.pixels == 4,
              "多种编码并存时取像素最多的一份", into: &failures)
        check(action([item([(.URL, Data("https://example.com/a.png".utf8)), (.string, Data("https://example.com/a.png".utf8)), (.png, png)])]) == .image,
              "网页图片优先于链接", into: &failures)
        check(action([item([(.init("com.jiguang.selftest.unknown"), Data([1]))])]) == .unsupported, "未知内容给出说明", into: &failures)
    }
}

private func makeMultiFrameTIFF() -> Data? {
    let destinationData = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(destinationData, "public.tiff" as CFString, 2, nil) else { return nil }
    func image(width: Int, height: Int) -> CGImage? {
        let bytes = Data(repeating: 180, count: width * height * 4)
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
    guard let small = image(width: 1, height: 1), let large = image(width: 2, height: 2) else { return nil }
    CGImageDestinationAddImage(destination, small, nil)
    CGImageDestinationAddImage(destination, large, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return destinationData as Data
}
