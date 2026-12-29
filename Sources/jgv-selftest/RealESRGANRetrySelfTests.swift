import Foundation
import JiGuangVisionCore

private final class RetryProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [ProgressUpdate] = []

    func append(_ update: ProgressUpdate) {
        lock.lock()
        updates.append(update)
        lock.unlock()
    }

    var logs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return updates.filter { $0.kind == .log }.map(\.detail).filter { $0.hasPrefix("显存不足，") }
    }
}

extension SelfTest {
    static func runRealESRGANRetryTests(into failures: inout [String]) async {
        let gib: UInt64 = 1_024 * 1_024 * 1_024
        func tiles(_ memory: UInt64, model: UpscaleModel = .general, scale: Int = 4,
                   requested: Int = 0, longestEdge: Int? = nil) -> [Int] {
            let profile = EnginePerformanceProfile(physicalMemory: memory * gib, activeProcessorCount: 10)
            return profile.realESRGANTileSizes(requested: requested, model: ProcessingOptions(model: model).currentModel,
                                               inferenceScale: scale, longestEdge: longestEdge)
        }
        check(tiles(8) == [128, 64, 32] && tiles(4, model: .anime) == [128, 64, 32],
              "不超过 8 GiB 自动从 128 开始", into: &failures)
        check(tiles(16) == [512, 256, 128, 64, 32] && tiles(32, model: .fidelity) == tiles(16),
              "大内存自动从 512 开始并保留逐级回退", into: &failures)
        check(tiles(12, model: .photoFast, scale: 2).first == 256 && tiles(12, model: .photoFast).first == 512
              && tiles(16, model: .photoFast, scale: 2).first == 512, "按照 x2plus 与 x4v3 实际网络调节分块", into: &failures)
        check(tiles(16, longestEdge: 256) == [256, 128, 64, 32] && tiles(16, longestEdge: 23) == [32]
              && tiles(16, model: .anime, longestEdge: 257).first == 512, "小图自动选择能容纳整图的最小分块", into: &failures)
        check(tiles(8, requested: 384) == [384] && tiles(32, requested: 96) == [96],
              "手动分块不受内存限制或自动重试影响", into: &failures)
        for marker in ["vkAllocateMemory failed", "OUT OF MEMORY", "outofmem", "cannot allocate memory",
                       "memory allocation failed", "out_of_device_memory", "out_of_host_memory"] {
            check(MediaProcessor.isRealESRGANMemoryFailure(marker), "识别显存错误 \(marker)", into: &failures)
        }
        check(!MediaProcessor.isRealESRGANMemoryFailure("vkCreateInstance failed"), "普通 Vulkan 错误不重试", into: &failures)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-tile-retry-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            for scenario in ["single", "group", "ordinary", "manual", "exhausted", "zero-status", "cancel", "low-memory"] {
                let directory = root.appendingPathComponent(scenario)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let engine = directory.appendingPathComponent("engine")
                let script = #"""
                #!/bin/zsh
                set -eu
                work="${0:A:h}"
                tile=0
                output=""
                while (( $# > 0 )); do
                  case "$1" in
                    -t) tile="$2"; shift 2 ;;
                    -o) output="$2"; shift 2 ;;
                    *) shift ;;
                  esac
                done
                echo "$tile" >> "$work/attempts"
                scenario="${work:t}"
                if [[ -d "$output" ]]; then
                  [[ ! -e "$output/partial.png" ]] || { echo 'stale partial'; exit 9; }
                  echo partial > "$output/partial.png"
                else
                  [[ ! -e "$output" ]] || { echo 'stale partial'; exit 9; }
                  echo partial > "$output"
                fi
                if [[ "$scenario" == ordinary ]]; then echo 'invalid input'; exit 3; fi
                if [[ "$tile" -ge 128 || "$scenario" == exhausted ]]; then
                  echo 'input -> partial.png done'
                  echo 'vkAllocateMemory failed'
                  if [[ "$scenario" == zero-status ]]; then exit 0; fi
                  exit 1
                fi
                if [[ -d "$output" ]]; then
                  rm "$output/partial.png"
                  echo complete > "$output/first.png"
                  echo complete > "$output/second.png"
                else
                  echo complete > "$output"
                fi
                echo 'input -> output done'
                """#
                try Data(script.utf8).write(to: engine)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
                let output = directory.appendingPathComponent("output")
                let isGroup = scenario == "group"
                if isGroup { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }
                let processor = MediaProcessor()
                let recorded = RetryProgress()
                var caught: (any Error)?
                do {
                    try await processor.runRealESRGAN(executable: engine, input: directory, output: output,
                        outputIsDirectory: isGroup, models: directory,
                        options: ProcessingOptions(scale: 2, model: .photoFast, tileSize: scenario == "manual" ? 128 : 0),
                        inferenceScale: 2, start: 0.1, end: 0.8, stage: "假引擎自检", expectedItemCount: isGroup ? 2 : 1,
                        physicalMemory: (scenario == "low-memory" ? 8 : 16) * gib,
                        progress: { update in
                            recorded.append(update)
                            if scenario == "cancel", update.detail.hasPrefix("显存不足，") { processor.cancel() }
                        })
                } catch { caught = error }
                let attempts = try String(contentsOf: directory.appendingPathComponent("attempts"), encoding: .utf8)
                    .split(separator: "\n").compactMap { Int($0) }
                let expected: [Int]
                switch scenario {
                case "ordinary", "cancel": expected = [512]
                case "manual": expected = [128]
                case "exhausted": expected = [512, 256, 128, 64, 32]
                case "low-memory": expected = [128, 64]
                default: expected = [512, 256, 128, 64]
                }
                check(attempts == expected, "\(scenario) 分块尝试顺序 \(expected)", into: &failures)
                let shouldFail = ["ordinary", "manual", "exhausted", "cancel"].contains(scenario)
                check((caught != nil) == shouldFail, "\(scenario) 成败符合预期", into: &failures)
                if shouldFail {
                    check(!FileManager.default.fileExists(atPath: output.path), "\(scenario) 失败清理半成品", into: &failures)
                } else if isGroup {
                    let files = try FileManager.default.contentsOfDirectory(atPath: output.path).sorted()
                    check(files == ["first.png", "second.png"], "整组重跑无上次部分输出或重复文件", into: &failures)
                } else {
                    let result = try String(contentsOf: output, encoding: .utf8)
                    check(result == "complete\n", "\(scenario) 成功仅留下完整输出", into: &failures)
                }
                if scenario == "single" {
                    check(recorded.logs == ["显存不足，分块由 512 改为 256 重试", "显存不足，分块由 256 改为 128 重试",
                                            "显存不足，分块由 128 改为 64 重试"],
                          "每次重试发送 log 进度", into: &failures)
                }
                if scenario == "ordinary" || scenario == "manual" {
                    check(recorded.logs.isEmpty, "\(scenario) 不发布重试消息", into: &failures)
                }
                if scenario == "cancel" {
                    if let error = caught as? ProcessorError, case .cancelled = error {
                        check(true, "重试前响应取消", into: &failures)
                    } else { check(false, "重试前响应取消", into: &failures) }
                }
            }
        } catch { failures.append("显存重试自检：\(error.localizedDescription)") }
    }
}
