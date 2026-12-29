import CryptoKit
import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoGeometryTests(into failures: inout [String]) {
        do {
            let p = MediaProbe(width: 576, height: 720, fps: 24, duration: 12, frameCount: 288, audioStreamCount: 1,
                videoStartTime: 2, containerStartTime: 1.5, audioStreamDurations: [11.9], audioStreamStartTimes: [1.5],
                source: .init(orientation: .clockwiseMirrored, pixelAspectWidth: 15, pixelAspectHeight: 16))
            let keep = try VideoGeometryPlan(probe: p, geometry: .init(crop: .aspect(width: 3, height: 4)))
            check(keep.width == 576 && keep.height == 720 && keep.displayAspect == 0.75
                  && keep.orientationFilters == ["transpose=clock_flip"],
                  "采用来源镜像方向并按倒置像素比计算显示比例", into: &failures)
            let manual = VideoGeometry(crop: .margins(.init(top: 5, right: 2, bottom: 0, left: 1)),
                                       rotation: .original, flipHorizontal: true, flipVertical: true)
            let plan = try VideoGeometryPlan(probe: p, geometry: manual)
            let actual = p.applying(plan)
            check(actual.width == 716 && actual.height == 570 && actual.source.orientation == .upright
                  && actual.source.pixelAspectWidth == 16 && actual.source.pixelAspectHeight == 15
                  && plan.margins == .init(top: 5, right: 3, bottom: 1, left: 1)
                  && actual.videoStartTime == 2 && actual.containerStartTime == 1.5 && actual.audioStreamDurations == [11.9],
                  "覆写恢复原像素轴，保留奇数起点、向内取偶且不改变音画时间", into: &failures)
            let aspect = try VideoGeometryPlan(probe: p, geometry: .init(crop: .aspect(width: 16, height: 9), rotation: .original))
            check(aspect.width == 720 && aspect.height == 432 && aspect.margins.top == 72,
                  "720×576 非方形像素按显示比例裁成 16 比 9", into: &failures)
            guard let chunk = MediaProcessor.videoChunkFrameRange(index: 1, chunkCount: 3, framesPerChunk: 24)
            else { throw ProcessorError.noFrames }
            let source = URL(fileURLWithPath: "/tmp/geometry.mov")
            let handling = VideoInputHandling(geometry: manual)
            let decoded = MediaProcessor.rawExtractionArguments(input: source, chunk: chunk, probe: p, fieldOrder: .topFirst,
                handling: handling, coreML: true, geometry: plan)
            let png = MediaProcessor.videoChunkExtractionArguments(input: source, chunk: chunk, probe: p, fieldOrder: .topFirst,
                handling: handling, outputDirectory: source, geometry: plan)
            let filters = "format=rgb24,hflip,vflip,crop=716:570:1:5:exact=1,setsar=16/15"
            check([decoded, png].allSatisfy { args in
                args.contains("-noautorotate") && args.contains { $0.contains(filters) && !$0.contains("transpose")
                    && $0.hasPrefix("bwdif=") }
            }, "图片序列与流式共同遵守去隔行、方向、精确裁切顺序", into: &failures)
            var options = ProcessingOptions(scale: 2, model: .anime, videoInputHandling: handling)
            let stream = try VideoCoreMLStream(probe: actual, model: source, options: options, interpolates: false)
            check(stream.inputBytes == 716 * 570 * 4, "直连按实际裁切后的 RGBA 画面读取", into: &failures)
            let legacy = try JSONDecoder().decode(VideoInputHandling.self, from: Data(#"{"hdr":"stop"}"#.utf8))
            let persisted = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options))
            check(legacy.geometry == .init() && persisted.videoInputHandling.geometry == manual,
                  "旧视频预设默认关闭，新处理选项可完整往返", into: &failures)
            for seconds in VideoSamplePlan.durations {
                let trial = try VideoSamplePlan(probe: p, cursor: 11, seconds: seconds, mode: .videoUpscale, options: options, geometry: plan)
                check(trial.geometry == plan && trial.sourceStart == 12 - Double(seconds)
                      && trial.sourceDuration == Double(seconds) && trial.originalProbe == p,
                      "\(seconds) 秒试做复用画面几何并保留片尾时间网格", into: &failures)
            }
            let pair = VideoMargins(top: 12, right: 16, bottom: 12, left: 16)
            let subtitle = VideoMargins(top: 12, right: 16, bottom: 0, left: 16)
            let chosen = VideoBorderDetection.consensus([pair, pair, subtitle, pair, pair], width: 160, height: 100)
            let unstable = VideoBorderDetection.consensus([pair, pair, .init(), pair, .init()], width: 160, height: 100)
            let dark = "lavfi.cropdetect.x1=5\nlavfi.cropdetect.x2=150\nlavfi.cropdetect.y1=5\nlavfi.cropdetect.y2=90\nlavfi.signalstats.YHIGH=17"
            check(chosen == pair && unstable == nil && VideoBorderDetection.sample(dark, width: 160, height: 100) == nil,
                  "黑边投票剔除暗场，容忍一次字幕干扰并放弃不稳定画幅", into: &failures)
            let invalid: [[String]] = [["--crop", "0:-1:0:0"], ["--crop", "0:2:3"], ["--crop-aspect", "inf:1"],
                ["--rotate", "nan"], ["--rotate", "auto", "--flip-horizontal"], ["--flip-vertical", "--rotate", "auto"],
                ["--crop-aspect", "0:1"], ["--crop", "auto", "--crop-aspect", "3:2"], ["--rotate", "0", "--rotate", "90"]]
            func parsed(_ list: [String]) throws -> VideoGeometry {
                var parser = VideoGeometryArguments(), index = 0
                while index < list.count {
                    guard try parser.consume(list, index: &index) else { throw ProcessorError.invalidOptions("未知参数") }
                }
                return parser.value
            }
            check(invalid.allSatisfy { (try? parsed($0)) == nil } &&
                  (try? VideoGeometryPlan(probe: p, geometry: .init(crop: .margins(.init(top: .max))))) == nil &&
                  (try? VideoGeometryPlan(probe: p, geometry: .init(crop: .margins(.init(top: 719))))) == nil,
                  "拒绝越界、空区域、负数、非有限数、重复和互斥几何选项", into: &failures)
            let json = NDJSONArguments(["enhance", "a.mp4", "--flip-horizontal", "--json", "--rotate", "90", "--resume"])
            check(json.enabled && json.keepsSegments && json.arguments == ["enhance", "a.mp4", "--flip-horizontal", "--rotate", "90", "--resume"],
                  "翻转开关不吞掉 --json 或 --resume", into: &failures)
            options.videoInputHandling.geometry = .init()
            try geometryIdentities(p, options: options, into: &failures)
        } catch {
            check(false, "视频画面几何自检失败 \(error.localizedDescription)", into: &failures)
        }
    }

    private static func geometryIdentities(_ probe: MediaProbe, options original: ProcessingOptions,
                                           into failures: inout [String]) throws {
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-identity-\(UUID()).mov")
        try Data("signature".utf8).write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        var options = original
        options.setVideoRanges([.init(start: 0, end: 1), .init(start: 1, end: 2)], for: input)
        struct OldIdentity: Encodable {
            let source: VideoSegmentTaskSignature.FileFingerprint
            let mode: TaskMode
            let model: String
            let recipe: ProcessingOptions
        }
        let old = try OldIdentity(source: VideoSegmentTaskSignature.fingerprint(of: input), mode: .videoUpscale,
                                  model: options.model.rawValue, recipe: options.scopedToQueueInputs([input]))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let expected = try SHA256.hash(data: encoder.encode(old)).map { String(format: "%02x", $0) }.joined()
        func ledger(_ geometry: VideoGeometryIdentity?) throws -> String {
            try VideoRangePublication.identity(input: input, mode: .videoUpscale, options: options, geometry: geometry)
        }
        let current = try ledger(nil)
        check(current == expected, "关闭画面几何时多区间发布身份与旧版完全相同", into: &failures)
        let auto = VideoGeometry(crop: .automatic)
        options.videoInputHandling.geometry = auto
        let a = try VideoGeometryPlan(probe: probe, geometry: auto, detected: .init(top: 8, bottom: 12))
        let b = try VideoGeometryPlan(probe: probe, geometry: auto, detected: .init(top: 12, bottom: 8))
        let tools = ToolchainStatus(ffmpeg: nil, ffprobe: nil, realESRGAN: nil, realESRGANModels: nil, rife: nil, rifeModel: nil)
        func signature(_ plan: VideoGeometryPlan) throws -> VideoSegmentTaskSignature {
            try VideoSegmentTaskSignature.make(input: input, mode: .videoUpscale, options: options,
                plan: (10, 3, 24), tools: tools, geometry: plan.identity)
        }
        let differentLedger = try ledger(a.identity) != ledger(b.identity)
        let differentSignature = try signature(a) != signature(b)
        check(a.height == b.height && differentLedger && differentSignature && (try? ledger(nil)) == nil,
              "同尺寸自动裁切偏移变化时，发布凭证和续做分段都不可混用", into: &failures)
    }
}
