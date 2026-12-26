import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runInterpolationSettingsTests(into failures: inout [String]) {
        let legacy = try? JSONDecoder().decode(ProcessingOptions.self, from: Data(#"{"interpolationFactor":4}"#.utf8))
        check(legacy?.interpolationSettings == InterpolationSettings(), "旧设置补帧字段保持 RIFE 默认", into: &failures)
        let settings = InterpolationSettings(engine: .system, target: .fps60)
        check(settings.effectiveTargetFPS(sourceFPS: 24, interpolationFactor: 2) == 60, "24→60 使用准确目标帧率", into: &failures)
        check(abs(settings.effectiveTargetFPS(sourceFPS: 30000.0 / 1001, interpolationFactor: 2) - 60000.0 / 1001) < 1e-9,
              "29.97→59.94 保留 NTSC 分数帧率", into: &failures)
        check(InterpolationTimelinePlan.outputCount(sourceFrameCount: 24, sourceFrameRate: 24, targetFrameRate: 60) == 60,
              "时间计划按 k/目标帧率生成总帧数", into: &failures)
        let first = InterpolationTimelinePlan(sourceFrameCount: 25, sourceFrameRate: 25, targetFrameRate: 60, chunkFirstFrame: 0, chunkFrameCount: 8)
        let second = InterpolationTimelinePlan(sourceFrameCount: 25, sourceFrameRate: 25, targetFrameRate: 60, chunkFirstFrame: 8, chunkFrameCount: 8)
        let final = InterpolationTimelinePlan(sourceFrameCount: 25, sourceFrameRate: 25, targetFrameRate: 60, chunkFirstFrame: 16, chunkFrameCount: nil)
        // Output 19 sits at source position 7.92, so it still belongs to the first run.
        check(first?.outputStart == 0 && first?.outputEnd == 20 && second?.outputStart == 20 && final?.outputEnd == 60,
              "25→60 跨分段时间边界连续", into: &failures)
        check(ProcessingOptions(interpolationSettings: InterpolationSettings(engine: .system, target: .fps60)).interpolationOutputSuffix == "System-60FPS",
              "系统引擎输出文件名不再使用 RIFE", into: &failures)
        check(ProcessingOptions(interpolationSettings: InterpolationSettings(slowMotionFactor: 8)).interpolationOutputSuffix == "SlowMotion-8x",
              "慢动作输出文件名包含倍率", into: &failures)
        check(InterpolationSettings(slowMotionFactor: 3).validationIssue(for: .videoInterpolate) != nil,
              "拒绝未支持的慢动作倍率", into: &failures)
        check(InterpolationSettings(target: .fps60).validationIssue(for: .imageUpscale) == nil,
              "图片与视频超分忽略已保存的目标帧率设置", into: &failures)
        check(InterpolationSettings(engine: .rife, slowMotionFactor: 8).validationIssue(for: .videoInterpolate) != nil,
              "RIFE 拒绝不可行的 8x 慢动作", into: &failures)
        check(InterpolationSettings(target: .fps60).supportsRIFETarget(sourceFPS: 30, interpolationFactor: 2)
                && !InterpolationSettings(target: .fps60).supportsRIFETarget(sourceFPS: 24, interpolationFactor: 2),
              "RIFE 仅接受来源到目标的精确 2x/4x 比例", into: &failures)
        let noUpscaleTools = ToolchainStatus(
            ffmpeg: URL(fileURLWithPath: "/tmp/ffmpeg"),
            ffprobe: URL(fileURLWithPath: "/tmp/ffprobe"),
            realESRGAN: nil,
            realESRGANModels: nil,
            rife: URL(fileURLWithPath: "/tmp/rife"),
            rifeModel: URL(fileURLWithPath: "/tmp/rife-model")
        )
        check(!noUpscaleTools.isReady(for: .videoEnhance, options: ProcessingOptions()),
              "超分并补帧始终要求 Real-ESRGAN 工具链", into: &failures)
        var joined = true
        for (source, target) in [(24.0, 60.0), (25, 60), (25, 120), (30, 60), (24_000.0 / 1001, 60_000.0 / 1001), (29.876_543_21, 59.753_086_42)] {
            for chunk in [1, 7, 8, 13] {
                // Runs hand over at every chunk's last frame, as the pipeline does.
                var nextOutput = 0
                var start = 0
                while start < 100 {
                    let end = start + chunk >= 100 ? 100 : start + chunk
                    let run = InterpolationTimelinePlan(sourceFrameCount: 100, sourceFrameRate: source, targetFrameRate: target,
                                                        chunkFirstFrame: start, chunkFrameCount: end - start)
                    guard let run, run.outputStart == nextOutput else { joined = false; break }
                    for output in run.outputStart..<run.outputEnd {
                        let left = run.sourcePosition(forOutputIndex: output).left
                        if left < start || left >= end { joined = false }
                    }
                    nextOutput = run.outputEnd
                    start = end
                }
                if nextOutput != Int((100 * target / source).rounded()) { joined = false }
            }
        }
        check(joined, "任意分段的补帧输出首尾相接，且只用到本段源帧", into: &failures)
        let rationalPlan = InterpolationTimelinePlan(sourceFrameCount: 240, sourceFrameRate: 24000.0 / 1001, targetFrameRate: 60000.0 / 1001)
        let position = rationalPlan?.sourcePosition(forOutputIndex: 5)
        check(position?.left == 2 && position?.phaseNumerator == 0,
              "NTSC 锚点使用有理数精确复制源帧", into: &failures)
    }
}
