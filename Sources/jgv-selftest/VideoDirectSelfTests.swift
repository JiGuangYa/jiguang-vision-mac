import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

@MainActor
func runVideoDirectTests(into failures: inout [String]) {
    func color(_ primaries: String?, _ transfer: String?, matrix: String? = "bt2020nc", range: String = "tv", bits: Int = 10) -> VideoColorTraits {
        VideoColorTraits(pixelFormat: bits > 8 ? "yuv420p10le" : "yuv420p", bitDepth: bits, matrix: matrix, primaries: primaries, transfer: transfer, range: range, width: 1920, height: 1080)
    }
    let hlg = color("bt2020", "arib-std-b67"), plain = color("bt709", "bt709", matrix: "bt709", bits: 8), sd = color("smpte170m", "smpte170m", matrix: "smpte170m", bits: 8)
    let keep = VideoInputHandling(hdr: .keep)
    SelfTest.check(keep.keepsColor(of: hlg) && keep.keepsColor(of: color("smpte432", "bt709", matrix: "bt709")) && !keep.keepsColor(of: plain) && !keep.keepsColor(of: sd) && !VideoInputHandling().keepsColor(of: hlg),
                   "只有 HDR 和广色域视频受“保留 HDR”影响", into: &failures)

    var options = ProcessingOptions()
    options.interpolationSettings.engine = .system
    func reason(mode: TaskMode = .videoInterpolate, _ color: VideoColorTraits, _ change: (inout ProcessingOptions) -> Void = { _ in }) -> String? {
        var changed = options
        change(&changed)
        return keep.keepRejection(of: color, mode: mode, options: changed)
    }
    SelfTest.check(reason(hlg) == nil && reason(hlg) { $0.videoCodec = .prores422 } == nil, "系统补帧可以保留 HDR", into: &failures)
    SelfTest.check(reason(mode: .videoUpscale, hlg)?.contains("HDR") == true && reason(hlg) { $0.interpolationSettings.engine = .rife }?.contains("系统") == true
        && reason(hlg) { $0.videoCodec = .h264 }?.contains("hevc10") == true && reason(hlg) { $0.interpolationSettings.deduplicateAnimationFrames = true }?.contains("重复") == true,
                   "不能保留 HDR 时说明怎么改", into: &failures)
    SelfTest.check(reason(mode: .videoUpscale, plain) == nil && reason(plain) { $0.videoCodec = .h264 } == nil, "普通视频不会因为“保留 HDR”被拒绝", into: &failures)

    let finished = VideoSourceTraits(color: hlg, codecName: "hevc", codecTag: "[0][0][0][0]", profile: "Main 10")
    SelfTest.check(MediaProcessor.videoCodecIssue(source: finished, expected: .hevc10, container: .mkv, keptColor: hlg) == nil
        && MediaProcessor.videoCodecIssue(source: finished, expected: .hevc10, container: .mp4, keptColor: hlg) != nil,
                   "HEVC 10 位只在 MP4 和 MOV 里要求 hvc1", into: &failures)
    var tagged = finished
    tagged.codecTag = "hvc1"
    SelfTest.check(MediaProcessor.videoCodecIssue(source: tagged, expected: .hevc10, container: .mp4, keptColor: color("bt2020", "smpte2084")) != nil
        && MediaProcessor.videoCodecIssue(source: tagged, expected: .hevc10, container: .mp4) != nil, "HDR 标记不符时验收失败", into: &failures)

    tagged.color = color("bt2020", "bt709")
    SelfTest.check(MediaProcessor.videoCodecIssue(source: tagged, expected: .hevc10, container: .mp4, keptColor: color("bt2020", "bt2020-10")) == nil
        && MediaProcessor.videoCodecIssue(source: tagged, expected: .hevc10, container: .mp4, keptColor: hlg) != nil, "BT.2020 与 BT.709 的 SDR 曲线视为相同", into: &failures)

    let master: [String: Any] = [
        "red_x": "34000/50000", "red_y": "16000/50000", "green_x": "13250/50000", "green_y": "34500/50000", "blue_x": "7500/50000", "blue_y": "3000/50000",
        "white_point_x": "15635/50000", "white_point_y": "16450/50000", "min_luminance": "50/10000", "max_luminance": "10000000/10000",
    ]
    let light: [String: Any] = ["max_content": 1000, "max_average": 400]
    let display = "master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50)"
    SelfTest.check(MediaProcessor.hdr10Parameters(sideData: [master, light]) == display + ":max-cll=1000,400" && MediaProcessor.hdr10Parameters(sideData: [light]) == "max-cll=1000,400"
        && MediaProcessor.hdr10Parameters(sideData: [master]) == display && MediaProcessor.hdr10Parameters(sideData: [["max_content": 0, "max_average": 0]]) == nil,
                   "HDR10 母带信息换算", into: &failures)

    // The same picture must be judged alike whichever way it goes.
    let width = 640, height = 360
    func signatures(_ value: (Int, Int, Int) -> Int) -> (memory: InterpolationSceneSignature, file: InterpolationSceneSignature)? {
        var deep = [UInt16](repeating: 65_535, count: width * height * 4), bytes = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height { for x in 0..<width { for channel in 0..<3 {
            let level = min(255, max(0, value(x, y, channel)))
            deep[(y * width + x) * 4 + channel] = UInt16(level * 257)
            bytes[(y * width + x) * 4 + channel] = UInt8(level)
        } } }
        let memory = deep.withUnsafeBufferPointer { DirectInterpolationPipeline.sceneSignature(of: $0, width: width, height: height, curve: DirectInterpolationPipeline.sceneCurve(for: .sdr)) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-selftest-scene-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination), let file = try? MediaProcessor.interpolationSceneSignature(at: url) else { return nil }
        return (memory, file)
    }
    let slope = signatures { x, y, channel in (x * (channel + 1) / 4 + y / 2) % 256 }, dots = signatures { x, y, _ in (x / 3 + y / 3) % 2 == 0 ? 230 : 40 }, dark = signatures { _, _, channel in 12 + channel }
    if let slope, let dots, let dark {
        func distance(_ pair: (memory: InterpolationSceneSignature, file: InterpolationSceneSignature)) -> Double { zip(pair.memory.rgb, pair.file.rgb).reduce(0) { $0 + abs($1.0 - $1.1) } / Double(pair.file.rgb.count) }
        SelfTest.check(max(distance(slope), distance(dots), distance(dark)) < 0.05, "内存与文件两条路的切镜样本一致", into: &failures)
        SelfTest.check(MediaProcessor.isInterpolationSceneCut(dark.memory, dots.memory) == MediaProcessor.isInterpolationSceneCut(dark.file, dots.file)
            && MediaProcessor.isInterpolationSceneCut(slope.memory, dark.memory) == MediaProcessor.isInterpolationSceneCut(slope.file, dark.file), "两条路对切镜的判断一致", into: &failures)
    } else {
        SelfTest.check(false, "切镜样本图片可以生成", into: &failures)
    }
    let pq = DirectInterpolationPipeline.sceneCurve(for: .pq)
    SelfTest.check(pq.count == 1024 && pq[0] < 0.01 && pq[594] > 0.95 && pq[1023] == 1 && zip(pq, pq.dropFirst()).allSatisfy { $0 <= $1 }, "PQ 画面按参考白换算后判断切镜", into: &failures)
}
