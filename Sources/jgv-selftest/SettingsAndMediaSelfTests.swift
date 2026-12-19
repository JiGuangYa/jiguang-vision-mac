import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runSettingsAndMediaTests(into failures: inout [String]) {
        let legacyOptions = try? JSONDecoder().decode(
            ProcessingOptions.self,
            from: Data("{\"scale\":3,\"interpolationFactor\":2,\"model\":\"realesrgan-x4plus\",\"tileSize\":0,\"chunkStorageLimitGB\":6,\"useTTA\":false,\"videoCodec\":\"automatic\",\"videoQuality\":\"balanced\",\"preserveMetadata\":true}".utf8)
        )
        check(legacyOptions?.imageEngine == .faithful && legacyOptions?.generativeSeed == 42, "旧设置自动迁移到忠实引擎", into: &failures)
        check(VideoQuality.high.audioBitrate == "256k", "高质量音频码率", into: &failures)
        check(
            MediaProcessor.hardwareEncoderPreflightSizes(targetWidth: 3840, targetHeight: 2160) == [
                EncoderPreflightSize(width: 3840, height: 2160),
                EncoderPreflightSize(width: 1280, height: 720),
            ],
            "硬件编码先检查目标分辨率，失败时才准备 720p 诊断",
            into: &failures
        )
        check(
            MediaProcessor.hardwareEncoderPreflightSizes(targetWidth: 1281, targetHeight: 721) == [
                EncoderPreflightSize(width: 1280, height: 720),
            ],
            "目标分辨率等于 720p 时合并重复诊断",
            into: &failures
        )

        let advancedOptions = ProcessingOptions(
            scale: 3,
            interpolationFactor: 4,
            model: .animeDetailed,
            tileSize: 256,
            outputDirectory: URL(fileURLWithPath: "/tmp/output"),
            chunkStorageLimitGB: 12,
            useTTA: true,
            videoCodec: .h264,
            videoQuality: .high,
            preserveMetadata: false
        )
        let roundTrip = try? JSONDecoder().decode(
            ProcessingOptions.self,
            from: JSONEncoder().encode(advancedOptions)
        )
        check(roundTrip == advancedOptions, "高级设置可持久化", into: &failures)
        let backend = InMemorySettingsBackend()
        func settingsStore() -> AppSettingsStore {
            AppSettingsStore(backend: backend, key: "settings", legacyKey: "legacy")
        }
        let saved = SavedAppSettings(mode: .videoEnhance, options: advancedOptions)
        settingsStore().save(saved)
        check(settingsStore().load() == saved, "设置存储可跨启动恢复", into: &failures)
        settingsStore().reset()
        check(settingsStore().load() == nil, "设置可以恢复默认", into: &failures)
        AppSettingsStore(backend: backend, key: "legacy", legacyKey: nil).save(saved)
        check(settingsStore().load() == saved && backend.data(forKey: "legacy") == nil && settingsStore().load() == saved,
              "旧设置读取后移入新键，下次启动仍可恢复", into: &failures)
        check(
            MediaProcessor.hasAlternatingBlackPattern([16, 80, 16, 82, 16, 79, 16, 81]),
            "识别交替黑帧",
            into: &failures
        )
        check(
            !MediaProcessor.hasAlternatingBlackPattern([16, 16, 16, 16, 16, 16, 16, 16]),
            "允许正常全黑片段",
            into: &failures
        )
        check(
            !MediaProcessor.hasAlternatingBlackPattern([70, 72, 68, 71, 69, 73, 70, 72]),
            "允许正常连续画面",
            into: &failures
        )
        let timelineInput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 10, frameCount: 240, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [10], audioStreamStartTimes: [0.1]
        )
        let timelineOutput = MediaProbe(
            width: 128, height: 96, fps: 48, duration: 10, frameCount: 480, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [10.02], audioStreamStartTimes: [0.1]
        )
        check(MediaProcessor.audioTimelineIssue(input: timelineInput, output: timelineOutput) == nil, "允许正常音画时间线", into: &failures)
        let shortAudioOutput = MediaProbe(
            width: 128, height: 96, fps: 48, duration: 10, frameCount: 480, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [8], audioStreamStartTimes: [0.1]
        )
        check(MediaProcessor.audioTimelineIssue(input: timelineInput, output: shortAudioOutput)?.contains("时长漂移") == true, "识别音轨时长漂移", into: &failures)
        let shiftedAudioOutput = MediaProbe(
            width: 128, height: 96, fps: 48, duration: 10, frameCount: 480, audioStreamCount: 1,
            videoStartTime: 0, audioStreamDurations: [10], audioStreamStartTimes: [0.8]
        )
        check(MediaProcessor.audioTimelineIssue(input: timelineInput, output: shiftedAudioOutput)?.contains("起点漂移") == true, "识别音轨起点漂移", into: &failures)
        let mixedCodecInput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 3,
            audioStreamCodecs: ["aac", "flac", "alac"]
        )
        let mixedPlan = MediaProcessor.audioMuxPlan(for: mixedCodecInput, bitrate: "192k")
        check(mixedPlan.map(\.outputCodec) == ["aac", "aac", "alac"], "仅转换 MP4 不兼容音轨", into: &failures)
        check(mixedPlan.map(\.copiesSource) == [true, false, true], "兼容音轨保持无损复制", into: &failures)
        check(mixedPlan[1].bitrate == "192k", "转码音轨使用质量档码率", into: &failures)
        let mixedCodecOutput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 3,
            audioStreamCodecs: ["aac", "aac", "alac"]
        )
        check(MediaProcessor.audioCodecIssue(input: mixedCodecInput, output: mixedCodecOutput) == nil, "验收正确的逐音轨编码策略", into: &failures)
        let wrongCodecOutput = MediaProbe(
            width: 64, height: 48, fps: 24, duration: 2, frameCount: 48, audioStreamCount: 3,
            audioStreamCodecs: ["aac", "flac", "alac"]
        )
        check(MediaProcessor.audioCodecIssue(input: mixedCodecInput, output: wrongCodecOutput)?.contains("第 2 条") == true, "拒绝未转换的不兼容音轨", into: &failures)
        check(
            abs(MediaProcessor.longestFreezeDuration(
                in: "lavfi.freezedetect.freeze_start: 1.875\n",
                analyzedDuration: 4
            ) - 2.125) < 0.0001,
            "识别持续到采样结尾的冻结",
            into: &failures
        )
        check(MediaProcessor.longestFreezeDuration(in: "", analyzedDuration: 4) == 0, "允许正常运动画面", into: &failures)
        let batchedFreezeOutput = """
        [freezedetect@jgv0 @ 0x1] lavfi.freezedetect.freeze_start: 0.25
        [freezedetect@jgv0 @ 0x1] lavfi.freezedetect.freeze_duration: 1.75
        [freezedetect@jgv0 @ 0x1] lavfi.freezedetect.freeze_end: 2
        [freezedetect@jgv1 @ 0x2] lavfi.freezedetect.freeze_start: 0.5
        [freezedetect@jgv7 @ 0x3] lavfi.freezedetect.freeze_duration: 99
        """
        check(
            MediaProcessor.longestFreezeDurations(
                in: batchedFreezeOutput,
                analyzedDurations: [3, 2]
            ) == [1.75, 1.5],
            "单进程冻结审计按窗口隔离检测结果",
            into: &failures
        )
        check(MediaProcessor.temporalSampleStarts(duration: 60) == [0, 14.25, 28.5, 42.75, 57], "长视频抽查五个时段", into: &failures)

        let processor = MediaProcessor()
        let input = URL(fileURLWithPath: "/tmp/demo.mov")
        let options = ProcessingOptions(scale: 4, interpolationFactor: 2)
        let outputName = processor.suggestedOutputURL(for: input, mode: .videoEnhance, options: options).lastPathComponent
        check(outputName == "demo-AI-4x-RIFE-2xFPS.mp4", "自动生成输出文件名", into: &failures)

    }
}
