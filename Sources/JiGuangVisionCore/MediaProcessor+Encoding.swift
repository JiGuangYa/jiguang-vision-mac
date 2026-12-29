import CoreGraphics
import Foundation
import ImageIO

// Choosing and checking the video encoder, and its FFmpeg arguments.
extension MediaProcessor {
    struct VideoEncoder {
        enum Backend {
            case hevcVideoToolbox
            case h264VideoToolbox
            case hevc10VideoToolbox
            case proresVideoToolbox
            case hevcSoftware
            case h264Software
            case hevc10Software
            case proresSoftware
        }

        let backend: Backend
        let quality: VideoQuality
        let requestedCodec: VideoCodec
        /// FFmpeg 8 added VideoToolbox's `spatial_aq`; earlier builds reject
        /// the whole command, so it is passed only when the encoder lists it.
        var usesSpatialAQ = false

        var usesHardware: Bool {
            switch backend {
            case .hevcVideoToolbox, .h264VideoToolbox, .hevc10VideoToolbox, .proresVideoToolbox: return true
            case .hevcSoftware, .h264Software, .hevc10Software, .proresSoftware: return false
            }
        }

        var identifier: String {
            switch backend {
            case .hevcVideoToolbox: return "hevc-videotoolbox-\(quality.rawValue)-aq\(usesSpatialAQ ? 1 : 0)"
            case .h264VideoToolbox: return "h264-videotoolbox-\(quality.rawValue)-aq\(usesSpatialAQ ? 1 : 0)"
            case .hevcSoftware: return "hevc-software-\(quality.rawValue)"
            case .h264Software: return "h264-software-\(quality.rawValue)"
            case .hevc10VideoToolbox: return "hevc10-videotoolbox-\(quality.rawValue)-aq\(usesSpatialAQ ? 1 : 0)"
            case .hevc10Software: return "hevc10-software-\(quality.rawValue)"
            case .proresVideoToolbox: return "\(requestedCodec.rawValue)-videotoolbox"
            case .proresSoftware: return "\(requestedCodec.rawValue)-software"
            }
        }

        var title: String {
            switch backend {
            case .hevcVideoToolbox: return "Apple VideoToolbox · HEVC · \(quality.title)"
            case .h264VideoToolbox: return "Apple VideoToolbox · H.264 · \(quality.title)"
            case .hevc10VideoToolbox: return "Apple VideoToolbox · HEVC 10 位"
            case .proresVideoToolbox: return "Apple VideoToolbox · ProRes 422"
            case .hevcSoftware: return "CPU · HEVC · \(quality.title)"
            case .h264Software: return "CPU · H.264 · \(quality.title)"
            case .hevc10Software: return "CPU · HEVC 10 位"
            case .proresSoftware: return "CPU · ProRes 422"
            }
        }

        var isProRes: Bool {
            switch backend { case .proresVideoToolbox, .proresSoftware: return true; default: return false }
        }
        /// ProRes does not go into MP4, not even for a part of the video.
        var segmentExtension: String { isProRes ? "mov" : "mp4" }
        var pixelFormat: String {
            switch backend {
            case .hevc10VideoToolbox, .hevc10Software: return "yuv420p10le"
            case .proresVideoToolbox, .proresSoftware: return "yuv422p10le"
            default: return "yuv420p"
            }
        }

