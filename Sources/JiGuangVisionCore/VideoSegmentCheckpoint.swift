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
        rangeWindow: (firstFrame: Int, frameCount: Int, reachesEnd: Bool)? = nil,
        applicationBuild: String? = nil,
        systemVersion: String? = nil
    ) throws -> Self {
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
        let values = try normalized.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isDirectoryKey])
        var directoryFlag = ObjCBool(false)
        _ = FileManager.default.fileExists(atPath: normalized.path, isDirectory: &directoryFlag)
        let isDirectory = values.isDirectory == true || directoryFlag.boolValue
        let size = Int64(values.fileSize ?? 0)
        let modification = values.contentModificationDate?.timeIntervalSince1970 ?? 0
        let digest = isDirectory ? try directoryDigest(of: normalized) : try headTailDigest(of: normalized, size: size)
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
    public let sourceFrameCount: Int?
    public let contextRelativePath: String?
    public let contextSHA256: String?
    public let trailingSceneSignature: InterpolationSceneSignature?
    /// Set when repeated animation pictures were removed: the context file is
    /// this key picture instead of the segment's last picture.
    package let animationKey: AnimationKeyframes.Handover?
    public let encoderIdentifier: String?

    package init(
        index: Int, relativePath: String, frameCount: Int, byteCount: Int64,
        sourceFrameCount: Int? = nil, contextRelativePath: String? = nil,
        contextSHA256: String? = nil, trailingSceneSignature: InterpolationSceneSignature? = nil,
        encoderIdentifier: String? = nil, animationKey: AnimationKeyframes.Handover? = nil
    ) {
        self.index = index
        self.relativePath = relativePath
        self.frameCount = frameCount
        self.byteCount = byteCount
        self.sourceFrameCount = sourceFrameCount
        self.contextRelativePath = contextRelativePath
        self.contextSHA256 = contextSHA256
        self.trailingSceneSignature = trailingSceneSignature
        self.animationKey = animationKey
        self.encoderIdentifier = encoderIdentifier
    }

    private enum CodingKeys: String, CodingKey { case index, relativePath, frameCount, byteCount, sourceFrameCount, contextRelativePath, contextSHA256, trailingSceneSignature, encoderIdentifier, animationKey }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        index = try c.decode(Int.self, forKey: .index)
        relativePath = try c.decode(String.self, forKey: .relativePath)
        frameCount = try c.decode(Int.self, forKey: .frameCount)
        byteCount = try c.decode(Int64.self, forKey: .byteCount)
        sourceFrameCount = try c.decodeIfPresent(Int.self, forKey: .sourceFrameCount)
        contextRelativePath = try c.decodeIfPresent(String.self, forKey: .contextRelativePath)
        contextSHA256 = try c.decodeIfPresent(String.self, forKey: .contextSHA256)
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
        try JSONDecoder().decode(VideoSegmentCheckpoint.self, from: Data(contentsOf: fileURL(in: root)))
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
            .filter { $0.lastPathComponent.hasPrefix(".jgv-video-") }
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
        for root in entries where root.lastPathComponent.hasPrefix(".jgv-video-") {
            if let excludedRoot, root.standardizedFileURL == excludedRoot.standardizedFileURL { continue }
            guard isDirectory(root), let lock = try? AdvisoryFileLock.acquire(at: lockURL(in: root), blocking: false) else { continue }
            defer { lock.release() }
            let loaded = try? load(from: root)
            let belongs: Bool
            if let loaded {
                belongs = loaded.signature.input.path == inputPath
                // The furthest progress of the same task was taken over; what is
                // left without a segment is of no use to anyone.
                if !belongs || (loaded.signature == signature && loaded.completedCount > 0) { continue }
            } else {
                guard let sidecar = try? String(contentsOf: inputURL(in: root), encoding: .utf8), sidecar == inputPath else { continue }
            }
            try? FileManager.default.removeItem(at: root)
        }
    }

    public static func removeRecordsAndFiles(
        after index: Int,
        in root: URL,
        checkpoint: inout VideoSegmentCheckpoint
    ) throws {
        // Never delete a path supplied by a rejected record. A malformed
        // checkpoint can point outside this job or back into a good prefix.
        let segments = root.appendingPathComponent("segments", isDirectory: true)
        let localSegments = isDirectory(segments)
        for position in checkpoint.records.indices.dropFirst(max(0, index)) {
            let stem = String(format: "%05d", position)
            if localSegments {
                for ext in ["mp4", "mov"] {
                    try? FileManager.default.removeItem(at: segments.appendingPathComponent("segment_\(stem).\(ext)"))
                }
            }
            try? FileManager.default.removeItem(at: root.appendingPathComponent("context_\(stem).png"))
        }
        checkpoint.truncate(after: index)
        try save(checkpoint, in: root)
    }

    public static func byteCount(of url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = values.fileSize else { return nil }
        return Int64(size)
    }
}
