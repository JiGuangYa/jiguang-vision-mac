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

/// Regression checks B1 and R2 from the 2026-11-12 core review. Both run the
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
        let script = #"""
        #!/bin/zsh
        set -eu
        tool="${0:A:h}/ffmpeg"
        input=""; output=""; scale=4
        while (( $# )); do
          case "$1" in
            -i) input="$2"; shift 2 ;;
            -o) output="$2"; shift 2 ;;
            -s) scale="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [[ -d "$input" ]]; then
          for file in "$input"/*; do
            "$tool" -v error -y -i "$file" -vf "scale=iw*${scale}:ih*${scale}:flags=lanczos" "$output/${file:t:r}.png"
            echo "$file -> $output/${file:t:r}.png done"
          done
        else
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
            default:
                throw ProcessorError.invalidOptions(scenario)
            }
            return 0
        } catch {
            print(error.localizedDescription)
            return 1
        }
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
