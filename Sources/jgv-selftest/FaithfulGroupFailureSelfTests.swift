import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

/// Blocks every completed-output checkpoint until `expected` of them have
/// arrived (or a timeout passes), then fails them all, so two parallel
/// faithful groups are guaranteed to fail their journal appends together.
private final class CheckpointFailureBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private let expected: Int
    private var arrivals = 0

    init(expected: Int) { self.expected = expected }

    func record(_ change: ProcessingSessionChange) throws {
        guard case .completed = change else { return }
        condition.lock()
        arrivals += 1
        condition.broadcast()
        let deadline = Date().addingTimeInterval(30)
        while arrivals < expected, condition.wait(until: deadline) {}
        condition.unlock()
        throw POSIXError(.ENOSPC)
    }
}

private final class FaithfulProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    private var workRoots: [URL] = []
    private var failedInputs: [URL] = []
    private var measurements: [AIUpscaleCostSample] = []

    func record(_ update: ProgressUpdate) {
        if let sample = update.aiCostSample { lock.withLock { measurements.append(sample) } }
        switch update.kind {
        case .completedFile:
            lock.withLock { values.append(URL(fileURLWithPath: update.detail).standardizedFileURL.path) }
        case .workingDirectory:
            lock.withLock { workRoots.append(URL(fileURLWithPath: update.detail, isDirectory: true)) }
        case .failedFile:
            if let input = update.input { lock.withLock { failedInputs.append(input) } }
        default: break
        }
    }

    var outputs: [String] { lock.withLock { values } }
    var directories: [URL] { lock.withLock { workRoots } }
    var failures: [URL] { lock.withLock { failedInputs } }
    var samples: [AIUpscaleCostSample] { lock.withLock { measurements } }
}

/// Regression checks B1, R2, B3, B4, R1-07 and R1-08. Run the real
/// faithful pipeline in a child process against a fake
/// Real-ESRGAN engine (FFmpeg Lanczos), like the comparison batch fixture.
extension SelfTest {
    static func runFaithfulGroupFailureTests(into failures: inout [String]) async {
        let discovered = ToolLocator.discover()
        guard let ffmpeg = discovered.ffmpeg, let ffprobe = discovered.ffprobe else {
            print("跳过忠实分组失败自检：本机未安装 FFmpeg / FFprobe")
            return
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-faithful-groups-\(UUID().uuidString)", isDirectory: true)
        defer {
            _ = chmod(root.appendingPathComponent("unwritable-folder/B").path, 0o755)
            try? FileManager.default.removeItem(at: root)
        }
        do {
            try prepareFakeRealESRGAN(root: root, ffmpeg: ffmpeg, ffprobe: ffprobe)
        } catch {
            check(false, "忠实分组失败自检夹具准备：\(error.localizedDescription)", into: &failures)
            return
        }
        let executable = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).standardizedFileURL.path
        let scenarios = [
            ("ai-samples", "单图与同尺寸组按原生倍率校准，混合尺寸组不污染测速"),
            ("unwritable-folder", "B1 只读输出目录只让该目录组逐文件失败，其他目录组照常完成"),
            ("parallel-checkpoint", "R2 两路并行目录组同时检查点失败时，每个已发布输出都回报给续跑点"),
            ("group-split", "B3 同一输出目录的忠实图片按最多 32 张 / 96 MP 分组推理"),
            ("low-space", "B3 分组推理前预检剩余空间，空间不足时只让该组以可读错误失败"),
            ("single-low-space", "R1-07 单张按倍率输出只剩 1 字节时，创建工作目录和调用引擎前即报空间不足"),
            ("strength-low-space", "R2-03 AI 强度 25% 时预检冻结副本、原生推理和融合图，空间不足只跳过首图"),
            ("text-low-space", "R2-03 文字保护在登记工作目录前检查空间，后图正常完成"),
            ("manual-low-space", "R2-03 手动保护框在登记工作目录前检查空间，未框选的后图沿用默认预算"),
            ("interpolation-low-space", "R2-03 AI 强度 0% 逐图预检，不计入推理和融合图"),
            ("oversized-low-space", "R1-07 两张超出 96 MP 的单图独占运行，空间不足只影响第一个目录"),
            ("tail-low-space", "R1-07 前 32 张正常提交，空间不足时第 33 张不启动推理"),
            ("display-low-space", "R1-07 适配显示器按裁切后尺寸、实际推理倍率和最终尺寸预检空间"),
            ("display-no-ai", "R1-07 适配显示器跳过 AI 时只计算源图、缩放图和成品"),
            ("engine-crash", "B4 合并推理进程崩溃时逐文件回退，只淘汰坏文件；重试时坏文件单独推理"),
            ("fallback-directory", "R1-08 合并推理异常退出后重建目录失败，逐文件报告并继续下一个目录"),
        ]
        for (scenario, name) in scenarios {
            var detail = ""
            do {
                _ = try await ProcessRunner().run(
                    executable: URL(fileURLWithPath: "/usr/bin/env"),
                    arguments: ["JGV_RESOURCES_DIR=\(root.path)", executable,
                                "--faithful-group-fixture", root.path, scenario]
                )
            } catch {
                detail = "：" + (error.localizedDescription.split(separator: "\n").suffix(3).joined(separator: " "))
            }
            check(detail.isEmpty, name + detail, into: &failures)
        }
    }

