import Foundation

/// The container selected for a finished video. `auto` is a user preference,
/// while `mp4` and `mkv` are concrete output formats.
public enum VideoOutputContainer: String, CaseIterable, Codable, Identifiable, Sendable {
    case auto
    case mp4
    case mov
    case mkv

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .auto: "自动（推荐）"
        case .mp4: "MP4"
        case .mov: "MOV"
        case .mkv: "MKV"
        }
    }
    public var fileExtension: String {
        switch self {
        case .auto, .mp4: "mp4"
        case .mov: "mov"
        case .mkv: "mkv"
        }
    }
}

/// Video output settings are kept together so adding subtitle/container
/// controls does not spread more fields through saved presets and recovery.
public struct VideoContainerSettings: Codable, Sendable, Equatable {
    public var container: VideoOutputContainer
    public var preserveSubtitles: Bool

    public init(container: VideoOutputContainer = .auto, preserveSubtitles: Bool = true) {
        self.container = container
        self.preserveSubtitles = preserveSubtitles
    }

    private enum CodingKeys: String, CodingKey { case container, preserveSubtitles }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try values.decodeIfPresent(String.self, forKey: .container)
        container = VideoOutputContainer(rawValue: raw ?? "") ?? .auto
        preserveSubtitles = try values.decodeIfPresent(Bool.self, forKey: .preserveSubtitles) ?? true
    }
}

public struct VideoSubtitleTrack: Codable, Sendable, Equatable {
    public let streamIndex: Int
    public let ordinal: Int
    public let codec: String
    public let language: String?
    public let title: String?
    public let isDefault: Bool
    public let isForced: Bool
    public let hasClosedCaptions: Bool

    public init(streamIndex: Int, ordinal: Int = 0, codec: String, language: String? = nil, title: String? = nil,
                isDefault: Bool = false, isForced: Bool = false, hasClosedCaptions: Bool = false) {
        self.streamIndex = streamIndex
        self.ordinal = ordinal
        self.codec = codec
        self.language = language
        self.title = title
        self.isDefault = isDefault
        self.isForced = isForced
        self.hasClosedCaptions = hasClosedCaptions
    }

    public var isText: Bool {
        isMP4Text
    }
    public var isMP4Text: Bool {
        ["subrip", "mov_text", "webvtt", "text"].contains(codec.lowercased())
    }
    public var isMKVSupported: Bool {
        isMP4Text || ["ass", "ssa", "hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"].contains(codec.lowercased())
    }
    public var requiresMatroska: Bool {
        isMKVSupported && !isMP4Text
    }
    public var displayName: String {
        let language = language.flatMap { $0.isEmpty ? nil : $0 } ?? "未知语言"
        let title = title.flatMap { $0.isEmpty ? nil : $0 }.map { " · \($0)" } ?? ""
        return "第 \(ordinal + 1) 条（\(language)\(title)）"
    }
}

public struct VideoAttachmentInfo: Codable, Sendable, Equatable {
    public let streamIndex: Int
    public let filename: String?
    public let mimeType: String?

    public init(streamIndex: Int, filename: String? = nil, mimeType: String? = nil) {
        self.streamIndex = streamIndex
        self.filename = filename
        self.mimeType = mimeType
    }

    public var isFont: Bool {
        let mime = mimeType?.lowercased() ?? ""
        if mime.hasPrefix("font/") || mime.contains("truetype") || mime.contains("opentype") { return true }
        let ext = filename?.split(separator: ".").last.map(String.init)?.lowercased() ?? ""
        return ["ttf", "otf", "ttc"].contains(ext)
    }
}

public enum VideoContainerPlan {
    /// MP4 stores a language as three letters (ISO 639-2) and nothing else.
    public static func mp4LanguageCode(_ language: String?) -> String {
        let base = language?.split(whereSeparator: { "-_".contains($0) }).first.map { $0.lowercased() } ?? ""
        guard base.allSatisfy({ $0.isASCII && $0.isLetter }) else { return "und" }
        return switch base.count {
        case 3: base
        case 2: Locale.LanguageCode(base).identifier(.alpha3) ?? "und"
        default: "und"
        }
    }

