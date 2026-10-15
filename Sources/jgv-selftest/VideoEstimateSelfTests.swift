import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoEstimateTests(into failures: inout [String]) {
        check(
            VideoUpscaleEstimate.durationDescription(seconds: 30) == "不到 1 分钟"
                && VideoUpscaleEstimate.durationDescription(seconds: 720) == "约 12 分钟"
                && VideoUpscaleEstimate.durationDescription(seconds: 3_600) == "约 1 小时"
                && VideoUpscaleEstimate.durationDescription(seconds: 16_200) == "约 4 小时 30 分"
                && VideoUpscaleEstimate.durationDescription(seconds: 183_600) == "约 2 天 3 小时"
                && VideoUpscaleEstimate.durationDescription(seconds: .nan) == "不到 1 分钟",
            "AI 超分预计耗时按分钟、小时、天描述",
            into: &failures
        )

        // One minute of 640×360 at 30 fps.
        let clip = [VideoWorkload(frameCount: 1_800, width: 640, height: 360)]
        var photo = ProcessingOptions()
        photo.model = .general
        photo.scale = 2
        let reference = VideoUpscaleEstimate.summary(for: clip, options: photo, measured: { _ in nil })
        let photoKey = AIUpscaleCostKey(model: .general, requestedScale: 2, usesTTA: false)
        let measured = VideoUpscaleEstimate.summary(for: clip, options: photo, measured: { $0 == photoKey ? 39 : nil })
        let frameMegapixels = 1_800 * 640.0 * 360 / 1_000_000
        check(
            reference.map { abs($0.seconds - frameMegapixels * 28) < 0.01 && !$0.isMeasuredOnThisMac } == true
                && reference?.fastModelSeconds.map { abs($0 - frameMegapixels * 0.9) < 0.01 } == true
                && reference?.frameCount == 1_800 && reference?.videoCount == 1
                && measured.map { abs($0.seconds - frameMegapixels * 39) < 0.01 && $0.isMeasuredOnThisMac } == true,
            "视频预计耗时先用参考速度，有本机实测时改用实测，并给出快速模型对比",
            into: &failures
        )
        var fast = photo
        fast.model = .anime
        var tta = photo
        tta.useTTA = true
        check(
            VideoUpscaleEstimate.summary(for: clip, options: fast, measured: { _ in nil })?.fastModelSeconds == nil
                && VideoUpscaleEstimate.summary(for: [], options: photo, measured: { _ in nil }) == nil
                && VideoUpscaleEstimate.summary(
                    for: [VideoWorkload(frameCount: 0, width: 640, height: 360)], options: photo, measured: { _ in nil }
                ) == nil
                && VideoUpscaleEstimate.summary(for: clip, options: tta, measured: { _ in nil })
                    .map { abs($0.seconds - frameMegapixels * 28 * 8) < 0.01 } == true,
            "快速模型自身不再对比，空队列无预估，TTA 按八倍推理估算",
            into: &failures
        )

        let store = AIUpscaleCalibrationStore(defaults: nil)
        let x2 = AIUpscaleCostKey(model: .general, requestedScale: 2, usesTTA: false)
        let x4 = AIUpscaleCostKey(model: .general, requestedScale: 4, usesTTA: false)
        let animeX2 = AIUpscaleCostKey(model: .anime, requestedScale: 2, usesTTA: false)
        let animeX4 = AIUpscaleCostKey(model: .anime, requestedScale: 4, usesTTA: false)
        let firstRecord = store.record(AIUpscaleCostSample(key: x2, secondsPerInputMegapixel: 39))
        let tinyChange = store.record(AIUpscaleCostSample(key: x2, secondsPerInputMegapixel: 39.2))
        let realChange = store.record(AIUpscaleCostSample(key: x2, secondsPerInputMegapixel: 30))
        check(
            firstRecord && !tinyChange && realChange
                && store.secondsPerInputMegapixel(for: x4) == 30
                && store.secondsPerInputMegapixel(for: animeX2) == nil
                && x2.storageKey == x4.storageKey && animeX2.storageKey != animeX4.storageKey
                && !store.record(AIUpscaleCostSample(key: animeX2, secondsPerInputMegapixel: .infinity)),
            "本机实测速度按模型与推理倍率保存，忽略不足 1% 的变化和无效值",
            into: &failures
        )

        let suiteName = "jgv-selftest-calibration-\(UUID().uuidString)"
        if let suite = UserDefaults(suiteName: suiteName) {
            AIUpscaleCalibrationStore(defaults: suite).record(AIUpscaleCostSample(key: animeX4, secondsPerInputMegapixel: 1.2))
            let reloaded = AIUpscaleCalibrationStore(defaults: suite).secondsPerInputMegapixel(for: animeX4)
            suite.removePersistentDomain(forName: suiteName)
            check(reloaded == 1.2, "本机实测速度写入偏好设置后，下次启动仍可读取", into: &failures)
        } else {
            check(false, "本机实测速度写入偏好设置后，下次启动仍可读取", into: &failures)
        }
    }
}
