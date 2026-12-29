import CryptoKit
import Darwin
import Foundation

/// The durable identity of a video segment job. Packaging-only settings are
/// intentionally absent because they are applied after all segments exist.
public struct VideoSegmentTaskSignature: Codable, Equatable, Sendable {
    public struct FileFingerprint: Codable, Equatable, Sendable {
        public let path: String
        public let size: Int64
        public let modificationTime: TimeInterval
        public let headTailSHA256: String

        public init(path: String, size: Int64, modificationTime: TimeInterval, headTailSHA256: String) {
            self.path = path
            self.size = size
            self.modificationTime = modificationTime
            self.headTailSHA256 = headTailSHA256
        }
    }

    public let formatVersion: Int
    public let input: FileFingerprint
    public let mode: TaskMode
    public let scale: Int
    public let model: String
    public let tileSize: Int
    public let useTTA: Bool
    public let interpolationFactor: Int
    public let interpolationSettings: InterpolationSettings
    public let videoInputHandling: VideoInputHandling
    public let geometry: VideoGeometryIdentity?
    public let rangeFirstFrame: Int?
    public let rangeFrameCount: Int?
    public let rangeReachesEnd: Bool?
    public let chunkStorageLimitGB: Double
    public let videoCodec: VideoCodec
    public let videoQuality: VideoQuality
    public let framesPerChunk: Int
    public let chunkCount: Int
    public let sourceFrameEstimate: Double
    public let toolchain: [FileFingerprint]
    public let encoderIdentifier: String
    /// Absent on v2 picture sequences and the 16-bit interpolation route.
    /// The Core ML pipe may resample before VT with a different kernel and
    /// reconstructs the preceding anchor instead of reading a context PNG.
    public let coreMLStreamVersion: Int?
    public let applicationBuild: String
    public let systemVersion: String

    public init(
        input: FileFingerprint,
        mode: TaskMode,
        scale: Int,
        model: String,
        tileSize: Int,
        useTTA: Bool,
        interpolationFactor: Int,
        interpolationSettings: InterpolationSettings,
        videoInputHandling: VideoInputHandling,
        geometry: VideoGeometryIdentity? = nil,
        rangeFirstFrame: Int? = nil,
        rangeFrameCount: Int? = nil,
        rangeReachesEnd: Bool? = nil,
        chunkStorageLimitGB: Double = 6,
        videoCodec: VideoCodec,
        videoQuality: VideoQuality,
        framesPerChunk: Int,
        chunkCount: Int,
        sourceFrameEstimate: Double,
        toolchain: [FileFingerprint],
        encoderIdentifier: String = "unknown",
        coreMLStreamVersion: Int? = nil,
        applicationBuild: String,
        systemVersion: String = "unknown"
    ) {
        formatVersion = 2
        self.input = input
        self.mode = mode
        self.scale = scale
        self.model = model
        self.tileSize = tileSize
        self.useTTA = useTTA
        self.interpolationFactor = interpolationFactor
        self.interpolationSettings = interpolationSettings
        self.videoInputHandling = videoInputHandling
        self.geometry = geometry
        self.rangeFirstFrame = rangeFirstFrame
        self.rangeFrameCount = rangeFrameCount
        self.rangeReachesEnd = rangeReachesEnd
        self.chunkStorageLimitGB = chunkStorageLimitGB
        self.videoCodec = videoCodec
        self.videoQuality = videoQuality
        self.framesPerChunk = framesPerChunk
        self.chunkCount = chunkCount
        self.sourceFrameEstimate = sourceFrameEstimate
        self.toolchain = toolchain
        self.encoderIdentifier = encoderIdentifier
        self.coreMLStreamVersion = coreMLStreamVersion
        self.applicationBuild = applicationBuild
        self.systemVersion = systemVersion
    }

