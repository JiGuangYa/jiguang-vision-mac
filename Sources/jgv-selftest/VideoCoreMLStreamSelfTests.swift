import Foundation
import JiGuangVisionCore
import os

extension SelfTest {
    static func runVideoCoreMLStreamTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-stream-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let processor = MediaProcessor(runner: ProcessRunner(), generativeProcessor: GenerativeImageProcessor(),
                faithfulInferenceConcurrencyOverride: nil, availableSpaceOverride: { _ in 1_000_000 })
            let probe = MediaProbe(width: 1920, height: 1080, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 0)
            var options = ProcessingOptions(scale: 2, model: .photoFast, outputDirectory: root)
            options.interpolationSettings.engine = .system
            let plan = try processor.makeChunkPlan(probe: probe, mode: .videoUpscale, options: options,
                                                   outputDirectory: root, streaming: true)
            check(plan.framesPerChunk == 8 && plan.chunkCount == 6, "直连保留旧分段边界，不为整段图片预留空间", into: &failures)
            do {
                _ = try processor.makeChunkPlan(probe: probe, mode: .videoUpscale, options: options, outputDirectory: root)
                check(false, "图片分段仍执行空间保护", into: &failures)
            } catch ProcessorError.insufficientSpace { }
            check(DirectInterpolationPipeline.destinationBatchLimit(width: 3840, height: 2160) == 2 &&
                  DirectInterpolationPipeline.destinationBatchLimit(width: 7680, height: 4320) == 1,
                  "高倍率系统补帧限制同时生成的 4K 和 8K 画面数", into: &failures)
            check(VideoCoreMLStream.canAllocate(width: 4096, height: 2160, scale: 4) &&
                  !VideoCoreMLStream.canAllocate(width: 16384, height: 8192, scale: 2) &&
                  !VideoCoreMLStream.canAllocate(width: Int.max, height: 1, scale: 4) &&
                  !VideoCoreMLStream.canAllocate(width: 0, height: 0, scale: 2),
                  "在申请画布前拦截异常视频尺寸，保留 4K 原生 4 倍推理", into: &failures)
            let updates = OSAllocatedUnfairLock(initialState: [Double]())
            let relay = OSAllocatedUnfairLock(initialState: VideoStreamProgress?.none)
            let combined = VideoStreamProgress(stage: "并发进度", start: 0, span: 1) { update in
                updates.withLock { $0.append(update.fraction) }
                let reentrant = relay.withLock { value in
                    defer { value = nil }
                    return value
                }
                reentrant?.generated(1, total: 1, upscales: true)
            }
            relay.withLock { $0 = combined }
            combined.inferred(1, total: 1, interpolates: true)
            combined.inferred(0, total: 1, interpolates: true)
            let fractions = updates.withLock { $0 }
            check(fractions.count == 2 && fractions[0] < fractions[1] && abs(fractions[1] - 0.89) < 0.0001,
                  "系统补帧与超分进度允许回调重入，重试不倒退", into: &failures)
            let input = root.appendingPathComponent("source.mp4")
            let anamorphic = VideoSourceTraits(pixelAspectWidth: 1000, pixelAspectHeight: 1001)
            check(MediaProcessor.videoEncodeFilter(resize: nil, source: anamorphic).contains("setsar=1000/1001:max=65535"),
                  "保留分母超过 100 的视频像素比例", into: &failures)
            let chunk = MediaProcessor.videoChunkFrameRange(index: 1, chunkCount: 3, framesPerChunk: 8)!
            let handling = VideoInputHandling(denoise: .light, deblock: true, deband: true)
            let shared = MediaProcessor.videoExtractionSource(input: input, chunk: chunk, probe: probe, fieldOrder: nil,
                                                              handling: handling, allowHardwareDecoding: false)
            let args = MediaProcessor.rawExtractionArguments(input: input, chunk: chunk, probe: probe, fieldOrder: nil,
                                                             handling: handling, allowHardwareDecoding: false, coreML: true)
            check(!shared.filters.isEmpty && args.contains((shared.filters + ["format=rgb24", "format=rgba"]).joined(separator: ","))
                  && args.suffix(3) == ["-f", "rawvideo", "pipe:1"] && !args.contains("-compression_level"),
                  "直连共用分段、降噪、去块、去色带和色彩滤镜，最后才转换为 RGBA", into: &failures)

            let tools = ToolLocator.discover()
            guard let model = tools.coreMLModelURL(for: options, inferenceScale: 2), let ffmpeg = tools.ffmpeg, tools.ffprobe != nil else {
                print("跳过 Core ML 视频实测：缺少 SPAN 模型或媒体工具")
                return
            }
            func route(_ mode: TaskMode, _ color: VideoColorTraits = .standard, disabled: Bool = false) -> VideoFrameRoute {
                VideoFrameRoute.choose(mode: mode, options: options, tools: tools, color: color, disableStreaming: disabled)
            }
            let alpha = VideoColorTraits(pixelFormat: "yuva444p", bitDepth: 8, matrix: nil, primaries: nil,
                                         transfer: nil, range: "pc", width: 160, height: 96)
            check(route(.videoUpscale) == .coreML(model) && route(.videoEnhance) == .coreML(model)
                  && route(.videoUpscale, alpha) == .coreML(model) && route(.videoEnhance, alpha) != .coreML(model)
                  && route(.videoUpscale, disabled: true) != .coreML(model),
                  "单超分与系统补帧默认直连，透明补帧和关闭直连时保留图片路径", into: &failures)
            options.interpolationSettings.deduplicateAnimationFrames = true
            check(route(.videoEnhance) != .coreML(model), "动画去重保留可回看关键帧", into: &failures)
            options.interpolationSettings = InterpolationSettings(engine: .rife, target: .factor)
            check(route(.videoEnhance) != .coreML(model), "RIFE 继续使用图片序列", into: &failures)
            guard ProcessInfo.processInfo.environment["JGV_DISABLE_COREML_VIDEO_STREAM"] != "1" else { return }