    /// The codec a kept track has in the finished file, as FFprobe names it.
    public static func outputCodec(of track: VideoSubtitleTrack, container: VideoOutputContainer) -> String {
        let codec = track.codec.lowercased()
        guard container == .mkv else { return "mov_text" }
        // Matroska has no timed text of its own; both become SubRip.
        return ["mov_text", "text"].contains(codec) ? "subrip" : codec
    }

    public static func mappableTracks(for container: VideoOutputContainer, tracks: [VideoSubtitleTrack]) -> [VideoSubtitleTrack] {
        tracks.filter { container == .mkv ? $0.isMKVSupported : $0.isMP4Text }
    }

    public static func selectedContainer(
        settings: VideoContainerSettings,
        subtitles: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        slowMotion: Bool = false,
        codec: VideoCodec = .automatic
    ) -> VideoOutputContainer {
        if slowMotion, settings.container == .auto, codec != .prores422, codec != .prores422HQ { return .mp4 }
        switch settings.container {
        case .mp4: return .mp4
        case .mov: return .mov
        case .mkv: return .mkv
        case .auto:
            if codec == .prores422 || codec == .prores422HQ { return .mov }
            guard settings.preserveSubtitles, !subtitles.isEmpty else { return .mp4 }
            return subtitles.contains(where: { $0.requiresMatroska }) || attachments.contains(where: \.isFont) ? .mkv : .mp4
        }
    }

    public static func reason(
        settings: VideoContainerSettings,
        subtitles: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        slowMotion: Bool = false,
        codec: VideoCodec = .automatic
    ) -> String? {
        if settings.container == .auto, !slowMotion, (codec == .prores422 || codec == .prores422HQ) { return "ProRes 自动选择 MOV" }
        guard settings.container == .auto, settings.preserveSubtitles, !slowMotion else { return nil }
        guard !subtitles.isEmpty else { return nil }
        if attachments.contains(where: \.isFont) { return "检测到字幕字体附件，自动选择 MKV 以保留附件" }
        if let track = subtitles.first(where: { $0.requiresMatroska }) {
            return "\(track.displayName)的字幕（\(track.codec)）在 MP4 中无法完整保留，自动选择 MKV"
        }
        return nil
    }

    public static func subtitleConversionNotice(_ track: VideoSubtitleTrack, container: VideoOutputContainer) -> String {
        let label = track.displayName
        switch container {
        case .mp4, .mov:
            if ["ass", "ssa"].contains(track.codec.lowercased()) {
                return "\(label) 无法在 \(container.title) 中安全保留 ASS 样式，已略过"
            }
            if !track.isMP4Text { return "\(label) 无法放入 \(container.title)，已略过" }
            return "\(label) 转换为 mov_text，保留语言、标题、默认和强制标记"
        case .mkv:
            if track.isMKVSupported, outputCodec(of: track, container: .mkv) != track.codec.lowercased() { return "\(label) 转换为 SRT，保留时间与轨道标记" }
            return track.isMKVSupported ? "\(label) 原样复制" : "\(label) 当前容器无法保留，已略过"
        case .auto:
            return subtitleConversionNotice(track, container: .mp4)
        }
    }

