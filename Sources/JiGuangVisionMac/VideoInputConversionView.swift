import JiGuangVisionCore
import SwiftUI

/// Tells the user, before a run, what processing will change about the
/// selected video: turning it upright, joining fields, rebuilding the frame
/// rate, tone mapping. Ordinary videos show nothing.
struct VideoInputConversionView: View {
    /// What “automatic” will choose for this video, for the file name preview.
    enum DetectedContainer: Equatable {
        case analyzing
        case found(VideoOutputContainer)
        case unknown
    }

    let input: URL?
    let handling: VideoInputHandling
    var containerSettings: VideoContainerSettings = VideoContainerSettings()
    var videoCodec: VideoCodec = .automatic
    var mode: TaskMode = .videoUpscale
    var interpolationEngine: InterpolationEngine? = nil
    var slowMotion: Bool = false
    var cutsRange: Bool = false
    var onContainer: (DetectedContainer) -> Void = { _ in }

    private struct Request: Equatable {
        let input: URL?
        let handling: VideoInputHandling
        let containerSettings: VideoContainerSettings
        let videoCodec: VideoCodec
        let mode: TaskMode
        let interpolationEngine: InterpolationEngine?
        let slowMotion: Bool
        let cutsRange: Bool
    }

    private enum Finding: Equatable {
        case conversions([String])
        case rejected(String)
    }

    @State private var finding: Finding?

    var body: some View {
        Group {
            switch finding {
            case .conversions(let conversions) where !conversions.isEmpty:
                VStack(alignment: .leading, spacing: 4) {
                    Text("当前素材会自动转换")
                    ForEach(conversions, id: \.self) { conversion in
                        Text(conversion).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings.videoInputConversions")
            case .rejected(let reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.videoInputRejection")
            default:
                EmptyView()
            }
        }
        .task(id: Request(input: input, handling: handling, containerSettings: containerSettings, videoCodec: videoCodec, mode: mode, interpolationEngine: interpolationEngine, slowMotion: slowMotion, cutsRange: cutsRange)) { await refresh() }
    }

    private func refresh() async {
        finding = nil
        onContainer(.analyzing)
        guard let input else { return }
        // Reading a long 4K video takes a moment; skip files only passed over.
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        do {
            if let reason = handling.keepRejection(mode: mode, codec: videoCodec, engine: interpolationEngine) {
                onContainer(.unknown)
                finding = .rejected(reason)
                return
            }
            let inspection = try await MediaProcessor().videoInputInspection(
                for: input, handling: handling, containerSettings: containerSettings, slowMotion: slowMotion, cutsRange: cutsRange
            )
            guard !Task.isCancelled else { return }
            onContainer(.found(VideoContainerPlan.selectedContainer(
                settings: containerSettings,
                subtitles: inspection.probe.subtitleTracks.filter { !cutsRange || MediaProcessor.canCutSubtitle($0) },
                attachments: inspection.probe.attachments, slowMotion: slowMotion, codec: videoCodec
            )))
            finding = .conversions(inspection.conversions)
        } catch ProcessorError.invalidMedia(let reason) {
            guard !Task.isCancelled else { return }
            onContainer(.unknown)
            finding = .rejected(reason)
        } catch {
            // Missing tools and unreadable files are reported where they block a run.
            guard !Task.isCancelled else { return }
            onContainer(.unknown)
        }
    }
}
