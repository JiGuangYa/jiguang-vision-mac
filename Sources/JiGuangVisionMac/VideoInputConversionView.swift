import JiGuangVisionCore
import SwiftUI

/// Source inspection is hosted by the form, since an ordinary video has no
/// conversion row on which SwiftUI could reliably run a task.
struct VideoInputConversionView: View, Equatable {
    enum DetectedContainer: Equatable, Sendable {
        case analyzing
        case found(VideoOutputContainer)
        case unknown
    }

    enum Finding: Equatable, Sendable {
        case conversions([String])
        case rejected(String)
    }

    struct Inspection: Equatable, Sendable {
        let container: DetectedContainer
        let finding: Finding?
        var geometry: VideoGeometryPlan? = nil
    }

    struct Request: Equatable, Sendable {
        let input: URL
        let revision: WorkspaceSourceRevision?
        let ffprobe: URL?
        let ffmpeg: URL?
        let handling: VideoInputHandling
        let containerSettings: VideoContainerSettings
        let videoCodec: VideoCodec
        let mode: TaskMode
        let interpolationSettings: InterpolationSettings
        let cutsRange: Bool

        func inspect() async -> Inspection {
            guard let ffprobe, let ffmpeg else { return Inspection(container: .unknown, finding: nil) }
            do {
                let source = try await WorkspaceVideoMetadata.shared.source(for: input, ffprobe: ffprobe, ffmpeg: ffmpeg)
                try Task.checkCancellation()
                let slowMotion = mode.performsInterpolation && interpolationSettings.isSlowMotion
                let options = ProcessingOptions(interpolationSettings: interpolationSettings, videoCodec: videoCodec)
                try MediaProcessor.validateVideoInput(source.probe, handling: handling, planned: (mode, options))
                let geometry = try await VideoGeometryInspection.shared.plan(input: input, probe: source.probe,
                    settings: handling.geometry, ffmpeg: ffmpeg)
                let inspection = MediaProcessor.videoInputInspection(
                    probe: source.probe, fieldOrder: source.fieldOrder, handling: handling, geometry: geometry,
                    containerSettings: containerSettings, slowMotion: slowMotion, cutsRange: cutsRange
                )
                let container = VideoContainerPlan.selectedContainer(
                    settings: containerSettings,
                    subtitles: inspection.probe.subtitleTracks.filter { !cutsRange || MediaProcessor.canCutSubtitle($0) },
                    attachments: inspection.probe.attachments, slowMotion: slowMotion, codec: videoCodec
                )
                return Inspection(container: .found(container), finding: .conversions(inspection.conversions), geometry: geometry)
            } catch ProcessorError.invalidOptions(let reason) {
                return Inspection(container: .unknown, finding: .rejected(reason))
            } catch ProcessorError.invalidMedia(let reason) {
                return Inspection(container: .unknown, finding: .rejected(reason))
            } catch {
                // Missing tools and unreadable files are reported where they block a run.
                return Inspection(container: .unknown, finding: nil)
            }
        }
    }

    let finding: Finding?

    var body: some View {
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
}