    /// Creates a signature without reading decoded frames. The input hash
    /// covers both ends of the file, catching replacement while remaining
    /// bounded for multi-gigabyte videos.
    public static func make(
        input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        plan: (framesPerChunk: Int, chunkCount: Int, sourceFrameEstimate: Double),
        tools: ToolchainStatus,
        encoderIdentifier: String = "unknown",
        streamsCoreML: Bool = false,
        geometry: VideoGeometryIdentity? = nil,
        rangeWindow: (firstFrame: Int, frameCount: Int, reachesEnd: Bool)? = nil,
        applicationBuild: String? = nil,
        systemVersion: String? = nil
    ) throws -> Self {
        guard (options.videoInputHandling.geometry == .init()) == (geometry == nil) else {
            throw ProcessorError.invalidOptions("视频分段需要已确认的画面方向和裁切结果")
        }
        let inputFingerprint = try fingerprint(of: input)
        let range = rangeWindow
        let coreMLModel = mode.performsUpscale
            ? tools.coreMLModelURL(for: options, inferenceScale: options.currentModel.inferenceScale(for: options.scale)) : nil
        let relevantTools: [URL] = [
            tools.ffmpeg, tools.ffprobe, coreMLModel == nil ? tools.realESRGAN : nil,
            coreMLModel ?? tools.modelDirectory(for: options), tools.rife, tools.rifeModel
        ].compactMap { $0 }
        return Self(
            input: inputFingerprint,
            mode: mode,
            scale: options.scale,
            model: options.currentModel.taskIdentifier,
            tileSize: options.tileSize,
            useTTA: options.useTTA,
            interpolationFactor: options.interpolationFactor,
            interpolationSettings: options.interpolationSettings,
            videoInputHandling: options.videoInputHandling,
            geometry: geometry,
            rangeFirstFrame: range?.firstFrame,
            rangeFrameCount: range?.frameCount,
            rangeReachesEnd: range?.reachesEnd,
            chunkStorageLimitGB: options.chunkStorageLimitGB,
            videoCodec: options.videoCodec,
            videoQuality: options.videoQuality,
            framesPerChunk: plan.framesPerChunk,
            chunkCount: plan.chunkCount,
            sourceFrameEstimate: plan.sourceFrameEstimate,
            toolchain: try relevantTools.map(fingerprint(of:)),
            encoderIdentifier: encoderIdentifier,
            coreMLStreamVersion: streamsCoreML ? 1 : nil,
            applicationBuild: applicationBuild ?? Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "development",
            systemVersion: systemVersion ?? ProcessInfo.processInfo.operatingSystemVersionString
        )
    }

    public static func fingerprint(of url: URL) throws -> FileFingerprint {
        let normalized = url.standardizedFileURL
        // Keep the selected path for queue identity but fingerprint what the
        // decoder actually opens, not a symbolic link's short path string.
        let target = normalized.resolvingSymlinksInPath()
        let values = try target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
        var directoryFlag = ObjCBool(false)
        _ = FileManager.default.fileExists(atPath: normalized.path, isDirectory: &directoryFlag)
        let isDirectory = values.isDirectory == true || directoryFlag.boolValue
        let size = Int64(values.fileSize ?? 0)
        let modification = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        let digest = isDirectory ? try directoryDigest(of: target) : try headTailDigest(of: target, size: size)
        return FileFingerprint(path: normalized.path, size: size, modificationTime: modification, headTailSHA256: digest)
    }

