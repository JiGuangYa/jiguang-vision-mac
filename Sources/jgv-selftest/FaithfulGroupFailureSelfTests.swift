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

private final class CompletedFileRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func record(_ update: ProgressUpdate) {
        guard update.kind == .completedFile else { return }
        lock.withLock { values.append(URL(fileURLWithPath: update.detail).standardizedFileURL.path) }
    }

    var outputs: [String] { lock.withLock { values } }
}

/// Regression checks B1, R2, B3 and B4 from the 2026-11-12 core review. All run the
/// real grouped faithful pipeline in a child process against a fake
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
            ("unwritable-folder", "B1 只读输出目录只让该目录组逐文件失败，其他目录组照常完成"),
            ("parallel-checkpoint", "R2 两路并行目录组同时检查点失败时，每个已发布输出都回报给续跑点"),
            ("group-split", "B3 同一输出目录的忠实图片按最多 32 张 / 96 MP 分组推理"),
            ("low-space", "B3 分组推理前预检剩余空间，空间不足时只让该组以可读错误失败"),
            ("engine-crash", "B4 合并推理进程崩溃时逐文件回退，只淘汰坏文件；重试时坏文件单独推理"),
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
        for y in 0..<height {
            for x in 0..<width {
                context.setFillColor(CGColor(srgbRed: Double(x) / Double(width), green: Double(y) / Double(height), blue: 0.4, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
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
            var options = ProcessingOptions(scale: 2)
            options.imageAIStrength = 1
            options.imageOutputFormat = .png
            switch scenario {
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
                let recorder = CompletedFileRecorder()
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
            case "group-split":
                // 33 small images in one explicit output folder: 32 + 1.
                let folder = scenarioRoot.appendingPathComponent("photos", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let inputs = try (1...33).map { index -> URL in
                    let input = folder.appendingPathComponent(String(format: "p%02d.png", index))
                    try writeGradientPNG(input, width: 24, height: 20)
                    return input
                }
                options.outputDirectory = scenarioRoot.appendingPathComponent("out", isDirectory: true)
                try? FileManager.default.removeItem(at: callsLog(root))
                let report = try await MediaProcessor().processBatch(
                    inputs: inputs, mode: .imageUpscale, options: options, progress: { _ in }
                )
                let calls = engineCalls(root)
                let directoryCounts = calls.filter { $0.hasPrefix("dir ") }.compactMap { Int($0.split(separator: " ")[1]) }
                guard report.completions.map(\.input) == inputs, report.failures.isEmpty else {
                    throw ProcessorError.invalidMedia("完成 \(report.completions.count)，失败 \(report.failures.map(\.message))")
                }
                guard directoryCounts.max() == 32, calls.count == 2 else {
                    throw ProcessorError.invalidMedia("引擎调用不符：\(calls.map { $0.prefix(12) })")
                }
            case "low-space":
                let inputs = try makeFolders(["A", "B"], in: scenarioRoot)
                let lowFolder = scenarioRoot.appendingPathComponent("B", isDirectory: true).standardizedFileURL.path
                let processor = MediaProcessor(
                    runner: ProcessRunner(),
                    generativeProcessor: GenerativeImageProcessor(),
                    faithfulInferenceConcurrencyOverride: nil,
                    availableSpaceOverride: { url in
                        url.standardizedFileURL.path.hasPrefix(lowFolder) ? 1_000_000 : 1_000_000_000_000
                    }
                )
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
                try? FileManager.default.removeItem(at: callsLog(root))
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