    public static func preflightMessages(
        settings: VideoContainerSettings,
        subtitles: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        videoHasClosedCaptions: Bool,
        slowMotion: Bool = false,
        codec: VideoCodec = .automatic
    ) -> [String] {
        guard settings.preserveSubtitles else {
            return subtitles.isEmpty ? [] : ["已关闭字幕保留，成品不带原有的 \(subtitles.count) 条字幕"]
        }
        let selected = selectedContainer(settings: settings, subtitles: subtitles, attachments: attachments, slowMotion: slowMotion, codec: codec)
        var messages = slowMotion ? [] : subtitles.map { subtitleConversionNotice($0, container: selected) }
        if let reason = reason(settings: settings, subtitles: subtitles, attachments: attachments, slowMotion: slowMotion, codec: codec) { messages.insert(reason, at: 0) }
        let fontCount = attachments.filter(\.isFont).count
        if selected != .mkv, fontCount > 0, !slowMotion { messages.append("\(fontCount) 个字体附件无法放入 \(selected.title)，已略过") }
        if selected == .mkv {
            messages.append(settings.container == .auto
                ? "自动选择 MKV。访达快速查看和 QuickTime 不能直接播放 MKV"
                : "输出为 MKV。访达快速查看和 QuickTime 不能直接播放 MKV")
        }
        if videoHasClosedCaptions { messages.append("画面内嵌隐藏字幕无法随重建画面保留") }
        if slowMotion && !subtitles.isEmpty { messages.append("慢动作不带原声、字幕，章节时间也不会写入成品") }
        return messages
    }

    /// Mapping, codecs and labels of every kept subtitle track and font.
    /// `input` is the index of the source among the FFmpeg inputs.
    public static func muxArguments(
        container: VideoOutputContainer,
        tracks: [VideoSubtitleTrack],
        attachments: [VideoAttachmentInfo],
        input: Int = 1,
        coverArts: [VideoCoverArtInfo] = [],
        coverInput: Int? = nil
    ) -> [String] {
        let tracks = mappableTracks(for: container == .mov ? .mp4 : container, tracks: tracks)
        let fonts = container == .mkv ? attachments.filter(\.isFont) : []
        var result = (tracks.map(\.streamIndex) + fonts.map(\.streamIndex)).flatMap { ["-map", "\(input):\($0)"] }
        if container == .mp4 || container == .mov {
            let coverInput = coverInput ?? input
            result += coverArts.enumerated().flatMap { index, cover in
                let selector = cover.sourceURL == nil
                    ? "\(coverInput):\(cover.streamIndex)"
                    : "\(coverInput + index):v:0"
                return ["-map", selector]
            }
            for index in coverArts.indices { result += ["-c:v:\(index + 1)", "copy", "-disposition:v:\(index + 1)", "attached_pic"] }
        } else {
            for cover in coverArts {
                if let sourceURL = cover.sourceURL {
                    result += ["-attach", sourceURL.path, "-metadata:s:t", "filename=\(cover.filename)", "-metadata:s:t", "mimetype=\(cover.mimeType)"]
                }
            }
        }
        for (index, track) in tracks.enumerated() {
            let codec = outputCodec(of: track, container: container)
            result += ["-c:s:\(index)", codec == track.codec.lowercased() && container == .mkv ? "copy" : codec]
            if container == .mp4 || container == .mov { result += ["-metadata:s:s:\(index)", "language=\(mp4LanguageCode(track.language))"] }
            if let title = track.title { result += ["-metadata:s:s:\(index)", "\(container == .mp4 || container == .mov ? "handler_name" : "title")=\(title)"] }
            let disposition = (track.isDefault ? ["default"] : []) + (track.isForced ? ["forced"] : [])
            result += ["-disposition:s:\(index)", disposition.isEmpty ? "0" : disposition.joined(separator: "+")]
        }
        let attachmentIndexOffset = container == .mkv ? coverArts.count : 0
        for (index, font) in fonts.enumerated() {
            // Matroska refuses an attachment without a name or type.
            let outputIndex = index + attachmentIndexOffset
            result += ["-c:t:\(outputIndex)", "copy",
                       "-metadata:s:t:\(outputIndex)", "filename=\(font.filename.flatMap { $0.isEmpty ? nil : $0 } ?? "attachment-\(index + 1)")",
                       "-metadata:s:t:\(outputIndex)", "mimetype=\(font.mimeType.flatMap { $0.isEmpty ? nil : $0 } ?? "application/octet-stream")"]
        }
        return result
    }
}
