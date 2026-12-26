import Foundation
import JiGuangVisionCore

@MainActor
func runVideoContainerTests(into failures: inout [String]) {
    let srt = VideoSubtitleTrack(streamIndex: 1, codec: "subrip", language: "zh", title: "中文")
    let ass = VideoSubtitleTrack(streamIndex: 2, codec: "ass", language: "en")
    let attachment = VideoAttachmentInfo(streamIndex: 3, filename: "font.ttf", mimeType: "font/ttf")
    SelfTest.check(VideoContainerPlan.selectedContainer(settings: VideoContainerSettings(), subtitles: [], attachments: []) == .mp4,
                   "无字幕自动选择 MP4", into: &failures)
    SelfTest.check(VideoContainerPlan.selectedContainer(settings: VideoContainerSettings(), subtitles: [srt], attachments: []) == .mp4,
                   "纯文本字幕自动选择 MP4", into: &failures)
    SelfTest.check(VideoContainerPlan.selectedContainer(settings: VideoContainerSettings(), subtitles: [ass], attachments: []) == .mkv,
                   "ASS 字幕自动选择 MKV", into: &failures)
    SelfTest.check(VideoContainerPlan.selectedContainer(settings: VideoContainerSettings(), subtitles: [srt], attachments: [attachment]) == .mkv,
                   "字体附件自动选择 MKV", into: &failures)
    SelfTest.check(VideoContainerPlan.selectedContainer(settings: VideoContainerSettings(container: .mp4), subtitles: [ass], attachments: [attachment]) == .mp4,
                   "显式 MP4 覆盖自动选择", into: &failures)
    SelfTest.check(VideoContainerPlan.muxArguments(container: .mp4, tracks: [srt], attachments: [attachment]).starts(with: ["-map", "1:1", "-c:s:0", "mov_text"]),
                   "MP4 不映射字体附件", into: &failures)
    SelfTest.check(VideoContainerPlan.muxArguments(container: .mkv, tracks: [srt], attachments: [attachment]).starts(with: ["-map", "1:1", "-map", "1:3", "-c:s:0", "copy"]),
                   "MKV 映射字幕与附件", into: &failures)
    SelfTest.check(VideoContainerPlan.subtitleConversionNotice(ass, container: .mp4).contains("已略过"),
                   "强制 MP4 说明 ASS 已略过", into: &failures)
    SelfTest.check(["zh", "zh-Hans", "en", "pt_BR", "chi", "x-very-long", nil, "中文"].map(VideoContainerPlan.mp4LanguageCode)
                   == ["zho", "zho", "eng", "por", "chi", "und", "und", "und"], "MP4 字幕语言换成三字母代码", into: &failures)
    let third = VideoSubtitleTrack(streamIndex: 4, ordinal: 1, codec: "ass", language: "ja")
    let messages = VideoContainerPlan.preflightMessages(settings: VideoContainerSettings(), subtitles: [srt, third], attachments: [], videoHasClosedCaptions: false)
    SelfTest.check(messages.first?.hasPrefix("第 2 条") == true && messages.last?.contains("QuickTime") == true,
                   "自动选择 MKV 的原因使用字幕自己的序号并说明播放限制", into: &failures)
    let off = VideoContainerPlan.preflightMessages(settings: VideoContainerSettings(preserveSubtitles: false), subtitles: [srt, third], attachments: [], videoHasClosedCaptions: false)
    SelfTest.check(off == ["已关闭字幕保留，成品不带原有的 2 条字幕"], "关闭字幕保留时只说明不带字幕", into: &failures)
    let slow = VideoContainerPlan.preflightMessages(settings: VideoContainerSettings(), subtitles: [srt, third], attachments: [], videoHasClosedCaptions: false, slowMotion: true)
    SelfTest.check(slow.count == 1 && slow[0].contains("慢动作"), "慢动作只说明不带字幕", into: &failures)
    let legacy = Data("{\"scale\":3}".utf8)
    let decoded = try? JSONDecoder().decode(ProcessingOptions.self, from: legacy)
    SelfTest.check(decoded?.videoContainerSettings == VideoContainerSettings(), "旧设置默认开启字幕与自动容器", into: &failures)
    let roundTrip = ProcessingOptions(videoContainerSettings: VideoContainerSettings(container: .mkv, preserveSubtitles: false))
    let encoded = try? JSONEncoder().encode(roundTrip)
    let restored = encoded.flatMap { try? JSONDecoder().decode(ProcessingOptions.self, from: $0) }
    SelfTest.check(restored?.videoContainerSettings == roundTrip.videoContainerSettings, "新容器设置预设往返", into: &failures)
}