    private static func directoryDigest(of url: URL) throws -> String {
        let manager = FileManager.default
        let entries = try manager.subpathsOfDirectory(atPath: url.path).sorted().map { relative in
            let child = url.appendingPathComponent(relative)
            let values = try child.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
            return "\(relative)\t\(values.isDirectory == true ? 1 : 0)\t\(values.fileSize ?? 0)\t\(values.contentModificationDate?.timeIntervalSince1970 ?? 0)\n"
        }.joined()
        return SHA256.hash(data: Data(entries.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func headTailDigest(of url: URL, size: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let sampleSize: UInt64 = 64 * 1024
        let head = try handle.read(upToCount: Int(min(UInt64(max(0, size)), sampleSize))) ?? Data()
        var tail = Data()
        if size > Int64(sampleSize) {
            try handle.seek(toOffset: UInt64(max(0, size - Int64(sampleSize))))
            tail = try handle.read(upToCount: Int(sampleSize)) ?? Data()
        }
        var hasher = SHA256()
        hasher.update(data: head)
        hasher.update(data: tail)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct VideoSegmentCheckpointRecord: Codable, Equatable, Sendable {
    public let index: Int
    public let relativePath: String
    public let frameCount: Int
    public let byteCount: Int64
    public let segmentSHA256: String?
    public let directInterpolation: Bool?
    public let sourceFrameCount: Int?
    public let contextRelativePath: String?
    public let contextSHA256: String?
    public let contextFileSHA256: String?
    public let trailingSceneSignature: InterpolationSceneSignature?
    /// Set when repeated animation pictures were removed: the context file is
    /// this key picture instead of the segment's last picture.
    package let animationKey: AnimationKeyframes.Handover?
    public let encoderIdentifier: String?

    package init(
        index: Int, relativePath: String, frameCount: Int, byteCount: Int64,
        segmentSHA256: String? = nil, directInterpolation: Bool? = nil,
        sourceFrameCount: Int? = nil, contextRelativePath: String? = nil,
        contextSHA256: String? = nil, contextFileSHA256: String? = nil,
        trailingSceneSignature: InterpolationSceneSignature? = nil,
        encoderIdentifier: String? = nil, animationKey: AnimationKeyframes.Handover? = nil
    ) {
        self.index = index
        self.relativePath = relativePath
        self.frameCount = frameCount
        self.byteCount = byteCount
        self.segmentSHA256 = segmentSHA256
        self.directInterpolation = directInterpolation
        self.sourceFrameCount = sourceFrameCount
        self.contextRelativePath = contextRelativePath
        self.contextSHA256 = contextSHA256
        self.contextFileSHA256 = contextFileSHA256
        self.trailingSceneSignature = trailingSceneSignature
        self.animationKey = animationKey
        self.encoderIdentifier = encoderIdentifier
    }

    private enum CodingKeys: String, CodingKey {
        case index, relativePath, frameCount, byteCount, segmentSHA256, directInterpolation, sourceFrameCount
        case contextRelativePath, contextSHA256, contextFileSHA256, trailingSceneSignature, encoderIdentifier, animationKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        relativePath = try c.decode(String.self, forKey: .relativePath)
        frameCount = try c.decode(Int.self, forKey: .frameCount)
        byteCount = try c.decode(Int64.self, forKey: .byteCount)
        segmentSHA256 = try c.decodeIfPresent(String.self, forKey: .segmentSHA256)
        directInterpolation = try c.decodeIfPresent(Bool.self, forKey: .directInterpolation)
        sourceFrameCount = try c.decodeIfPresent(Int.self, forKey: .sourceFrameCount)
        contextRelativePath = try c.decodeIfPresent(String.self, forKey: .contextRelativePath)
        contextSHA256 = try c.decodeIfPresent(String.self, forKey: .contextSHA256)
        contextFileSHA256 = try c.decodeIfPresent(String.self, forKey: .contextFileSHA256)
        trailingSceneSignature = try c.decodeIfPresent(InterpolationSceneSignature.self, forKey: .trailingSceneSignature)
        animationKey = try c.decodeIfPresent(AnimationKeyframes.Handover.self, forKey: .animationKey)
        encoderIdentifier = try c.decodeIfPresent(String.self, forKey: .encoderIdentifier)
    }
}

public struct VideoSegmentCheckpoint: Codable, Equatable, Sendable {
    public static let currentFormatVersion = 2
    public let formatVersion: Int
    public let signature: VideoSegmentTaskSignature
    public private(set) var records: [VideoSegmentCheckpointRecord]

    public init(signature: VideoSegmentTaskSignature, records: [VideoSegmentCheckpointRecord] = []) {
        formatVersion = Self.currentFormatVersion
        self.signature = signature
        self.records = records.sorted { $0.index < $1.index }
    }

    public var completedCount: Int { records.count }

    public mutating func append(_ record: VideoSegmentCheckpointRecord) throws {
        guard record.index == records.count else { return }
        records.append(record)
    }

    public func record(at index: Int) -> VideoSegmentCheckpointRecord? {
        records.first { $0.index == index }
    }

    /// Drops the first invalid record and every later record. Files are removed
    /// by the caller while holding the work-directory lock.
    public mutating func truncate(after index: Int) {
        // A damaged or duplicated stored index must never survive a prefix
        // repair. Only positions before the first rejected record are valid.
        records = Array(records.prefix(max(0, index)))
    }
}

public enum VideoSegmentCheckpointStore {
    public static let fileName = "video-segment-checkpoint.json"
    public static let lockFileName = ".video-segment.lock"
    public static let inputFileName = "video-segment-input.txt"

    public static func fileURL(in root: URL) -> URL {
        root.appendingPathComponent(fileName)
    }

    public static func lockURL(in root: URL) -> URL {
        root.appendingPathComponent(lockFileName)
    }

    public static func inputURL(in root: URL) -> URL {
        root.appendingPathComponent(inputFileName)
    }

    public static func writeInput(_ input: URL, in root: URL) throws {
        try DurableFileSystem.writeAtomically(Data(input.standardizedFileURL.path.utf8), to: inputURL(in: root), temporaryPrefix: ".jgv-segment-input-")
    }

    public static func load(from root: URL) throws -> VideoSegmentCheckpoint {
        let url = fileURL(in: root)
        guard VideoWorkDirectory.regular(url) else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(VideoSegmentCheckpoint.self, from: QueueLocalFile.read(url, limit: 128 * 1024 * 1024))
    }

    static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
        return values.isDirectory == true && values.isSymbolicLink != true
    }

    static func isFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }

    public static func save(_ checkpoint: VideoSegmentCheckpoint, in root: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(checkpoint)
        try DurableFileSystem.writeAtomically(data, to: fileURL(in: root), temporaryPrefix: ".jgv-segment-checkpoint-")
    }

    /// Progress of the same task, the furthest first.
    public static func discover(
        in outputDirectory: URL,
        matching signature: VideoSegmentTaskSignature
    ) -> [(root: URL, checkpoint: VideoSegmentCheckpoint)] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: outputDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: []
        ) else { return [] }
        return entries
            .filter(VideoWorkDirectory.isRoot)
            .compactMap { root in
                guard isDirectory(root), isFile(fileURL(in: root)),
                      let checkpoint = try? load(from: root), checkpoint.signature == signature,
                      checkpoint.formatVersion == VideoSegmentCheckpoint.currentFormatVersion else { return nil }
                return (root, checkpoint)
            }
            .sorted { ($1.checkpoint.completedCount, $0.root.path) < ($0.checkpoint.completedCount, $1.root.path) }
    }

    /// Removes abandoned checkpoints for the same normalized input while
    /// holding each directory lock through the deletion.
    public static func removeMismatched(
        in outputDirectory: URL,
        inputPath: String,
        matching signature: VideoSegmentTaskSignature? = nil,
        excluding excludedRoot: URL? = nil
    ) {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: outputDirectory, includingPropertiesForKeys: nil, options: []) else { return }
        // This legacy sweep is for a single, standalone CLI task only.
        // A GUI task and a multi-range task each own separate directories.
        for root in entries where VideoWorkDirectory.isRoot(root) {
            if let excludedRoot, root.standardizedFileURL == excludedRoot.standardizedFileURL { continue }
            guard let owner = VideoWorkDirectory.owner(root), owner.session == nil, owner.rangeJob == nil,
                  !owner.ledger, owner.input == inputPath, VideoWorkDirectory.markedInput(root) == inputPath,
                  let lock = try? VideoWorkDirectory.acquire(root) else { continue }
            defer { lock.release() }
            if let loaded = try? load(from: root) {
                guard loaded.signature.input.path == inputPath,
                      loaded.signature != signature || loaded.completedCount == 0 else { continue }
            }
            try? VideoWorkDirectory.removeLocked(root)
        }
    }