        var arguments: [String] {
            let hardwareQuality: String
            let h264CRF: String
            let hevcCRF: String
            switch quality {
            case .compact:
                hardwareQuality = "55"
                h264CRF = "23"
                hevcCRF = "28"
            case .balanced:
                hardwareQuality = "65"
                h264CRF = "18"
                hevcCRF = "22"
            case .high:
                hardwareQuality = "80"
                h264CRF = "14"
                hevcCRF = "17"
            }

            switch backend {
            case .hevcVideoToolbox:
                return ["-c:v", "hevc_videotoolbox", "-q:v", hardwareQuality, "-tag:v", "hvc1", "-allow_sw", "0"] + (usesSpatialAQ ? ["-spatial_aq", "1"] : [])
            case .h264VideoToolbox:
                return ["-c:v", "h264_videotoolbox", "-q:v", hardwareQuality, "-profile:v", "high", "-allow_sw", "0"] + (usesSpatialAQ ? ["-spatial_aq", "1"] : [])
            case .hevc10VideoToolbox:
                return ["-c:v", "hevc_videotoolbox", "-q:v", hardwareQuality, "-profile:v", "main10", "-tag:v", "hvc1", "-allow_sw", "0"] + (usesSpatialAQ ? ["-spatial_aq", "1"] : [])
            case .proresVideoToolbox:
                return ["-c:v", "prores_videotoolbox", "-profile:v", requestedCodec == .prores422 ? "standard" : "hq", "-allow_sw", "0"]
            case .hevcSoftware:
                return ["-c:v", "libx265", "-preset", "medium", "-crf", hevcCRF, "-tag:v", "hvc1"]
            case .h264Software:
                return ["-c:v", "libx264", "-preset", "medium", "-crf", h264CRF, "-profile:v", "high"]
            case .hevc10Software:
                return ["-c:v", "libx265", "-preset", "medium", "-crf", hevcCRF, "-profile:v", "main10", "-tag:v", "hvc1"]
            case .proresSoftware:
                return ["-c:v", "prores_ks", "-profile:v", requestedCodec == .prores422 ? "2" : "3"]
            }
        }
    }

    struct EncoderSelectionKey: Hashable {
        let width: Int
        let height: Int
        let codec: String
        let quality: String
    }

    /// Scoped to one user-started operation. Reusing a successful selection
    /// avoids launching one or two throwaway FFmpeg processes for every later
    /// video with the same output size and settings, while a new operation still
    /// revalidates current hardware availability.
    final class EncoderSelectionCache {
        var values: [EncoderSelectionKey: VideoEncoder] = [:]
        var videoToolboxSpatialAQ: Bool?
    }

    /// Whether this FFmpeg's VideoToolbox encoders accept `-spatial_aq`,
    /// read once per operation from the encoder help.
    func videoToolboxSupportsSpatialAQ(ffmpeg: URL, selections: EncoderSelectionCache) async -> Bool {
        if let known = selections.videoToolboxSpatialAQ { return known }
        let help = (try? await runner.run(
            executable: ffmpeg,
            arguments: ["-hide_banner", "-h", "encoder=h264_videotoolbox"],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes,
            separatesStandardError: true
        )) ?? ""
        let supported = Self.videoToolboxHelpListsSpatialAQ(help)
        selections.videoToolboxSpatialAQ = supported
        return supported
    }

