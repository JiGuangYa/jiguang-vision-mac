import Darwin
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runAutomationTests(into failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-watch-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try testNDJSON(root: root, into: &failures)
            try testWatchFolder(root: root.resolvingSymlinksInPath(), into: &failures)
        } catch {
            failures.append("自动化工作流自检失败，\(error)")
        }
    }

    private static func testNDJSON(root: URL, into failures: inout [String]) throws {
        let batch = ["batch-image", "--素材.png", "两个 字.png", "--", "--name-template", "--json", "--tta"]
        check(!NDJSONArguments(batch).enabled && NDJSONArguments(batch).arguments == batch,
              "机器输出标记作为模板值时保留普通输出", into: &failures)
        for tokens in [["--json"] + batch, batch + ["--json"], Array(batch.prefix(4)) + ["--json"] + batch.dropFirst(4)] {
            let parsed = NDJSONArguments(Array(tokens))
            check(parsed.enabled && parsed.arguments == batch, "机器输出保留批量路径、分隔符和选项值", into: &failures)
        }
        let raw = ["image", "--原图.png", "--output", "--json"]
        check(!NDJSONArguments(raw).enabled && NDJSONArguments(["--json"] + raw).arguments == raw,
              "以双短横开头的源文件和输出目录保持原样", into: &failures)
        let incomplete = ["image", "源.png", "--scale"]
        let unknown = ["batch-image", "--素材.png", "--", "--unknown"]
        for tokens in [incomplete, unknown, ["audit-video", "原片", "成品", "--expected-fps"]] {
            let parsed = NDJSONArguments(tokens + ["--json"])
            check(parsed.enabled && parsed.arguments == tokens, "缺少值或未知选项时末尾机器输出标记仍生效", into: &failures)
        }
        let options = ["--name-template", "--preset", "--tta", "--output", "--model", "--preset", "照片 2× 极速"]
        check(NDJSONArguments.optionIndex("--preset", in: options) == 5 &&
              NDJSONArguments.optionIndex("--model", in: options) == nil,
              "预解析预设与模型不会误取输出路径或模板", into: &failures)
        let video = ["video-upscale", "--resume", "--name-template", "--resume"]
        check(!NDJSONArguments(video).keepsSegments && NDJSONArguments(video + ["--resume"]).keepsSegments,
              "取消提示只依据真实续跑开关", into: &failures)

        let log = root.appendingPathComponent("events.ndjson")
        try Data().write(to: log)
        let handle = try FileHandle(forWritingTo: log)
        let stream = NDJSONStream(command: "batch-image", destination: handle)
        let special = root.appendingPathComponent("原图\t\"换行\n反斜杠\\.png")
        stream.beginProcessing([special, special])
        check(try Data(contentsOf: log).last == 10, "机器输出首事件无需等待命令退出", into: &failures)
        DispatchQueue.concurrentPerform(iterations: 48) { index in
            stream.progress(.init(fraction: Double(index) / 48, stage: "并发", detail: "行\n\(index)", input: special))
        }
        stream.progress(.init(fraction: 1, stage: "已完成", detail: special.path, kind: .completedFile, input: special))
        stream.progress(.init(fraction: 1, stage: "失败", detail: "失败\n原因", kind: .failedFile, input: special))
        stream.finish(exitCode: 2, code: "batch_failed", message: "部分失败")
        stream.progress(.init(fraction: 0, stage: "迟到"))
        try handle.close()
        let rows = try Data(contentsOf: log).split(separator: 10).compactMap {
            try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
        let fractions = rows.compactMap { $0["fraction"] as? Double }
        check(rows.count == 53 && rows.enumerated().allSatisfy { $0.element["sequence"] as? Int == $0.offset + 1 }
              && fractions == fractions.sorted() && rows[49]["output"] as? String == special.path,
              "并发逐行事件顺序、转义、终态后禁止迟到进度", into: &failures)
        check(rows.last?["exitCode"] as? Int == 2 && rows.last?["attempted"] as? Int == 2
              && rows.last?["succeeded"] as? Int == 1 && rows.last?["failed"] as? Int == 1,
              "机器输出独立统计重复路径与部分失败", into: &failures)

        let pipe = Pipe()
        let broken = NDJSONStream(command: "image", destination: pipe.fileHandleForWriting)
        try pipe.fileHandleForReading.close()
        broken.beginProcessing([special])
        try pipe.fileHandleForWriting.close()
        check(broken.writeFailed, "读取端关闭时捕获管道错误，保留处理器清理机会", into: &failures)

        let concurrent = root.appendingPathComponent("concurrent.ndjson")
        try Data().write(to: concurrent)
        let file = try FileHandle(forWritingTo: concurrent)
        let parallel = NDJSONStream(command: "batch-image", destination: file)
        parallel.beginProcessing(Array(repeating: special, count: 96))
        DispatchQueue.concurrentPerform(iterations: 96) { index in
            parallel.progress(.init(fraction: Double(index) / 95, stage: "并发结果", detail: "\(index)",
                                    kind: index.isMultiple(of: 3) ? .failedFile : .completedFile, input: special))
        }
        parallel.finish(exitCode: 2, code: "batch_failed", message: "部分失败")
        try file.close()
        let events = try Data(contentsOf: concurrent).split(separator: 10).compactMap {
            try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]
        }
        check(events.count == 99 && events.last?["attempted"] as? Int == 96 &&
              events.last?["succeeded"] as? Int == 64 && events.last?["failed"] as? Int == 32 &&
              events.filter { $0["status"] as? String == "failed" }.count == 32 &&
              events.enumerated().allSatisfy { $0.element["sequence"] as? Int == $0.offset + 1 },
              "并发成功与失败逐项发出，计数与终态一致", into: &failures)
    }

    private static func testWatchFolder(root: URL, into failures: inout [String]) throws {
        let manager = FileManager.default
        let input = root.appendingPathComponent("输入", isDirectory: true)
        let output = input.appendingPathComponent("输出", isDirectory: true)
        let state = root.appendingPathComponent("记录", isDirectory: true)
        let store = WatchFolderStore(directory: state)
        try manager.createDirectory(at: output, withIntermediateDirectories: true)
        let preset = ProcessingPreset(name: "监视", mode: .imageUpscale, options: ProcessingOptions(model: .photoFast))
        let config = try WatchFolderConfiguration(input: input, output: output, preset: preset, enabled: true)
        check(try store.loadConfiguration() == nil, "未配置监视时默认关闭", into: &failures)
        try store.saveConfiguration(config)
        check(try store.loadConfiguration() == config && config.options.outputDirectory == output,
              "监视配置含授权目录与独立预设快照", into: &failures)
        let settings = state.appendingPathComponent("watch-folder.json")
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: settings.path)
        check((try? store.loadConfiguration()) == nil, "监视拒绝向其他用户开放的配置文件", into: &failures)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: settings.path)
        let saved = state.appendingPathComponent("已保存.json")
        try manager.moveItem(at: settings, to: saved)
        try manager.createSymbolicLink(at: settings, withDestinationURL: saved)
        check((try? store.loadConfiguration()) == nil, "监视配置不跟随同用户私有符号链接", into: &failures)
        try manager.removeItem(at: settings)
        try manager.moveItem(at: saved, to: settings)
        check((try? WatchFolderConfiguration(input: input, output: input, preset: preset, enabled: true)) == nil
              && (try? WatchFolderConfiguration(input: output, output: input, preset: preset, enabled: true)) == nil,
              "监视拒绝同目录与输出内的输入目录", into: &failures)

        let example = root.appendingPathComponent("样本.png")
        guard let context = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let picture = context.makeImage(),
              let writer = CGImageDestinationCreateWithURL(example as CFURL, "public.png" as CFString, 1, nil)
        else { throw WatchFolderIssue("无法构造监视测试图像") }
        CGImageDestinationAddImage(writer, picture, nil)
        guard CGImageDestinationFinalize(writer) else { throw WatchFolderIssue("无法写入监视测试图像") }
        for name in ["输出", "SnowLeopard Output", "JiGuang Vision Output", "JiGuang Vision Preview", ".隐藏"] {
            let folder = input.appendingPathComponent(name, isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try manager.copyItem(at: example, to: folder.appendingPathComponent("成品.png"))
        }
        for name in [".隐藏.png", "未完成.part.png", "未完成.tmp.png", "~临时.png", "不支持.txt"] {
            try manager.copyItem(at: example, to: input.appendingPathComponent(name))
        }
        try manager.createSymbolicLink(at: input.appendingPathComponent("链接.png"), withDestinationURL: example)
        try manager.createSymbolicLink(at: input.appendingPathComponent("循环"), withDestinationURL: root)
        let target = input.appendingPathComponent("正式.png")
        var scanner = WatchFolderScanner()
        func scan() throws -> WatchFolderFile? { try scanner.scan(config, store: store) }
        check(try scan() == nil && scan() == nil && scan() == nil, "过滤隐藏、临时、生成目录、符号链接与循环", into: &failures)
        try Data([1]).write(to: target)
        check(try scan() == nil && scan() == nil, "监视不接收仅两次观测的半写文件", into: &failures)
        try manager.removeItem(at: target)
        try manager.moveItem(at: input.appendingPathComponent("未完成.part.png"), to: target)
        check(try scan() == nil && scan() == nil, "重命名发布从首次稳定观测开始", into: &failures)
        let timestamp = Date(timeIntervalSince1970: 1_600_000_000)
        try manager.setAttributes([.modificationDate: timestamp], ofItemAtPath: target.path)
        check(try scan() == nil && scan() == nil, "仅修改时间变化也重置稳定计数", into: &failures)
        guard let first = try scan() else { throw WatchFolderIssue("稳定文件未被发现") }
        let initial = WatchFolderClaim(file: first, configuration: config)
        check(try first.url == target && store.reserve(initial) && !store.reserve(initial) && scan() == nil,
              "同一稳定素材只准入一次", into: &failures)
        let restart = WatchFolderStore(directory: state)
        check(try !restart.reserve(initial) && restart.heldCount == 1 && restart.claim(for: initial.identifier) == initial,
              "取消与异常退出后不热循环，跨重启认领归属不变", into: &failures)
        try restart.retry(in: config)
        let retried = WatchFolderClaim(file: first, configuration: config)
        check(try restart.reserve(retried), "显式重试可重新提交未完成素材", into: &failures)
        let product = output.appendingPathComponent("已生成.png")
        try manager.copyItem(at: example, to: product)
        restart.committed(initial, input: target, output: product)
        check(try restart.heldCount == 1 && restart.claim(for: retried.identifier) == retried,
              "同路径同指纹重试后，旧会话不能结算新认领", into: &failures)
        var locks = QueuePresetLocks()
        locks.assign(preset, to: [target])
        func session(_ id: UUID) -> PendingProcessingSession {
            PendingProcessingSession(identifier: id, mode: preset.mode, options: config.options,
                                     remainingInputs: [target], presetLocks: locks)
        }
        check(retried.matches(session(retried.identifier)) && !retried.matches(session(UUID())),
              "仅相同恢复会话和锁定配方可接管监视认领", into: &failures)
        restart.committed(retried, input: target, output: product)
        let completed = WatchFolderStore(directory: state)
        var committed = session(retried.identifier)
        committed.markCompleted(input: target, output: product)
        check(try completed.recoverOwner(for: committed) == retried && completed.heldCount == 0,
              "已写入成品但未清理的恢复记录仍保留监视归属", into: &failures)
        let renamed = input.appendingPathComponent("改名.png")
        try manager.moveItem(at: target, to: renamed)
        try manager.moveItem(at: product, to: input.appendingPathComponent("移出的成品.png"))
        func rescan() throws -> WatchFolderFile? { try scanner.scan(config, store: completed) }
        check(try rescan() == nil && rescan() == nil && rescan() == nil && completed.heldCount == 0,
              "成品离线记录跨重启与源文件改名去重", into: &failures)
        try manager.copyItem(at: example, to: target)
        try manager.setAttributes([.modificationDate: timestamp], ofItemAtPath: target.path)
        let fd = open(target.path, O_WRONLY | O_EXLOCK | O_NONBLOCK)
        guard fd >= 0 else { throw WatchFolderIssue("无法独占测试图片") }
        let locked = try rescan() == nil && rescan() == nil && rescan() == nil && scanner.warning != nil
        close(fd)
        check(try locked && rescan() == nil && rescan() == nil && rescan()?.url == target,
              "写入占用解除后可识别同路径、同尺寸、同修改时间的替换文件", into: &failures)
        guard let second = try rescan() else { throw WatchFolderIssue("未发现第二份稳定素材") }
        let older = WatchFolderClaim(file: second, configuration: config)
        check(try completed.reserve(older), "可认领同路径的替换版本", into: &failures)
        let movie = ProcessingPreset(name: "视频", mode: .videoUpscale, options: ProcessingOptions(model: .anime))
        let other = try WatchFolderConfiguration(input: input, output: output, preset: movie, enabled: true)
        try completed.retry(in: other)
        check(try completed.heldCount(in: other) == 0 && completed.claim(for: older.identifier) == older,
              "视频配置重试不释放图片的待核实认领", into: &failures)
        try manager.removeItem(at: target)
        try manager.copyItem(at: example, to: target)
        try manager.setAttributes([.modificationDate: timestamp], ofItemAtPath: target.path)
        try manager.copyItem(at: example, to: product)
        completed.committed(older, input: target, output: product)
        check(try completed.claim(for: older.identifier) == older && rescan() == nil && rescan() == nil,
              "输出提交时输入已替换，旧版本待核实且新版本重新检查稳定性", into: &failures)
        guard let third = try rescan() else { throw WatchFolderIssue("替换文件被错误结算") }
        let newer = WatchFolderClaim(file: third, configuration: config)
        check(try completed.reserve(newer) && completed.heldCount == 2, "同名不同指纹可以分别认领", into: &failures)
        completed.committed(newer, input: target, output: product)
        check(try completed.heldCount == 1 && completed.claim(for: older.identifier) == older &&
              completed.claim(for: newer.identifier) == nil && rescan() == nil,
              "同名文件仅结算当前认领，保留旧版待核实记录", into: &failures)
        let blocked = input.appendingPathComponent("不可读.png")
        try manager.copyItem(at: example, to: blocked)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: blocked.path)
        check(try rescan() == nil && rescan() == nil && rescan() == nil && scanner.warning != nil,
              "不可读素材显示原因且不提交", into: &failures)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: blocked.path)
        check(try rescan() == nil && rescan() == nil && rescan()?.url == blocked && scanner.warning == nil,
              "恢复权限后等待完整观测窗口", into: &failures)
        try manager.removeItem(at: blocked)
        let aliasOutput = input.appendingPathComponent("Rendered", isDirectory: true)
        try manager.createDirectory(at: aliasOutput, withIntermediateDirectories: false)
        try manager.copyItem(at: example, to: aliasOutput.appendingPathComponent("别名成品.png"))
        let alias = input.appendingPathComponent("RENDERED", isDirectory: true)
        if manager.fileExists(atPath: alias.path) {
            let alternate = try WatchFolderConfiguration(input: input, output: alias, preset: preset, enabled: true)
            var boundary = WatchFolderScanner()
            try manager.moveItem(at: output, to: root.appendingPathComponent("原输出", isDirectory: true))
            for _ in 0..<3 {
                check(try boundary.scan(alternate, store: completed) == nil, "大小写别名仍排除整个成品子树", into: &failures)
            }
            try manager.moveItem(at: root.appendingPathComponent("原输出", isDirectory: true), to: output)
        }
        try manager.moveItem(at: output, to: root.appendingPathComponent("移走"))
        try manager.createSymbolicLink(at: output, withDestinationURL: input)
        do {
            _ = try rescan()
            failures.append("输出目录被符号链接替换后不应继续扫描")
        } catch { check(true, "输出目录失效或被替换时停止提交", into: &failures) }
    }
}
