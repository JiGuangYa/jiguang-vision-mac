import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func checkVideoEstimateWorkloads(ffprobe: URL, into failures: inout [String]) async throws {
        let input = ffprobe.deletingLastPathComponent().appendingPathComponent("stub.mp4")
        func workload(_ fields: [String: Any], formatDuration: String = "60") async throws -> VideoWorkload? {
            let base: [String: Any] = ["width": 640, "height": "360", "avg_frame_rate": "30/1", "r_frame_rate": "24/1"]
            let stream = base.merging(fields) { _, new in new }
            let json = try JSONSerialization.data(withJSONObject: ["streams": [stream], "format": ["duration": formatDuration]])
            try json.write(to: ffprobe.appendingPathExtension("json"))
            return await VideoUpscaleEstimate.workload(for: input, ffprobe: ffprobe)
        }

        let reported = try await workload(["nb_frames": "1800", "duration": "59"])
        let estimated = try await workload(["duration": "60.01", "avg_frame_rate": "30000/1001"])
        let fallback = try await workload(["nb_frames": "N/A", "duration": "N/A", "avg_frame_rate": "0/0"])
        check(reported == VideoWorkload(frameCount: 1_800, width: 640, height: 360, duration: 59)
              && estimated == VideoWorkload(frameCount: 1_799, width: 640, height: 360, duration: 60.01)
              && fallback == VideoWorkload(frameCount: 1_440, width: 640, height: 360, duration: 60),
              "R2-07 正常估时保持报告帧数优先、分数帧率四舍五入和缺失字段回退", into: &failures)

        let invalid: [(String, [String: Any])] = [
            ("Int.max 帧数字符串", ["nb_frames": "9223372036854775807"]),
            ("非有限报告帧数", ["nb_frames": "nan"]),
            ("越界报告帧数", ["nb_frames": "2147483648"]),
            ("越界估算帧数", ["duration": "100000000"]),
            ("时长与帧率乘积超出 Int", ["duration": "1e18"]),
            ("时长与帧率乘积溢出", ["duration": "1e308"]),
            ("宽度越界", ["width": "2147483648"]),
            ("非有限宽度", ["width": "nan"]),
            ("高度超出 Int", ["height": "1e30"]),
            ("帧率越界", ["avg_frame_rate": "1000001", "duration": "1"]),
            ("平均帧率 nan，备用帧率有效", ["avg_frame_rate": "nan"]),
            ("平均帧率 inf", ["avg_frame_rate": "inf"]),
            ("备用帧率 nan", ["avg_frame_rate": "0/0", "r_frame_rate": "nan"]),
            ("时长 nan", ["duration": "nan"]),
            ("时长 inf", ["duration": "inf"]),
            ("已报告帧数但时长 inf", ["nb_frames": "2", "duration": "inf"]),
            ("已报告帧数但帧率 inf", ["nb_frames": "2", "avg_frame_rate": "inf"]),
            ("已报告帧数但时长越界", ["nb_frames": "2", "duration": "1e300"]),
        ]
        for (name, fields) in invalid {
            let result = try await workload(fields)
            check(result == nil, "R2-07 不显示估时（\(name)）", into: &failures)
        }
        let badContainer = try await workload([:], formatDuration: "inf")
        check(badContainer == nil, "R2-07 容器兜底时长非有限时不显示估时", into: &failures)
        let huge = VideoWorkload(frameCount: 10_000_000, width: Int(Int32.max), height: Int(Int32.max))
        check(VideoUpscaleEstimate.summary(for: [huge], options: ProcessingOptions(), measured: { _ in 28 }) == nil,
              "R2-07 预计分钟数超出整数范围时不生成摘要", into: &failures)
        let tooMany = VideoWorkload(frameCount: Int.max, width: 1, height: 1)
        check(VideoUpscaleEstimate.summary(for: [tooMany, tooMany], options: ProcessingOptions(), measured: { _ in nil }) == nil,
              "R2-07 队列总帧数溢出时不生成摘要", into: &failures)
    }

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
            reference.map { abs($0.seconds - frameMegapixels * 3.2) < 0.01 && !$0.isMeasuredOnThisMac } == true
                && reference?.fastModelSeconds.map { abs($0 - frameMegapixels * 0.15) < 0.01 } == true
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
                    .map { abs($0.seconds - frameMegapixels * 3.2 * 8) < 0.01 } == true,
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

        let backend = InMemorySettingsBackend()
        AIUpscaleCalibrationStore(backend: backend).record(AIUpscaleCostSample(key: animeX4, secondsPerInputMegapixel: 1.2))
        let reloaded = AIUpscaleCalibrationStore(backend: backend).secondsPerInputMegapixel(for: animeX4)
        check(reloaded == 1.2, "本机实测速度跨存储实例恢复", into: &failures)
    }
}