    public static func videoToolboxHelpListsSpatialAQ(_ help: String) -> Bool {
        help.split(whereSeparator: \.isNewline).contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("-spatial_aq ") }
    }

    func selectEncoder(
        ffmpeg: URL,
        width: Int,
        height: Int,
        workRoot: URL,
        requestedCodec: VideoCodec,
        quality: VideoQuality,
        selections: EncoderSelectionCache,
        fallbackHandler: EncoderFallbackHandler?,
        progress: @escaping ProgressHandler,
        prefersSoftwareHEVC10: Bool = false
    ) async throws -> VideoEncoder {
        let testOutput = workRoot.appendingPathComponent("encoder-test.mov")
        let targetSize = Self.evenEncoderSize(width: width, height: height)
        let selectionKey = EncoderSelectionKey(
            width: targetSize.width,
            height: targetSize.height,
            codec: requestedCodec.rawValue + (prefersSoftwareHEVC10 ? "-software" : ""),
            quality: quality.rawValue
        )
        if let selected = selections.values[selectionKey] {
            progress(ProgressUpdate(
                fraction: 0.018,
                stage: "编码器检查",
                detail: "复用已验证的 \(selected.title) · \(targetSize.description)",
                kind: .log
            ))
            return selected
        }
        let candidates: [VideoEncoder.Backend]
        switch requestedCodec {
        case .automatic:
            candidates = [.hevcVideoToolbox, .h264VideoToolbox, .h264Software]
        case .hevc:
            candidates = [.hevcVideoToolbox, .hevcSoftware]
        case .h264:
            candidates = [.h264VideoToolbox, .h264Software]
        case .hevc10:
            candidates = prefersSoftwareHEVC10 ? [.hevc10Software, .hevc10VideoToolbox] : [.hevc10VideoToolbox, .hevc10Software]
        case .prores422:
            candidates = [.proresVideoToolbox, .proresSoftware]
        case .prores422HQ:
            candidates = [.proresVideoToolbox, .proresSoftware]
        }

        var lastError: Error?
        var failedHardwareChecks: [String] = []
        let spatialAQ = await videoToolboxSupportsSpatialAQ(ffmpeg: ffmpeg, selections: selections)
        for backend in candidates {
            let candidate = VideoEncoder(backend: backend, quality: quality, requestedCodec: requestedCodec, usesSpatialAQ: spatialAQ)
            if !candidate.usesHardware, !failedHardwareChecks.isEmpty, let fallbackHandler {
                // Never ask about a fallback for a run that is already being
                // cancelled; during quit the modal answer would block exit.
                try checkCancellation()
                let request = EncoderFallbackRequest(
                    requestedCodec: requestedCodec,
                    targetSize: targetSize,
                    failedHardwareChecks: failedHardwareChecks,
                    softwareEncoderTitle: candidate.title
                )
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "等待编码回退确认",
                    detail: "Apple 硬件编码未通过目标预检；是否仅本次改用 \(candidate.title)"
                ))
                guard await fallbackHandler(request) else {
                    throw ProcessorError.encoderFallbackDeclined
                }
                try checkCancellation()
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "编码器检查",
                    detail: "用户已确认仅本次改用 \(candidate.title)",
                    kind: .log
                ))
            }

            let preflightSizes = candidate.usesHardware
                ? Self.hardwareEncoderPreflightSizes(targetWidth: targetSize.width, targetHeight: targetSize.height)
                : [targetSize]
            let primarySize = preflightSizes[0]
            do {
                try await runEncoderPreflight(
                    ffmpeg: ffmpeg,
                    encoder: candidate,
                    size: primarySize,
                    output: testOutput
                )
                if candidate.usesHardware {
                    progress(ProgressUpdate(
                        fraction: 0.018,
                        stage: "编码器检查",
                        detail: "\(candidate.title) · \(primarySize.description) 目标预检通过",
                        kind: .log
                    ))
                }
                progress(ProgressUpdate(fraction: 0.018, stage: "编码器检查", detail: "已选择 \(candidate.title)", kind: .log))
                selections.values[selectionKey] = candidate
                return candidate
            } catch {
                // ProcessRunner reports a task cancelled just before launch
                // as CancellationError, which must not count as a failed
                // hardware check.
                try rethrowIfCancelled(error)
                lastError = error
                if candidate.usesHardware {
                    var failedCheck = "\(candidate.title) · \(primarySize.description)"
                    if preflightSizes.count > 1 {
                        let diagnosticSize = preflightSizes[1]
                        do {
                            try await runEncoderPreflight(
                                ffmpeg: ffmpeg,
                                encoder: candidate,
                                size: diagnosticSize,
                                output: testOutput
                            )
                            failedCheck += "（\(diagnosticSize.description) 可用，仅目标尺寸失败）"
                            progress(ProgressUpdate(
                                fraction: 0.018,
                                stage: "编码器检查",
                                detail: "\(candidate.title) · \(diagnosticSize.description) 诊断通过，仅目标尺寸不可用",
                                kind: .log
                            ))
                        } catch {
                            try rethrowIfCancelled(error)
                            failedCheck += "（\(diagnosticSize.description) 同样不可用）"
                            progress(ProgressUpdate(
                                fraction: 0.018,
                                stage: "编码器检查",
                                detail: "\(candidate.title) · \(diagnosticSize.description) 诊断同样失败",
                                kind: .log
                            ))
                        }
                    }
                    failedHardwareChecks.append(failedCheck)
                }
                progress(ProgressUpdate(
                    fraction: 0.018,
                    stage: "编码器检查",
                    detail: "\(candidate.title) · \(primarySize.description) 不可用，尝试后备方案",
                    kind: .log
                ))
            }
        }
        throw lastError ?? ProcessorError.invalidMedia("没有可用的视频编码器")
    }

    func runEncoderPreflight(
        ffmpeg: URL,
        encoder: VideoEncoder,
        size: EncoderPreflightSize,
        output: URL
    ) async throws {
        try checkCancellation()
        defer { try? FileManager.default.removeItem(at: output) }
        _ = try await runner.run(
            executable: ffmpeg,
            arguments: [
                "-hide_banner", "-loglevel", "error", "-y",
                "-f", "lavfi", "-i", "color=black:size=\(size.width)x\(size.height):rate=1",
                "-frames:v", "1",
            ] + encoder.arguments + ["-pix_fmt", encoder.pixelFormat, output.path],
            maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes
        )
    }

    /// The first size is the only check on the normal path. A distinct 720p
    /// size follows only as a failure diagnostic, allowing the UI to distinguish
    /// an unsupported target resolution from a generally unavailable encoder.
    public static func hardwareEncoderPreflightSizes(
        targetWidth: Int,
        targetHeight: Int
    ) -> [EncoderPreflightSize] {
        let baseline = EncoderPreflightSize(width: 1280, height: 720)
        let target = evenEncoderSize(width: targetWidth, height: targetHeight)
        return target == baseline ? [target] : [target, baseline]
    }

    static func evenEncoderSize(width: Int, height: Int) -> EncoderPreflightSize {
        EncoderPreflightSize(
            width: max(2, width / 2 * 2),
            height: max(2, height / 2 * 2)
        )
    }

    func encodeArguments(
        frames: URL, fps: Double, encoder: VideoEncoder, resizeFilter: String? = nil,
        source: VideoSourceTraits = VideoSourceTraits(), output: URL
    ) -> [String] {
        [
            "-hide_banner", "-loglevel", "warning", "-progress", "pipe:1", "-nostats", "-y",
            "-framerate", Self.frameRateArgument(fps),
            "-i", Self.frameSequencePattern(in: frames),
            "-an", "-vf", Self.videoEncodeFilter(resize: resizeFilter, source: source, pixelFormat: encoder.pixelFormat),
        ] + encoder.arguments + ["-pix_fmt", encoder.pixelFormat] + (encoder.isProRes ? [] : ["-movflags", "+faststart"]) + [output.path]
    }

    /// Frames are resized to the requested scale as a separate PNG pass only
    /// when RIFE interpolates them afterwards; otherwise the encoder does it.
    public static func resizesVideoFramesBeforeEncoding(mode: TaskMode, inferenceScale: Int, requestedScale: Int) -> Bool {
        mode.performsUpscale && inferenceScale != requestedScale && mode.performsInterpolation
    }

    /// FFmpeg's setsar defaults to a maximum denominator of 100. Retain
    /// extended SARs as well, including the inverse after a quarter turn.
    static func videoPixelAspectFilter(_ source: VideoSourceTraits) -> String {
        source.hasSquarePixels ? "" : "setsar=\(source.pixelAspectWidth)/\(source.pixelAspectHeight):max=65535,"
    }

    /// The encoder's filter: an optional resize, then even dimensions for
    /// 4:2:0. Frames arrive as RGB, which FFmpeg turns into Rec.601 values
    /// unless told otherwise, and players read untagged HD as Rec.709. Convert
    /// to Rec.709 and say so on every frame. PNG frames also carry no pixel
    /// shape, so it is restored here.
    public static func videoEncodeFilter(resize: String?, source: VideoSourceTraits = VideoSourceTraits(), pixelFormat: String = "yuv420p") -> String {
        let shape = videoPixelAspectFilter(source)
        return (resize.map { "\($0),format=gbrp," } ?? "")
            + "scale=trunc(iw/2)*2:trunc(ih/2)*2:out_color_matrix=bt709:out_range=tv,format=\(pixelFormat),\(shape)"
            + "setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709"
    }
}
