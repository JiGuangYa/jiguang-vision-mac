import Foundation
import JiGuangVisionCore

@MainActor
func runVideoProResTests(into failures: inout [String]) {
    SelfTest.check(VideoCodec(rawValue: "prores422hq") == .prores422HQ, "ProRes HQ CLI 值可解码", into: &failures)
    SelfTest.check(VideoOutputContainer.allCases.contains(.mov) && VideoOutputContainer.mov.fileExtension == "mov", "MOV 容器设置可持久化", into: &failures)
    let prores = ProcessingOptions(videoCodec: .prores422, videoContainerSettings: VideoContainerSettings(container: .mp4))
    SelfTest.check(prores.validationIssue(for: .videoUpscale)?.contains("ProRes") == true, "ProRes 拒绝 MP4 并给出说明", into: &failures)
    SelfTest.check(VideoContainerPlan.selectedContainer(settings: VideoContainerSettings(), subtitles: [], attachments: [], codec: .prores422) == .mov, "ProRes 自动选择 MOV", into: &failures)
    SelfTest.check(VideoContainerPlan.preflightMessages(settings: VideoContainerSettings(), subtitles: [], attachments: [], videoHasClosedCaptions: false, codec: .prores422).contains("ProRes 自动选择 MOV"), "ProRes 预检说明自动 MOV", into: &failures)
    SelfTest.check(VideoTimecode.convert("01:00:00:10", sourceFPS: 24, targetFPS: 48) == "01:00:00:20", "时间码按帧率换算", into: &failures)
    SelfTest.check(VideoTimecode.convert("00:00:59;29", sourceFPS: 30000.0 / 1001.0, targetFPS: 60000.0 / 1001.0) == "00:00:59;58", "丢帧时间码保留分隔符", into: &failures)
    SelfTest.check(VideoTimecode.convert("00:00:00:24", sourceFPS: 24, targetFPS: 48) == nil, "非法帧号时间码拒绝换算", into: &failures)
    SelfTest.check(VideoOutputEstimate.bytes(codec: .prores422HQ, width: 3840, height: 2160, fps: 60, duration: 3600).map { Double($0) / 1_000_000_000 } == 315, "ProRes HQ 空间估算按目标码率计算", into: &failures)
    let standard = VideoSourceTraits(color: VideoColorTraits(pixelFormat: "yuv422p10le", bitDepth: 10, matrix: "bt709", primaries: "bt709", transfer: "bt709", range: "tv", width: 1920, height: 1080), codecName: "prores", codecTag: "apcn", profile: "Standard")
    let hq = VideoSourceTraits(color: VideoColorTraits(pixelFormat: "yuv422p10le", bitDepth: 10, matrix: "bt709", primaries: "bt709", transfer: "bt709", range: "tv", width: 1920, height: 1080), codecName: "prores", codecTag: "apch", profile: "HQ")
    SelfTest.check(MediaProcessor.videoCodecIssue(source: standard, expected: .prores422, container: .mov) == nil, "ProRes 422 编码验收字段", into: &failures)
    SelfTest.check(MediaProcessor.videoCodecIssue(source: hq, expected: .prores422HQ, container: .mov) == nil, "ProRes HQ 编码验收字段", into: &failures)
    SelfTest.check(MediaProcessor.videoCodecIssue(source: standard, expected: .prores422HQ, container: .mov) != nil, "ProRes profile 不匹配会失败", into: &failures)
}