    public static func removeRecordsAndFiles(
        after index: Int,
        in root: URL,
        checkpoint: inout VideoSegmentCheckpoint
    ) throws {
        let segments = root.appendingPathComponent("segments", isDirectory: true)
        guard VideoWorkDirectory.info(root, kind: S_IFDIR) != nil else { throw CocoaError(.fileReadNoPermission) }
        // An interrupted first segment can leave no segment directory yet.
        // Never traverse a link, even when the stored relative name looks valid.
        let localSegments = VideoWorkDirectory.info(segments, kind: S_IFDIR) != nil
        for (ordinal, record) in checkpoint.records.enumerated() where ordinal >= max(0, index) {
            let number = String(format: "%05d", ordinal)
            if localSegments, ["mp4", "mov"].contains(where: { record.relativePath == "segments/segment_\(number).\($0)" }) {
                let url = root.appendingPathComponent(record.relativePath)
                if VideoWorkDirectory.regular(url) { try FileManager.default.removeItem(at: url) }
            }
            if record.contextRelativePath == "context_\(number).png" {
                let url = root.appendingPathComponent("context_\(number).png")
                if VideoWorkDirectory.regular(url) { try FileManager.default.removeItem(at: url) }
            }
        }
        checkpoint.truncate(after: index)
        try save(checkpoint, in: root)
    }

    static func digest(_ url: URL, check: () throws -> Void) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let part = try handle.read(upToCount: 1024 * 1024), !part.isEmpty {
            try check()
            hash.update(data: part)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func byteCount(of url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize else { return nil }
        return Int64(size)
    }
}
