import Foundation

extension MediaProcessor {
    /// Extract just the selected original frame. Match the native VFR
    /// selection in compare, and tone-map HDR only for the SDR thumbnail.
    package func geometryThumbnail(
        input: URL, probe: MediaProbe, fieldOrder: VideoFieldOrder?, plan: VideoGeometryPlan,
        seconds: Double, ffmpeg: URL
    ) async throws -> Data {
        try checkCancellation()
        let time = seconds.isFinite ? min(max(seconds, 0), max(0, probe.duration.nextDown)) : 0
        let sample = try ComparisonVideoRequest(seconds: time).sample(in: probe.applying(plan))
        let source = Self.comparisonSource(input: input, frame: sample.frame, probe: probe, fieldOrder: fieldOrder,
                                          handling: .init(geometry: plan.geometry), geometry: plan)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-geometry-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let output = root.appendingPathComponent("frame.png")
        let filters = source.filters + ["scale=w='min(720,iw)':h='min(540,ih)':force_original_aspect_ratio=decrease", "setsar=1"]
        try await runner.run(executable: ffmpeg, arguments: ["-nostdin", "-v", "error"] + source.input
            + ["-vf", filters.joined(separator: ","), "-frames:v", "1", "-fps_mode", "passthrough",
               "-map_metadata", "-1", "-update", "1", output.path], maximumCapturedOutputBytes: 65536)
        try checkCancellation()
        return try Data(contentsOf: output)
    }

    /// Use the production seek, deinterlacing and frame grid for the left
    /// clip. Disable automatic display transforms on this private proxy.
    package func makeGeometrySample(input: URL, plan: VideoSamplePlan, ffmpeg: URL, output: URL) async throws {
        guard let probe = plan.originalProbe, let geometry = plan.geometry else { throw ProcessorError.noFrames }
        let window = try plan.range.window(in: probe)
        let chunk = VideoChunkFrameRange(index: 0, firstFrame: window?.firstFrame ?? 0, frameCount: window?.frameCount)
        let order = plan.deinterlace == .automatic ? try await detectedFieldOrder(input, probe: probe, ffmpeg: ffmpeg) : nil
        let source = Self.videoExtractionSource(input: input, chunk: chunk, probe: probe, fieldOrder: order,
            handling: .init(deinterlace: plan.deinterlace, geometry: geometry.geometry), allowHardwareDecoding: false,
            geometry: geometry)
        // Use the same discrete source-frame clock as the rawvideo path.
        // Carrying the input time base through MP4 can shift the first
        // presentation interval, particularly for a low frame rate.
        let rate = Self.frameRateArgument(probe.fps)
        let count = max(1, Int((plan.sourceDuration * probe.fps).rounded()))
        let filters = source.filters + ["settb=expr=1/(\(rate))", "setpts=N",
            "scale=w='min(1920,iw)':h='min(1080,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2:out_color_matrix=bt709"]
        let args = ["-v", "error", "-nostdin", "-display_rotation:v:\(probe.source.streamOrdinal)", "0"]
            + source.input + ["-an", "-vf", filters.joined(separator: ","), "-frames:v", String(count)]
            + ["-map_metadata", "-1", "-r", rate, "-fps_mode", "passthrough", "-c:v", "libx264", "-bf", "0", "-threads", "2",
               "-preset", "veryfast", "-crf", "13", "-pix_fmt", "yuv420p", "-colorspace", "bt709", output.path]
        try await runner.run(executable: ffmpeg, arguments: args, maximumCapturedOutputBytes: 65536)
        try checkCancellation()
    }
}
