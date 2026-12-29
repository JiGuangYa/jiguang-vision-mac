import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runImageEstimateTests(into failures: inout [String]) {
        let photo = ImageWorkload(width: 6048, height: 4032)
        let mp = 6048.0 * 4032 / 1_000_000
        let options = ProcessingOptions(scale: 2, model: .fidelity)
        let store = AIUpscaleCalibrationStore(defaults: nil)
        func estimate(_ images: [ImageWorkload], _ recipe: ProcessingOptions) -> ImageUpscaleEstimateSummary? {
            ImageUpscaleEstimate.summary(for: images, options: recipe, measured: store.secondsPerInputMegapixel)
        }

        let reference = estimate([photo], options)
        check(reference?.imageCount == 1 && reference?.inputMegapixels == mp
              && reference?.seconds == mp * 0.82 && reference?.isMeasuredOnThisMac == false
              && reference?.fastModelSeconds == mp * 0.16
              && reference?.usesOnlyDoubleScale == true && reference?.suggestsFastModel == false,
              "24.4 MP 照片保真按原生 2× 推理估时，比较 SPAN 轻量模型", into: &failures)
        let small = ImageWorkload(width: 1000, height: 1000)
        let animation = ImageWorkload(width: 1000, height: 500, frameCount: 6)
        let batch = estimate([small, animation, ImageWorkload(width: 0, height: 1)], options)
        check(batch?.imageCount == 2 && batch?.inputMegapixels == 4 && batch?.seconds == 4 * 0.82
              && estimate([small], options)?.suggestsFastModel == false,
              "照片队列累计有效尺寸与动图帧数，不给短任务提速提示", into: &failures)
        var changed = options
        changed.imageAIStrength = 0.25
        check(estimate([photo], changed) == reference, "AI 强度只影响融合，不缩减推理估时", into: &failures)
        changed.imageAIStrength = 0
        check(estimate([photo], changed) == nil && estimate([photo], ProcessingOptions(imageEngine: .generative)) == nil
              && estimate([], options) == nil && estimate([ImageWorkload(width: -1, height: 99)], options) == nil,
              "插值、生成式、空队列、无效尺寸不显示 AI 估时", into: &failures)
        changed = options
        changed.useTTA = true
        check(estimate([photo], changed)?.seconds == mp * 0.82 * 8, "图片 TTA 使用独立八次推理的参考速度", into: &failures)
        changed = options
        changed.model = .photoFast
        check(estimate([photo], changed)?.fastModelSeconds == nil, "已选照片快速不重复推荐", into: &failures)
        changed.imageOutputSizing = .width(2500)
        check(estimate([photo], changed) == nil && estimate([small], changed)?.usesOnlyDoubleScale == false,
              "指定目标尺寸按实际推理倍率估算，已覆盖目标尺寸不算 AI 时间", into: &failures)

        let selected = AIUpscaleCostKey(model: .fidelity, requestedScale: 2, usesTTA: false)
        let fast = AIUpscaleCostKey(model: .photoFast, requestedScale: 2, usesTTA: false)
        store.record(AIUpscaleCostSample(key: selected, secondsPerInputMegapixel: 60))
        store.record(AIUpscaleCostSample(key: fast, secondsPerInputMegapixel: 30))
        let measured = estimate([small], options)
        check(measured?.isMeasuredOnThisMac == true && measured?.seconds == 60
              && measured?.fastModelSeconds == 30 && measured?.suggestsFastModel == true,
              "图片优先复用本机实测，60 秒且正好快两倍时显示改用按钮", into: &failures)
        store.record(AIUpscaleCostSample(key: fast, secondsPerInputMegapixel: 31))
        check(estimate([small], options)?.suggestsFastModel == false, "实测提速不足两倍时隐藏改用按钮", into: &failures)
    }

    static func runProcessingTimeTests(into failures: inout [String]) {
        var clock = ProcessingTimeEstimate(start: 100)
        check(clock.sample(progress: 0.25, at: 102).remaining == nil
              && clock.sample(progress: 0.01, at: 104).remaining == nil,
              "冷启动不足三秒或进度不足 2% 时暂不显示剩余时间", into: &failures)
        let first = clock.sample(progress: 0.25, at: 110)
        check(first.elapsed == 10 && first.remaining == 30, "按实际进度推算剩余时间", into: &failures)
        clock.setPaused(true, at: 110)
        clock.setPaused(true, at: 130)
        check(clock.sample(progress: 0.25, at: 170) == first, "暂停期间已用时间和预计剩余时间都不增加", into: &failures)
        clock.setPaused(false, at: 170)
        clock.setPaused(true, at: 172)
        clock.setPaused(false, at: 182)
        clock.setPaused(false, at: 183)
        let next = clock.sample(progress: 0.5, at: 183)
        check(next.elapsed == 13 && next.remaining.map { $0 > 13 && $0 < 27 } == true,
              "多次暂停累计扣除，进度突变时平滑修正预计用时", into: &failures)
        check(clock.sample(progress: 1, at: 190).remaining == nil
              && clock.sample(progress: .nan, at: 191).remaining == nil, "完成或进度无效时不显示剩余时间", into: &failures)
        var betweenTicks = ProcessingTimeEstimate(start: 0)
        _ = betweenTicks.sample(progress: 0.25, at: 2)
        betweenTicks.setPaused(true, at: 3.25)
        let justPaused = betweenTicks.sample(progress: 0.25, at: 4)
        check(justPaused.remaining == 9.75 && betweenTicks.sample(progress: 0.25, at: 42) == justPaused,
              "越过冷启动阈值后立刻暂停也能显示并冻结剩余时间", into: &failures)
        var seeded = ProcessingTimeEstimate(start: 0, estimatedSeconds: 600)
        check(seeded.sample(progress: 0.1, at: 5).remaining.map { $0 > 500 && $0 < 600 } == true,
              "大图预估缓解推理刚开始时进度偏高造成的误差", into: &failures)
    }
}