    private static func prepareFakeRealESRGAN(root: URL, ffmpeg: URL, ffprobe: URL) throws {
        let manager = FileManager.default
        let tools = root.appendingPathComponent("tools")
        let models = root.appendingPathComponent("models/realesrgan")
        try manager.createDirectory(at: tools, withIntermediateDirectories: true)
        try manager.createDirectory(at: models, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: tools.appendingPathComponent("ffmpeg"), withDestinationURL: ffmpeg)
        try manager.createSymbolicLink(at: tools.appendingPathComponent("ffprobe"), withDestinationURL: ffprobe)
        for name in ProcessingOptions().model.requiredModelFilenames {
            try Data().write(to: models.appendingPathComponent(name))
        }
        let engine = tools.appendingPathComponent("realesrgan-ncnn-vulkan")
        // Every call is logged to tools/calls ("dir <count> <widths…>" or
        // "single <width>"). An image exactly 13 px wide makes the engine exit
        // with status 3, like a decoder crash, in either mode.
        let script = #"""
        #!/bin/zsh
        set -eu
        tool="${0:A:h}/ffmpeg"; probe="${0:A:h}/ffprobe"; calls="${0:A:h}/calls"
        input=""; output=""; scale=4
        while (( $# )); do
          case "$1" in
            -i) input="$2"; shift 2 ;;
            -o) output="$2"; shift 2 ;;
            -s) scale="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        width() { "$probe" -v error -select_streams v:0 -show_entries stream=width -of csv=p=0 "$1" }
        if [[ -d "$input" ]]; then
          files=("$input"/*(N))
          widths=()
          for file in $files; do widths+=("$(width "$file")"); done
          echo "dir ${#files} ${widths[*]}" >> "$calls"
          for file in $files; do
            if [[ "$(width "$file")" == 13 ]]; then echo "simulated engine crash" >&2; exit 3; fi
            "$tool" -v error -y -i "$file" -vf "scale=iw*${scale}:ih*${scale}:flags=lanczos" "$output/${file:t:r}.png"
            echo "$file -> $output/${file:t:r}.png done"
          done
        else
          echo "single $(width "$input")" >> "$calls"
          if [[ "$(width "$input")" == 13 ]]; then echo "simulated engine crash" >&2; exit 3; fi
          "$tool" -v error -y -i "$input" -vf "scale=iw*${scale}:ih*${scale}:flags=lanczos" "$output"
        fi
        """#
        try Data(script.utf8).write(to: engine)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
    }

    private static func writeGradientPNG(_ url: URL, width: Int, height: Int) throws {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { throw ProcessorError.invalidMedia("无法创建夹具画布") }
        // Bound drawing work even for the >96 MP inference fixture.
        let step = max(1, min(width, height) / 64)
        for y in stride(from: 0, to: height, by: step) {
            for x in stride(from: 0, to: width, by: step) {
                context.setFillColor(CGColor(srgbRed: Double(x) / Double(width), green: Double(y) / Double(height), blue: 0.4, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: step, height: step))
            }
        }
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw ProcessorError.invalidMedia("无法写入夹具图片")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("无法写入夹具图片") }
    }

    /// Child-process entry point: `--faithful-group-fixture <root> <scenario>`.
    static func runFaithfulGroupFixture(root: URL, scenario: String) async -> Int32 {
        do {
            guard ToolLocator.discover().realESRGAN?.standardizedFileURL ==
                    root.appendingPathComponent("tools/realesrgan-ncnn-vulkan").standardizedFileURL else {
                throw ProcessorError.invalidMedia("忠实分组自检拒绝运行非夹具引擎")
            }
            let scenarioRoot = root.appendingPathComponent(scenario, isDirectory: true)
            try Data().write(to: callsLog(root))
            var options = ProcessingOptions(scale: 2)
            options.imageAIStrength = 1
            options.imageOutputFormat = .png
            switch scenario {
            case "ai-samples":
                let inputs = try makeFolders(["A"], in: scenarioRoot)
                let key = AIUpscaleCostKey(currentModel: options.currentModel, requestedScale: 2, usesTTA: false, usesCoreML: false)
                for fixture in ["single", "mixed", "uniform"] {
                    if fixture == "uniform" { try writeGradientPNG(inputs[1], width: 48, height: 32) }
                    let recorder = FaithfulProgressRecorder()
                    let report = try await MediaProcessor().processBatch(
                        inputs: fixture == "single" ? [inputs[0]] : inputs, mode: .imageUpscale,
                        options: options, progress: recorder.record
                    )
                    guard report.isCompleteSuccess, recorder.samples.count == (fixture == "mixed" ? 0 : 1),
                          recorder.samples.allSatisfy({ $0.key == key && $0.secondsPerInputMegapixel > 0 }) else {
                        throw ProcessorError.invalidMedia("测速样本不符：\(fixture)，\(recorder.samples)")
                    }
                }
            case "unwritable-folder":
                let inputs = try makeFolders(["A", "B", "C"], in: scenarioRoot)
                let lockedFolder = scenarioRoot.appendingPathComponent("B", isDirectory: true)
                guard chmod(lockedFolder.path, 0o555) == 0 else { throw POSIXError(.EPERM) }
                defer { _ = chmod(lockedFolder.path, 0o755) }
                let report = try await MediaProcessor().processBatch(
                    inputs: inputs, mode: .imageUpscale, options: options, progress: { _ in }
                )
                let completed = report.completions.map(\.input)
                let failed = report.failures.map(\.input)
                guard completed == [inputs[0], inputs[1], inputs[4], inputs[5]],
                      failed == [inputs[2], inputs[3]] else {
                    throw ProcessorError.invalidMedia("报告不符：完成 \(completed.map(\.lastPathComponent))，失败 \(failed.map(\.lastPathComponent))")
                }
            case "parallel-checkpoint":
                let inputs = try makeFolders(["A", "B"], in: scenarioRoot)
                let barrier = CheckpointFailureBarrier(expected: 2)
                let recorder = FaithfulProgressRecorder()
                let processor = MediaProcessor(
                    runner: ProcessRunner(),
                    generativeProcessor: GenerativeImageProcessor(),
                    faithfulInferenceConcurrencyOverride: 2
                )
                var thrownOutput: String?
                do {
                    _ = try await processor.processBatch(
                        inputs: inputs, mode: .imageUpscale, options: options,
                        recoveryCheckpointHandler: barrier.record, progress: recorder.record
                    )
                } catch ProcessorError.recoveryCheckpointFailed(let change, _) {
                    if case .completed(_, let output) = change { thrownOutput = output.standardizedFileURL.path }
                }
                let published = try ["A", "B"].flatMap { folder -> [String] in
                    let output = scenarioRoot.appendingPathComponent("\(folder)/JiGuang Vision Output", isDirectory: true)
                    return try FileManager.default.contentsOfDirectory(atPath: output.path)
                        .filter { !$0.hasPrefix(".") }
                        .map { output.appendingPathComponent($0).standardizedFileURL.path }
                }
                let accounted = Set(recorder.outputs + [thrownOutput].compactMap { $0 })
                guard published.count == 2 else {
                    throw ProcessorError.invalidMedia("夹具没有让两个目录组同时提交：\(published)")
                }
                guard thrownOutput != nil, Set(published) == accounted else {
                    throw ProcessorError.invalidMedia("已发布 \(published.count) 个输出，只回报 \(accounted.count) 个")
                }
            case "group-split", "tail-low-space":
                // 33 small images in one explicit output folder: 32 + 1.
                let folder = scenarioRoot.appendingPathComponent("photos", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let inputs = try (1...33).map { index -> URL in
                    let input = folder.appendingPathComponent(String(format: "p%02d.png", index))
                    try writeGradientPNG(input, width: 24, height: 20)
                    return input
                }
                options.outputDirectory = scenarioRoot.appendingPathComponent("out", isDirectory: true)
                let recorder = FaithfulProgressRecorder()
                let processor = scenario == "group-split" ? MediaProcessor() : spaceLimitedProcessor { _ in
                    recorder.outputs.count == 32 ? 1 : 1_000_000_000_000
                }
                let report = try await processor.processBatch(
                    inputs: inputs, mode: .imageUpscale, options: options, progress: recorder.record
                )
                let calls = engineCalls(root)
                let directoryCounts = calls.filter { $0.hasPrefix("dir ") }.compactMap { Int($0.split(separator: " ")[1]) }
                if scenario == "tail-low-space" {
                    guard report.completions.map(\.input) == Array(inputs.prefix(32)),
                          report.failures.map(\.input) == [inputs[32]],
                          report.failures.first?.message.contains("空间不足") == true,
                          directoryCounts == [32], calls.count == 1, recorder.directories.count == 1 else {
                        throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))，调用 \(calls.map { $0.prefix(12) })")
                    }
                    break
                }
                guard report.completions.map(\.input) == inputs, report.failures.isEmpty else {
                    throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))")
                }
                guard directoryCounts.max() == 32, calls.count == 2 else {
                    throw ProcessorError.invalidMedia("引擎调用不符：\(calls.map { $0.prefix(12) })")
                }
            case "low-space":
                let inputs = try makeFolders(["A", "B"], in: scenarioRoot)
                let lowFolder = scenarioRoot.appendingPathComponent("B", isDirectory: true).standardizedFileURL.path
                let processor = spaceLimitedProcessor { url in
                    url.standardizedFileURL.path.hasPrefix(lowFolder) ? 1_000_000 : 1_000_000_000_000
                }
                let report = try await processor.processBatch(
                    inputs: inputs, mode: .imageUpscale, options: options, progress: { _ in }
                )
                let lowOutput = scenarioRoot.appendingPathComponent("B/JiGuang Vision Output", isDirectory: true)
                let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: lowOutput.path)) ?? [])
                guard report.completions.map(\.input) == [inputs[0], inputs[1]],
                      report.failures.map(\.input) == [inputs[2], inputs[3]],
                      report.failures.allSatisfy({ $0.message.contains("空间不足") }),
                      leftovers.isEmpty else {
                    throw ProcessorError.invalidMedia(
                        "完成 \(report.completions.map(\.input.lastPathComponent))，失败 \(report.failures.map(\.message))，残留 \(leftovers)"
                    )
                }
            case "single-low-space", "display-low-space", "display-no-ai":
                let input = scenarioRoot.appendingPathComponent("source.png")
                let output = scenarioRoot.appendingPathComponent("out", isDirectory: true)
                try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
                try writeGradientPNG(input, width: 64, height: 32)
                options.outputDirectory = output
                let required: Int64
                let expectedCalls: [String]
                if scenario == "display-low-space" {
                    options.imageOutputSizing = .display(DisplayTarget(width: 48, height: 48, name: "填满"), .fill)
                    // 32² crop, 128² native inference (2× tier, 4× model), two 48² outputs.
                    required = 256 * 1_024 * 1_024 + 4 * (1_024 + 16_384 + 2 * 2_304)
                    expectedCalls = ["single 32"]
                } else if scenario == "display-no-ai" {
                    options.imageOutputSizing = .display(DisplayTarget(width: 32, height: 32, name: "保留"), .fit)
                    // Fit produces 32×16, with no inference PNG.
                    required = 256 * 1_024 * 1_024 + 4 * (2_048 + 2 * 512)
                    expectedCalls = []
                } else {
                    required = 256 * 1_024 * 1_024 + 4 * (2_048 + 32_768 + 2 * 8_192)
                    expectedCalls = ["single 64"]
                }
                let recorder = FaithfulProgressRecorder()
                let available: Int64 = scenario == "single-low-space" ? 1 : required - 1
                let report = try await spaceLimitedProcessor { _ in available }.processBatch(
                    inputs: [input], mode: .imageUpscale, options: options, progress: recorder.record
                )
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: output.path)
                guard report.completions.isEmpty, report.failures.map(\.input) == [input],
                      report.failures.first?.message.contains("临时空间不足") == true,
                      recorder.directories.isEmpty, leftovers.isEmpty, engineCalls(root).isEmpty else {
                    throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))，登记目录 \(recorder.directories.count)，调用 \(engineCalls(root))，残留 \(leftovers)")
                }
                let retry = try await spaceLimitedProcessor { _ in required }.processBatch(
                    inputs: [input], mode: .imageUpscale, options: options, progress: { _ in }
                )
                guard retry.completions.map(\.input) == [input], retry.failures.isEmpty,
                      engineCalls(root) == expectedCalls else {
                    throw ProcessorError.invalidMedia("空间刚好时失败 \(retry.failures.map(\.message))，调用 \(engineCalls(root))")
                }
            case "strength-low-space", "text-low-space", "manual-low-space", "interpolation-low-space":
                // Separate output folders force singleton jobs even with grouping enabled.
                let inputs = ["A", "B"].map { scenarioRoot.appendingPathComponent("\($0)/source.png") }
                for input in inputs {
                    try FileManager.default.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
                try writeGradientPNG(inputs[0], width: 128, height: 96)
                try FileManager.default.copyItem(at: inputs[0], to: inputs[1])
                switch scenario {
                case "strength-low-space": options.imageAIStrength = 0.25
                case "text-low-space": options.protectImageText = true
                case "manual-low-space":
                    options.imageProtectionSelections = [ImageProtectionSelection(
                        input: inputs[0], sourceSHA256: try PhotoFidelityProcessor.sourceSHA256(inputs[0]),
                        rectangles: [ImageProtectionRectangle(x: 0, y: 0, width: 0.5, height: 0.5)]
                    )]
                default: options.imageAIStrength = 0
                }
                let sourceBytes = Int64(try Data(contentsOf: inputs[0]).count)
                let headroom: Int64 = 256 * 1_024 * 1_024
                let pixels: Int64 = 128 * 96
                let nativeBytes = 4 * pixels * 16
                let finalBytes = 4 * pixels * 4
                // Two exact source copies, staged 2× PNG and committed output.
                // Only nonzero strength also writes a native 4× PNG and a fused 2× PNG.
                let usesAI = options.imageAIStrength > 0
                let required = headroom + 2 * sourceBytes + 2 * finalBytes + (usesAI ? nativeBytes + finalBytes : 0)
                let second = scenario == "manual-low-space" ? headroom + 4 * pixels + nativeBytes + 2 * finalBytes : required
                let processor = spaceLimitedProcessor { url in
                    url.deletingLastPathComponent().lastPathComponent == "A" ? required - 1 : second
                }
                let recorder = FaithfulProgressRecorder()
                let report = try await processor.processBatch(
                    inputs: inputs, mode: .imageUpscale, options: options, progress: recorder.record
                )
                let lowOutput = scenarioRoot.appendingPathComponent("A/JiGuang Vision Output", isDirectory: true)
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: lowOutput.path)
                guard report.failures.map(\.input) == [inputs[0]], recorder.failures == [inputs[0]],
                      report.failures.first?.message.contains("临时空间不足") == true,
                      report.completions.map(\.input) == [inputs[1]], leftovers.isEmpty,
                      recorder.directories.count == 1,
                      recorder.directories.first?.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "B",
                      engineCalls(root) == (usesAI ? ["single 128"] : []) else {
                    throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))，登记目录 \(recorder.directories.count)，调用 \(engineCalls(root))，残留 \(leftovers)")
                }
            case "oversized-low-space":
                // 3000×2001 at 4× exceeds the 96 MP scheduling limit.
                let inputs = ["A", "B"].map { scenarioRoot.appendingPathComponent("\($0)/large.png") }
                for input in inputs {
                    try FileManager.default.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)
                }
                try writeGradientPNG(inputs[0], width: 3_000, height: 2_001)
                try FileManager.default.copyItem(at: inputs[0], to: inputs[1])
                // 800 MB would fit a 2× inference but not the native 4× plus both 2× outputs.
                let processor = spaceLimitedProcessor { url in
                    url.deletingLastPathComponent().lastPathComponent == "A" ? 800_000_000 : 1_000_000_000_000
                }
                let recorder = FaithfulProgressRecorder()
                let report = try await processor.processBatch(
                    inputs: inputs, mode: .imageUpscale, options: options, progress: recorder.record
                )
                guard report.completions.map(\.input) == [inputs[1]], report.failures.map(\.input) == [inputs[0]],
                      report.failures.first?.message.contains("空间不足") == true,
                      recorder.directories.count == 1, engineCalls(root) == ["single 3000"] else {
                    throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))，调用 \(engineCalls(root))")
                }
            case "fallback-directory":
                let inputs = try makeFolders(["A", "B"], in: scenarioRoot)
                try writeGradientPNG(inputs[0], width: 13, height: 7)
                let recorder = FaithfulProgressRecorder()
                let processor = MediaProcessor(runner: ProcessRunner(), generativeProcessor: GenerativeImageProcessor(),
                                               faithfulInferenceConcurrencyOverride: 1)
                let report = try await processor.processBatch(inputs: inputs, mode: .imageUpscale, options: options) { update in
                    recorder.record(update)
                    // The failed run has removed inference. Occupy its path with a
                    // regular file synchronously before the fallback mkdir.
                    if update.kind == .log, update.detail.contains("合并推理进程异常退出"),
                       let directory = recorder.directories.first {
                        try? Data().write(to: directory.appendingPathComponent("inference"), options: .withoutOverwriting)
                    }
                }
                guard report.failures.map(\.input) == Array(inputs.prefix(2)), recorder.failures == Array(inputs.prefix(2)),
                      report.completions.map(\.input) == Array(inputs.suffix(2)),
                      engineCalls(root) == ["dir 2 13 56", "dir 2 48 56"],
                      recorder.directories.allSatisfy({ !FileManager.default.fileExists(atPath: $0.path) }) else {
                    throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))，调用 \(engineCalls(root))")
                }
            case "engine-crash":
                let folder = scenarioRoot.appendingPathComponent("A", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let good1 = folder.appendingPathComponent("a1.png")
                let poison = folder.appendingPathComponent("a2.png")
                let good3 = folder.appendingPathComponent("a3.png")
                let good4 = folder.appendingPathComponent("a4.png")
                try writeGradientPNG(good1, width: 40, height: 32)
                try writeGradientPNG(poison, width: 13, height: 7)
                try writeGradientPNG(good3, width: 48, height: 32)
                try writeGradientPNG(good4, width: 56, height: 32)
                let first = try await MediaProcessor().processBatch(
                    inputs: [good1, poison, good3], mode: .imageUpscale, options: options, progress: { _ in }
                )
                guard first.completions.map(\.input) == [good1, good3], first.failures.map(\.input) == [poison] else {
                    throw ProcessorError.invalidMedia(
                        "首轮完成 \(first.completions.map(\.input.lastPathComponent))，失败 \(first.failures.map(\.input.lastPathComponent))"
                    )
                }
                try? FileManager.default.removeItem(at: callsLog(root))
                let retry = try await MediaProcessor().processBatch(
                    inputs: [poison, good4], mode: .imageUpscale, options: options, progress: { _ in }
                )
                let mergedPoison = engineCalls(root).contains { $0.hasPrefix("dir ") && $0.split(separator: " ").dropFirst(2).contains("13") }
                guard retry.completions.map(\.input) == [good4], retry.failures.map(\.input) == [poison], !mergedPoison else {
                    throw ProcessorError.invalidMedia(
                        "重试完成 \(retry.completions.map(\.input.lastPathComponent))，失败 \(retry.failures.map(\.input.lastPathComponent))，调用 \(engineCalls(root))"
                    )
                }
            default:
                throw ProcessorError.invalidOptions(scenario)
            }
            return 0
        } catch {
            print(error.localizedDescription)
            return 1
        }
    }

    private static func spaceLimitedProcessor(_ available: @escaping @Sendable (URL) -> Int64) -> MediaProcessor {
        MediaProcessor(runner: ProcessRunner(), generativeProcessor: GenerativeImageProcessor(),
                       faithfulInferenceConcurrencyOverride: nil, availableSpaceOverride: available)
    }

    private static func callsLog(_ root: URL) -> URL {
        root.appendingPathComponent("tools/calls")
    }

    private static func engineCalls(_ root: URL) -> [String] {
        ((try? String(contentsOf: callsLog(root), encoding: .utf8)) ?? "")
            .split(separator: "\n").map(String.init)
    }

    /// Two images per folder so each folder takes the grouped batch path.
    private static func makeFolders(_ names: [String], in root: URL) throws -> [URL] {
        var inputs: [URL] = []
        for name in names {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 1...2 {
                let input = folder.appendingPathComponent("\(name.lowercased())\(index).png")
                try writeGradientPNG(input, width: 40 + 8 * index, height: 32)
                inputs.append(input)
            }
        }
        return inputs
    }
}
