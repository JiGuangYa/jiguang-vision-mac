import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runVideoSegmentCheckpointTests(into failures: inout [String]) {
        let signature = VideoSegmentTaskSignature(
            input: .init(path: "/tmp/source.mp4", size: 12, modificationTime: 3, headTailSHA256: "abc"),
            mode: .videoUpscale, scale: 2, model: UpscaleModel.anime.rawValue, tileSize: 0,
            useTTA: false, interpolationFactor: 2, interpolationSettings: InterpolationSettings(),
            videoInputHandling: VideoInputHandling(), rangeFirstFrame: nil, rangeFrameCount: nil, rangeReachesEnd: nil,
            chunkStorageLimitGB: 6, videoCodec: .h264, videoQuality: .balanced,
            framesPerChunk: 600, chunkCount: 3, sourceFrameEstimate: 1700,
            toolchain: [], encoderIdentifier: "h264-software-balanced", applicationBuild: "test", systemVersion: "test"
        )
        var checkpoint = VideoSegmentCheckpoint(signature: signature)
        let scene = InterpolationSceneSignature(rgb: [0.1, 0.2], histogram: [0.3])
        try? checkpoint.append(.init(index: 0, relativePath: "segments/segment_00000.mp4", frameCount: 600, byteCount: 10,
                                     sourceFrameCount: 600, contextRelativePath: "context_00000.png", contextSHA256: "ctx",
                                     trailingSceneSignature: scene, encoderIdentifier: signature.encoderIdentifier))
        try? checkpoint.append(.init(index: 1, relativePath: "segments/segment_00001.mp4", frameCount: 600, byteCount: 11,
                                     sourceFrameCount: 600, trailingSceneSignature: scene, encoderIdentifier: signature.encoderIdentifier))
        check(checkpoint.completedCount == 2 && checkpoint.record(at: 1)?.sourceFrameCount == 600,
              "检查点保存真实源帧数和顺序", into: &failures)
        check(checkpoint.record(at: 0)?.trailingSceneSignature == scene && checkpoint.record(at: 0)?.contextRelativePath == "context_00000.png",
              "检查点保存源画面切镜签名和独立上下文路径", into: &failures)
        checkpoint.truncate(after: 1)
        check(checkpoint.completedCount == 1 && checkpoint.record(at: 1) == nil,
              "检查点从损坏分段起截断后续记录", into: &failures)
        let data = try? JSONEncoder().encode(checkpoint)
        let decoded = data.flatMap { try? JSONDecoder().decode(VideoSegmentCheckpoint.self, from: $0) }
        let legacyJSON = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
        check(legacyJSON.contains("videoInputHandling") && !legacyJSON.contains("geometry")
              && decoded?.signature.geometry == nil && decoded?.signature.videoInputHandling.geometry == .init(),
              "默认视频分段沿用旧签名，未写入画面几何字段", into: &failures)
        check(decoded == checkpoint && decoded?.formatVersion == VideoSegmentCheckpoint.currentFormatVersion,
              "检查点格式可编码并保留版本", into: &failures)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-checkpoint-selftest-\(UUID().uuidString)", isDirectory: true)
        let segmentDirectory = root.appendingPathComponent("segments", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: segmentDirectory, withIntermediateDirectories: true)
            try Data("good".utf8).write(to: segmentDirectory.appendingPathComponent("segment_00000.mp4"))
            try Data("bad".utf8).write(to: segmentDirectory.appendingPathComponent("segment_00001.mp4"))
            var files = VideoSegmentCheckpoint(signature: signature)
            try files.append(.init(index: 0, relativePath: "segments/segment_00000.mp4", frameCount: 1, byteCount: 4))
            try files.append(.init(index: 1, relativePath: "segments/segment_00001.mp4", frameCount: 1, byteCount: 3))
            try VideoSegmentCheckpointStore.save(files, in: root)
            try VideoSegmentCheckpointStore.removeRecordsAndFiles(after: 1, in: root, checkpoint: &files)
            check(files.completedCount == 1
                  && FileManager.default.fileExists(atPath: segmentDirectory.appendingPathComponent("segment_00000.mp4").path)
                  && !FileManager.default.fileExists(atPath: segmentDirectory.appendingPathComponent("segment_00001.mp4").path),
                  "分段校验失败只删除坏段及其后续，保留已验证前缀", into: &failures)
        } catch {
            check(false, "分段校验失败只删除坏段及其后续，保留已验证前缀", into: &failures)
        }
        try? FileManager.default.removeItem(at: root)

        var runtimeOnlyOptions = ProcessingOptions()
        runtimeOnlyOptions.resumeVideoSegments = true
        let runtimeData = try? JSONEncoder().encode(runtimeOnlyOptions)
        let runtimeDecoded = runtimeData.flatMap { try? JSONDecoder().decode(ProcessingOptions.self, from: $0) }
        check(runtimeData.flatMap { String(data: $0, encoding: .utf8) }?.contains("resumeVideoSegments") == false
              && runtimeDecoded?.resumeVideoSegments == false,
              "一次性 --resume 开关不写入持久设置", into: &failures)
        check(MediaProcessor.shouldRetainVideoCheckpoint(for: CancellationError())
              && MediaProcessor.shouldRetainVideoCheckpoint(for: POSIXError(.ENOSPC))
              && MediaProcessor.shouldRetainVideoCheckpoint(for: ProcessorError.processFailed(command: "ffmpeg", code: 1, output: "muxer"))
              && !MediaProcessor.shouldRetainVideoCheckpoint(for: ProcessorError.outputValidationFailed("bad")),
              "取消、磁盘写满和工具失败保留检查点，校验失败按规则处理", into: &failures)

        let signed: Set<String> = ["scale", "interpolationFactor", "interpolationSettings", "model", "customModelName", "tileSize", "chunkStorageLimitGB", "useTTA", "videoCodec", "videoQuality", "videoInputHandling", "videoRangeSelections"]
        let packagingOnly: Set<String> = ["imageOutputSizing", "imageOutputFormat", "imageOutputQuality", "imageCompression", "animatedImageFormat", "imageEngine", "outputDirectory", "preserveMetadata", "preserveLocation", "imageColorSpace", "videoContainerSettings", "generativeSeed", "generativeColorAlignment", "imageAIStrength", "photoAdjustments", "protectImageText", "protectImageFaces", "imageProtectionFeatherRadius", "imageProtectionSelections", "outputNaming"]
        let runtimeOnly: Set<String> = ["resumeVideoSegments"]
        let all = Set(ProcessingOptions.CodingKeys.allCases.map(\.rawValue))
        check(all == signed.union(packagingOnly) && signed.isDisjoint(with: packagingOnly)
              && runtimeOnly == ["resumeVideoSegments"],
              "ProcessingOptions 所有持久化字段均明确归入分段签名或封装无关字段，运行时续做开关明确忽略", into: &failures)
        var changed = signature
        changed = VideoSegmentTaskSignature(
            input: changed.input, mode: changed.mode, scale: changed.scale + 1, model: changed.model,
            tileSize: changed.tileSize, useTTA: changed.useTTA, interpolationFactor: changed.interpolationFactor,
            interpolationSettings: changed.interpolationSettings, videoInputHandling: changed.videoInputHandling,
            rangeFirstFrame: changed.rangeFirstFrame, rangeFrameCount: changed.rangeFrameCount,
            rangeReachesEnd: changed.rangeReachesEnd, chunkStorageLimitGB: changed.chunkStorageLimitGB,
            videoCodec: changed.videoCodec, videoQuality: changed.videoQuality,
            framesPerChunk: changed.framesPerChunk, chunkCount: changed.chunkCount,
            sourceFrameEstimate: changed.sourceFrameEstimate, toolchain: changed.toolchain,
            encoderIdentifier: changed.encoderIdentifier, applicationBuild: changed.applicationBuild,
            systemVersion: changed.systemVersion
        )
        check(changed != signature, "影响画面的设置变化不能复用检查点", into: &failures)
    }
}