            _ = try await ProcessRunner().run(executable: ffmpeg, arguments: [
                "-nostdin", "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=160x96:r=24:d=0.5",
                "-c:v", "mpeg4", "-pix_fmt", "yuv420p", input.path
            ])
            let pictures = try VideoSegmentTaskSignature.make(input: input, mode: .videoUpscale, options: options,
                plan: (8, 2, 12), tools: tools)
            let stream = try VideoSegmentTaskSignature.make(input: input, mode: .videoUpscale, options: options,
                plan: (8, 2, 12), tools: tools, streamsCoreML: true)
            let v2 = try JSONEncoder().encode(pictures)
            let decoded = try JSONDecoder().decode(VideoSegmentTaskSignature.self, from: v2)
            check(!String(decoding: v2, as: UTF8.self).contains("coreMLStreamVersion")
                  && decoded == pictures && decoded != stream && stream.coreMLStreamVersion == 1,
                  "旧图片检查点可解码，切换 Core ML 直连不会混用分段", into: &failures)
            let job = root.appendingPathComponent("checkpoint", isDirectory: true)
            try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
            let prefix = VideoSegmentCheckpointRecord(index: 0, relativePath: "segments/segment_00000.mp4",
                                                       frameCount: 8, byteCount: 8, sourceFrameCount: 8)
            let corrupt = VideoSegmentCheckpointRecord(index: 1, relativePath: "../source.mp4", frameCount: 4,
                byteCount: 4, sourceFrameCount: Int.max, contextRelativePath: "../source.mp4")
            var saved = VideoSegmentCheckpoint(signature: stream, records: [prefix, corrupt])
            try VideoSegmentCheckpointStore.removeRecordsAndFiles(after: 1, in: job, checkpoint: &saved)
            check(FileManager.default.fileExists(atPath: input.path) && saved.records == [prefix],
                  "修复损坏的分段记录只清理任务目录内的对应文件", into: &failures)
            try FileManager.default.removeItem(at: job)
            // With a 1 MB test volume the real pipeline must stream two chunks.
            // Pause from a tile callback, resume independently, and verify
            // calibration is emitted once for each successful chunk.
            let samples = OSAllocatedUnfairLock(initialState: [AIUpscaleCostSample]())
            let paused = OSAllocatedUnfairLock(initialState: false)
            let leaked = OSAllocatedUnfairLock(initialState: false)
            let advanced = OSAllocatedUnfairLock(initialState: false)
            let outputs = try await processor.process(inputs: [input], mode: .videoUpscale, options: options) { update in
                if let sample = update.aiCostSample { samples.withLock { $0.append(sample) } }
                if processor.isPaused && update.detail.contains("Core ML · 已处理") { advanced.withLock { $0 = true } }
                if update.detail.contains("Core ML · 已处理"), paused.withLock({ flag in
                    defer { flag = true }
                    return !flag
                }) {
                    _ = processor.pause()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) {
                        let entries = (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? []
                        leaked.withLock { $0 = !processor.isPaused || entries.contains(where: { $0.hasSuffix(".png") }) }
                        processor.resume()
                    }
                }
            }
            guard let output = outputs.first else { throw ProcessorError.noFrames }
            let result = try await processor.probe(output)
            let measurement = samples.withLock { $0 }
            check(paused.withLock { $0 } && !leaked.withLock { $0 } && !advanced.withLock { $0 } && result.frameCount == 12 &&
                  result.width == 320 && result.height == 192 && result.fps == 24, "真实直连暂停、恢复、无 PNG 和分段帧数", into: &failures)
            check(measurement.count == 2 && measurement.allSatisfy {
                $0.key == AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: false)
                    && $0.secondsPerInputMegapixel > 0 && $0.secondsPerInputMegapixel.isFinite
            }, "每段成功后按 Core ML 原生倍率和真实推理耗时校准", into: &failures)
            let cancelled = MediaProcessor()
            let stoppedAt = OSAllocatedUnfairLock(initialState: Date?.none)
            do {
                _ = try await cancelled.process(inputs: [input], mode: .videoUpscale, options: options) { update in
                    guard update.detail.contains("Core ML · 已处理"), !cancelled.isPaused else { return }
                    cancelled.pause()
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                        stoppedAt.withLock { $0 = Date() }
                        cancelled.cancel()
                    }
                }
                check(false, "已暂停的视频直连仍可取消", into: &failures)
            } catch ProcessorError.cancelled {
                let latency = stoppedAt.withLock { $0.map { -$0.timeIntervalSinceNow } ?? .infinity }
                let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
                check(latency <= 1 && !entries.contains { $0.hasPrefix(".jgv-") },
                      "暂停时直接取消在一秒内回收视频工作目录", into: &failures)
            }
        } catch {
            failures.append("Core ML 视频直连自检：\(error.localizedDescription)")
        }
    }
}
