import Foundation
import ImageIO

public enum TaskMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case imageUpscale
    case videoUpscale
    case videoInterpolate
    case videoEnhance

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .imageUpscale: return "图片超分"
        case .videoUpscale: return "视频超分"
        case .videoInterpolate: return "视频补帧"
        case .videoEnhance: return "超分并补帧"
        }
    }

    public var shortDescription: String {
        switch self {
        case .imageUpscale: return "提升图片分辨率与细节"
        case .videoUpscale: return "逐帧增强并重新合成视频"
        case .videoInterpolate: return "使用 RIFE 提高视频流畅度"
        case .videoEnhance: return "先超分，再补帧"
        }
    }

    public var expectsImages: Bool { self == .imageUpscale }
    public var performsUpscale: Bool { self != .videoInterpolate }
    public var performsInterpolation: Bool { self == .videoInterpolate || self == .videoEnhance }
}

public enum ImageProcessingEngine: String, CaseIterable, Codable, Identifiable, Sendable {
    case faithful
    case generative

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .faithful: return "忠实超分（推荐）"
        case .generative: return "生成式重绘（实验）"
        }
    }

    public var summary: String {
        switch self {
        case .faithful:
            return "尽量保持人物、文字和原始结构；支持图片与视频、2x–4x。"
        case .generative:
            return "VOSR 一步生成新纹理，感知细节更强，但可能改变五官、文字和物体结构；仅图片 4x。"
        }
    }
}

public enum GenerativeColorAlignment: String, CaseIterable, Codable, Identifiable, Sendable {
    case adaptive
    case none

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .adaptive: return "自适应校色（推荐）"
        case .none: return "保留模型色彩"
        }
    }
}

public enum UpscaleModel: String, CaseIterable, Codable, Identifiable, Sendable {
    case general = "realesrgan-x4plus"
    case fidelity = "realesrnet-x4plus"
    case photoFast = "photo-fast"
    case anime = "realesr-animevideov3"
    case animeDetailed = "realesrgan-x4plus-anime"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: return "照片增强（锐利）"
        case .fidelity: return "照片保真（自然）"
        case .photoFast: return "照片快速（轻量）"
        case .anime: return "动漫视频（快速）"
        case .animeDetailed: return "动漫插画（细节）"
        }
    }

    public var summary: String {
        switch self {
        case .general: return "真实照片：强化纹理与锐度，观感更鲜明"
        case .fidelity: return "人像与写实照片：减少纹理臆造，结果更自然"
        case .photoFast: return "快速放大照片，2× 使用 SPAN 轻量写真模型，3× 和 4× 使用轻量照片模型"
        case .anime: return "动画视频：速度最快，适合连续帧"
        case .animeDetailed: return "漫画、AI 插画首选：保留线稿、网点和边缘细节"
        }
    }

    /// The x4plus models only have native 4x weights. Passing 2 or 3 directly
    /// to the ncnn frontend produces a grid of independently zoomed tiles.
    /// AnimeVideo-v3 ships dedicated weights for every supported scale.
    public func inferenceScale(for requestedScale: Int) -> Int {
        switch self {
        case .anime: return requestedScale
        case .photoFast, .fidelity: return requestedScale == 2 ? 2 : 4
        case .general, .animeDetailed: return 4
        }
    }

    public func engineModelName(forInferenceScale scale: Int) -> String {
        switch self {
        case .photoFast: return scale == 2 ? "realesrgan-x2plus" : "realesr-general-wdn-x4v3"
        case .fidelity: return scale == 2 ? "realesrgan-x2plus" : rawValue
        case .general, .anime, .animeDetailed: return rawValue
        }
    }

    public func coreMLModelName(forInferenceScale scale: Int) -> String {
        switch self {
        case .photoFast where scale == 2: return "span-photo-x2"
        case .anime: return "\(rawValue)-x\(scale)"
        default: return engineModelName(forInferenceScale: scale)
        }
    }

    public var coreMLModelFilenames: [String] {
        Set((2...4).map { inferenceScale(for: $0) }).sorted().map {
            coreMLModelName(forInferenceScale: $0) + ".mlmodelc"
        }
    }

    public func isCoreMLAvailable(in directory: URL) -> Bool {
        coreMLModelFilenames.allSatisfy { Self.hasModelDirectory(directory.appendingPathComponent($0)) }
    }

    fileprivate static func hasModelDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    public var requiredModelFilenames: [String] {
        switch self {
        case .photoFast:
            return ["realesrgan-x2plus.bin", "realesrgan-x2plus.param",
                    "realesr-general-wdn-x4v3.bin", "realesr-general-wdn-x4v3.param"]
        case .anime:
            return [2, 3, 4].flatMap { scale in
                ["realesr-animevideov3-x\(scale).param", "realesr-animevideov3-x\(scale).bin"]
            }
        case .fidelity:
            return ["realesrgan-x2plus.param", "realesrgan-x2plus.bin", "\(rawValue).param", "\(rawValue).bin"]
        case .general, .animeDetailed:
            return ["\(rawValue).param", "\(rawValue).bin"]
        }
    }

    public func isAvailable(in modelDirectory: URL) -> Bool {
        requiredModelFilenames.allSatisfy {
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }
    }
}

public enum VideoCodec: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic
    case hevc
    case h264
    case hevc10
    case prores422
    case prores422HQ = "prores422hq"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: return "自动（推荐）"
        case .hevc: return "HEVC / H.265"
        case .h264: return "H.264（兼容优先）"
        case .hevc10: return "HEVC 10 位（渐变更平滑）"
        case .prores422: return "ProRes 422（剪辑用）"
        case .prores422HQ: return "ProRes 422 HQ（剪辑用，文件很大）"
        }
    }
}

public enum VideoQuality: String, CaseIterable, Codable, Identifiable, Sendable {
    case compact
    case balanced
    case high

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .compact: return "节省空间"
        case .balanced: return "均衡"
        case .high: return "高质量"
        }
    }

    public var audioBitrate: String {
        switch self {
        case .compact: return "160k"
        case .balanced: return "192k"
        case .high: return "256k"
        }
    }
}

public enum ImageOutputFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case png, heic, jpeg, webp, avif, tiff
    case jpegXL = "jpegxl"

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .png: "PNG（无损）"
        case .heic: "HEIC（高效）"
        case .jpeg: "JPEG（兼容）"
        case .webp: "WebP（静态）"
        case .avif: "AVIF（高效）"
        case .jpegXL: "JPEG XL（高效）"
        case .tiff: "TIFF（16 位，无损）"
        }
    }
    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .jpegXL: "jxl"
        case .tiff: "tif"
        default: rawValue
        }
    }
    public var typeIdentifier: String {
        switch self {
        case .jpegXL: return "public.jpeg-xl"
        case .webp: return "org.webmproject.webp"
        case .tiff: return "public.tiff"
        default: return "public.\(rawValue)"
        }
    }
    public var isLossy: Bool { ![.png, .tiff].contains(self) }
    public var supportsLosslessOption: Bool { self == .webp || self == .jpegXL }
    package var usesFFmpeg: Bool { self == .webp || self == .jpegXL }
    public var supportsAlpha: Bool { self != .jpeg }

    /// FFmpeg writes static WebP and JPEG XL. ImageIO must still be able to
    /// decode the result for the same integrity gate as the system codecs.
    public static let available: [ImageOutputFormat] = {
        let readable = CGImageSourceCopyTypeIdentifiers() as? [String] ?? []
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return allCases.filter {
            readable.contains($0.typeIdentifier) && ($0.usesFFmpeg || writable.contains($0.typeIdentifier))
        }
    }()
    public var isAvailable: Bool { Self.available.contains(self) }

    public static func supportedFormats(typeIdentifiers: [String]) -> [ImageOutputFormat] {
        allCases.filter { typeIdentifiers.contains($0.typeIdentifier) }
    }

    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .png
    }
}

public enum ImageOutputQuality: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard, high, maximum

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .standard: "标准"
        case .high: "高"
        case .maximum: "最高"
        }
    }
    public var compressionQuality: Double {
        switch self {
        case .standard: 0.8
        case .high: 0.9
        case .maximum: 0.97
        }
    }
    public var percent: Int { Int((compressionQuality * 100).rounded()) }
    public init(from decoder: any Decoder) throws {
        self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .high
    }
}

public enum ImageColorSpace: String, CaseIterable, Codable, Identifiable, Sendable {
    case source
    case sRGB = "srgb"

    public var id: String { rawValue }
    public var title: String { self == .source ? "跟随原图" : "sRGB（兼容）" }
}

public struct ProcessingOptions: Codable, Sendable, Equatable {
    public var imageEngine: ImageProcessingEngine
    public var imageOutputSizing: ImageOutputSizing
    public var imageOutputFormat: ImageOutputFormat
    public var imageOutputQuality: ImageOutputQuality
    public var imageCompression: ImageCompression
    /// The container for animations; nil keeps the one of each input.
    public var animatedImageFormat: AnimatedImage.Format?
    public var scale: Int
    public var interpolationFactor: Int
    /// Interpolation backend, target-rate, and slow-motion settings. Kept in
    /// one Codable value so adding options does not alter old records.
    public var interpolationSettings: InterpolationSettings
    public var model: UpscaleModel
    /// Name of a model imported into the private custom-models registry.
    /// Nil preserves the built-in model selected by `model`.
    public var customModelName: String?
    /// Per-task resolved model snapshot. This is intentionally not persisted.
    var resolvedCurrentModelStorage: CurrentUpscaleModel?
    public var tileSize: Int
    public var outputDirectory: URL?
    public var chunkStorageLimitGB: Double
    public var useTTA: Bool
    public var videoCodec: VideoCodec
    public var videoQuality: VideoQuality
    public var preserveMetadata: Bool
    /// Image capture metadata is retained when enabled. Video metadata keeps its legacy behavior.
    public var preserveLocation: Bool
    public var imageColorSpace: ImageColorSpace
    public var videoContainerSettings: VideoContainerSettings
    public var generativeSeed: Int
    public var generativeColorAlignment: GenerativeColorAlignment
    /// 1 keeps the existing AI output; 0 uses only interpolation of the source.
    public var imageAIStrength: Double
    public var photoAdjustments: PhotoAdjustments
    public var protectImageText: Bool
    public var protectImageFaces: Bool
    public var imageProtectionFeatherRadius: Int
    public var imageProtectionSelections: [ImageProtectionSelection]
    public var outputNaming: OutputNaming
    public var videoInputHandling: VideoInputHandling
    /// The part of each video to process, by file. Image tasks ignore them.
    public var videoRangeSelections: [VideoRangeSelection]
    /// Keep encoded video segments after an interruption so a later identical run can resume.
    public var resumeVideoSegments: Bool

    public init(
        imageEngine: ImageProcessingEngine = .faithful,
        imageOutputSizing: ImageOutputSizing = .scale,
        imageOutputFormat: ImageOutputFormat = .png,
        imageOutputQuality: ImageOutputQuality = .high,
        imageCompression: ImageCompression = .init(),
        scale: Int = 2,
        interpolationFactor: Int = 2,
        interpolationSettings: InterpolationSettings = InterpolationSettings(),
        model: UpscaleModel = .general,
        customModelName: String? = nil,
        tileSize: Int = 0,
        outputDirectory: URL? = nil,
        chunkStorageLimitGB: Double = 6,
        useTTA: Bool = false,
        videoCodec: VideoCodec = .automatic,
        videoQuality: VideoQuality = .balanced,
        preserveMetadata: Bool = true,
        preserveLocation: Bool = false,
        imageColorSpace: ImageColorSpace = .source,
        videoContainerSettings: VideoContainerSettings = VideoContainerSettings(),
        generativeSeed: Int = 42,
        generativeColorAlignment: GenerativeColorAlignment = .adaptive,
        imageAIStrength: Double = 1,
        photoAdjustments: PhotoAdjustments = PhotoAdjustments(),
        protectImageText: Bool = false,
        protectImageFaces: Bool = false,
        imageProtectionFeatherRadius: Int = 4,
        imageProtectionSelections: [ImageProtectionSelection] = [],
        outputNaming: OutputNaming = OutputNaming(),
        videoInputHandling: VideoInputHandling = VideoInputHandling(),
        videoRangeSelections: [VideoRangeSelection] = [],
        animatedImageFormat: AnimatedImage.Format? = nil,
        resumeVideoSegments: Bool = false
    ) {
        self.imageEngine = imageEngine
        self.imageOutputSizing = imageOutputSizing
        self.imageOutputFormat = imageOutputFormat
        self.imageOutputQuality = imageOutputQuality
        self.imageCompression = imageCompression
        self.scale = scale
        self.interpolationFactor = interpolationFactor
        self.interpolationSettings = interpolationSettings
        self.model = model
        self.customModelName = customModelName
        self.resolvedCurrentModelStorage = nil
        self.tileSize = tileSize
        self.outputDirectory = outputDirectory
        self.chunkStorageLimitGB = chunkStorageLimitGB
        self.useTTA = useTTA
        self.videoCodec = videoCodec
        self.videoQuality = videoQuality
        self.preserveMetadata = preserveMetadata
        self.preserveLocation = preserveLocation
        self.imageColorSpace = imageColorSpace
        self.videoContainerSettings = videoContainerSettings
        self.generativeSeed = generativeSeed
        self.generativeColorAlignment = generativeColorAlignment
        self.imageAIStrength = imageAIStrength
        self.photoAdjustments = photoAdjustments
        self.protectImageText = protectImageText
        self.protectImageFaces = protectImageFaces
        self.imageProtectionFeatherRadius = imageProtectionFeatherRadius
        self.imageProtectionSelections = imageProtectionSelections
        self.outputNaming = outputNaming
        self.videoInputHandling = videoInputHandling
        self.videoRangeSelections = videoRangeSelections
        self.animatedImageFormat = animatedImageFormat
        self.resumeVideoSegments = resumeVideoSegments
    }

    public func validationIssue(
        for mode: TaskMode,
        inputs: [URL]? = nil,
        availableImageFormats: [ImageOutputFormat] = ImageOutputFormat.available
    ) -> String? {
        if mode == .imageUpscale {
            if let issue = photoAdjustments.validationIssue { return issue }
            if photoAdjustments.isActive, imageEngine != .faithful {
                return "照片调整和裁切仅适用于忠实超分，请关闭照片调整或切换引擎"
            }
            if photoAdjustments.crop.isActive, case .display = imageOutputSizing {
                return "画幅裁切与适配显示器不能同时使用，请改用倍率或指定像素"
            }
            if imageOutputSizing != .scale, protectImageFaces {
                return "自动保护人脸需要按倍率输出，请改用倍率或关闭人脸保护"
            }
            switch imageOutputSizing {
            case .display(let target, _):
                guard target.isValid else { return "目标显示器尺寸必须在 1–32768 像素之间" }
                guard imageEngine == .faithful else { return "适配显示器目前仅支持忠实超分" }
                if hasDisplaySizingConflict(for: inputs) { return "适配显示器暂不能与低 AI 感预设或文字保护同时使用" }
            case .longEdge(let value), .shortEdge(let value), .width(let value), .height(let value):
                guard (1...32768).contains(value) else { return "目标尺寸必须在 1–32768 像素之间" }
                guard imageEngine == .faithful else { return "自定义尺寸目前仅支持忠实超分" }
                if hasDisplaySizingConflict(for: inputs) { return "自定义尺寸暂不能与低 AI 感预设或文字保护同时使用" }
            case .scale: break
            }
        }
        if mode == .imageUpscale, imageOutputFormat == .avif, !availableImageFormats.contains(.avif) {
            return "此 Mac 不支持 AVIF 编码，请改选 HEIC 或 PNG"
        }
        if mode == .imageUpscale, imageOutputFormat == .webp, !availableImageFormats.contains(.webp) {
            return "此 Mac 无法验证 WebP 成品，请改选 PNG"
        }
        if mode == .imageUpscale, let issue = imageCompressionIssue {
            return issue
        }
        if mode == .imageUpscale, imageOutputFormat == .jpegXL, !availableImageFormats.contains(.jpegXL) {
            return "JPEG XL 需要 macOS 14 或更新版本，请改选 HEIC 或 PNG"
        }
        if mode == .imageUpscale, imageOutputFormat == .tiff, !availableImageFormats.contains(.tiff) {
            return "此 Mac 不支持 TIFF 编码，请改选 PNG"
        }
        if !mode.expectsImages, (videoCodec == .prores422 || videoCodec == .prores422HQ), videoContainerSettings.container == .mp4 {
            return "ProRes 成品不能使用 MP4 容器，请改用 MOV 或 MKV"
        }
        if mode == .imageUpscale && imageEngine == .faithful {
            guard imageAIStrength.isFinite, (0...1).contains(imageAIStrength) else {
                return "AI 增强强度必须在 0%–100% 之间"
            }
            guard PhotoFidelityProcessor.featherRange.contains(imageProtectionFeatherRadius) else {
                return "保护区羽化半径必须是 0–64 个输出像素"
            }
            guard imageProtectionSelections.count <= 128,
                  Set(imageProtectionSelections.map { $0.input.standardizedFileURL }).count == imageProtectionSelections.count,
                  imageProtectionSelections.allSatisfy({
                      $0.input.isFileURL && $0.rectangles.count <= 32 && $0.rectangles.allSatisfy(\.isValid) &&
                      Set($0.rectangles.map(\.id)).count == $0.rectangles.count &&
                      ($0.rectangles.isEmpty || ($0.sourceSHA256.count == 64 && $0.sourceSHA256.allSatisfy { $0.isHexDigit }))
                  }) else {
                return "文字保护框无效或过多，请重新框选"
            }
        }
        if usesGenerativeImageEngine(for: mode) {
            if !(0...999_999).contains(generativeSeed) { return "生成式随机种子必须在 0–999999 之间" }
            // The generative pipeline is intrinsically 4x. `scale`, `tileSize`,
            // and `useTTA` remain untouched so switching engines never destroys
            // the user's faithful-upscale settings.
            return nil
        }
        if mode.performsUpscale {
            let nativeScale = currentModel.inferenceScale(for: scale)
            let allowsOne = currentModel.isCustom && nativeScale == 1
            let allowedScales = allowsOne ? [1, 2, 3, 4] : [2, 3, 4]
            if !allowedScales.contains(scale) {
                return allowsOne ? "1× 只对原生 1× 自定义模型开放" : "超分倍率必须是 2x、3x 或 4x"
            }
        }
        if mode.performsInterpolation && ![2, 4].contains(interpolationFactor) {
            return "补帧倍率必须是 2x 或 4x"
        }
        if !mode.expectsImages, let issue = videoInputHandling.geometry.validationIssue { return issue }
        if let issue = interpolationSettings.validationIssue(for: mode) { return issue }
        if tileSize != 0 && tileSize < 32 {
            return "显存分块必须为自动或至少 32"
        }
        if !mode.expectsImages, !videoRangeSelections.isEmpty {
            guard videoRangeSelections.count <= Self.maximumVideoRangeSelections,
                  videoRangeSelections.allSatisfy({ $0.input.isFileURL }),
                  Set(videoRangeSelections.map(\.input.standardizedFileURL)).count == videoRangeSelections.count else {
                return "视频处理范围重复或过多，请重新标记"
            }
            for item in videoRangeSelections {
                if let reason = VideoRangeSelection.issue(item.ranges) { return reason }
            }
        }
        if !mode.expectsImages && !(1...64).contains(chunkStorageLimitGB) {
            return "每段临时空间上限必须在 1–64 GB 之间"
        }
        return nil
    }

    public func usesGenerativeImageEngine(for mode: TaskMode) -> Bool {
        mode == .imageUpscale && imageEngine == .generative
    }

    public enum CodingKeys: String, CodingKey, CaseIterable {
        case imageOutputSizing, imageOutputFormat, imageOutputQuality, imageCompression, animatedImageFormat
        case imageEngine, scale, interpolationFactor, interpolationSettings, model, customModelName, tileSize, outputDirectory
        case chunkStorageLimitGB, useTTA, videoCodec, videoQuality, preserveMetadata, preserveLocation, imageColorSpace, videoContainerSettings
        case generativeSeed, generativeColorAlignment
        case imageAIStrength, photoAdjustments, protectImageText, protectImageFaces, imageProtectionFeatherRadius
        case imageProtectionSelections, outputNaming
        case videoInputHandling, videoRangeSelections
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        imageOutputSizing = (try? values.decodeIfPresent(ImageOutputSizing.self, forKey: .imageOutputSizing)) ?? .scale
        imageOutputFormat = try values.decodeIfPresent(ImageOutputFormat.self, forKey: .imageOutputFormat) ?? .png
        imageOutputQuality = try values.decodeIfPresent(ImageOutputQuality.self, forKey: .imageOutputQuality) ?? .high
        imageCompression = try values.decodeIfPresent(ImageCompression.self, forKey: .imageCompression) ?? .init()
        animatedImageFormat = (try? values.decodeIfPresent(AnimatedImage.Format.self, forKey: .animatedImageFormat)) ?? nil
        imageEngine = try values.decodeIfPresent(ImageProcessingEngine.self, forKey: .imageEngine) ?? .faithful
        scale = try values.decodeIfPresent(Int.self, forKey: .scale) ?? 2
        interpolationFactor = try values.decodeIfPresent(Int.self, forKey: .interpolationFactor) ?? 2
        interpolationSettings = try values.decodeIfPresent(InterpolationSettings.self, forKey: .interpolationSettings) ?? InterpolationSettings()
        model = try values.decodeIfPresent(UpscaleModel.self, forKey: .model) ?? .general
        customModelName = try values.decodeIfPresent(String.self, forKey: .customModelName)
        tileSize = try values.decodeIfPresent(Int.self, forKey: .tileSize) ?? 0
        outputDirectory = try values.decodeIfPresent(URL.self, forKey: .outputDirectory)
        chunkStorageLimitGB = try values.decodeIfPresent(Double.self, forKey: .chunkStorageLimitGB) ?? 6
        useTTA = try values.decodeIfPresent(Bool.self, forKey: .useTTA) ?? false
        videoCodec = try values.decodeIfPresent(VideoCodec.self, forKey: .videoCodec) ?? .automatic
        videoQuality = try values.decodeIfPresent(VideoQuality.self, forKey: .videoQuality) ?? .balanced
        preserveMetadata = try values.decodeIfPresent(Bool.self, forKey: .preserveMetadata) ?? true
        preserveLocation = try values.decodeIfPresent(Bool.self, forKey: .preserveLocation) ?? false
        imageColorSpace = try values.decodeIfPresent(ImageColorSpace.self, forKey: .imageColorSpace) ?? .source
        videoContainerSettings = try values.decodeIfPresent(VideoContainerSettings.self, forKey: .videoContainerSettings) ?? VideoContainerSettings()
        generativeSeed = try values.decodeIfPresent(Int.self, forKey: .generativeSeed) ?? 42
        generativeColorAlignment = try values.decodeIfPresent(GenerativeColorAlignment.self, forKey: .generativeColorAlignment) ?? .adaptive
        // Old settings and recovery recipes must retain their original output.
        imageAIStrength = try values.decodeIfPresent(Double.self, forKey: .imageAIStrength) ?? 1
        photoAdjustments = try values.decodeIfPresent(PhotoAdjustments.self, forKey: .photoAdjustments) ?? PhotoAdjustments()
        if let issue = photoAdjustments.validationIssue {
            throw DecodingError.dataCorruptedError(forKey: .photoAdjustments, in: values, debugDescription: issue)
        }
        protectImageText = try values.decodeIfPresent(Bool.self, forKey: .protectImageText) ?? false
        protectImageFaces = try values.decodeIfPresent(Bool.self, forKey: .protectImageFaces) ?? false
        imageProtectionFeatherRadius = try values.decodeIfPresent(Int.self, forKey: .imageProtectionFeatherRadius) ?? 4
        imageProtectionSelections = try values.decodeIfPresent([ImageProtectionSelection].self, forKey: .imageProtectionSelections) ?? []
        outputNaming = try values.decodeIfPresent(OutputNaming.self, forKey: .outputNaming) ?? OutputNaming()
        videoInputHandling = try values.decodeIfPresent(VideoInputHandling.self, forKey: .videoInputHandling) ?? VideoInputHandling()
        videoRangeSelections = (try values.decodeIfPresent([VideoRangeSelection].self, forKey: .videoRangeSelections) ?? [])
            .suffix(Self.maximumVideoRangeSelections)
        resumeVideoSegments = false
    }

    public func requiresPhotoFidelityProcessing(for input: URL) -> Bool {
        imageEngine == .faithful && (photoAdjustments.isActive || imageAIStrength < 1 || protectImageText || protectImageFaces ||
            imageProtectionSelections.contains { $0.input.standardizedFileURL == input.standardizedFileURL && !$0.rectangles.isEmpty })
    }
}

public struct ToolchainStatus: Sendable, Equatable {
    public let ffmpeg: URL?
    public let ffprobe: URL?
    public let realESRGAN: URL?
    public let realESRGANModels: URL?
    public let coreMLUpscaleModels: URL?
    public let rife: URL?
    public let rifeModel: URL?
    public let generativeModels: URL?
    /// Registry snapshot captured during tool discovery. UI status methods use
    /// this snapshot and never rescan model files during SwiftUI refreshes.
    public let customModels: [CustomModelRecord]
    public let customModelFilesAvailable: [String: Bool]

    public init(
        ffmpeg: URL?,
        ffprobe: URL?,
        realESRGAN: URL?,
        realESRGANModels: URL?,
        rife: URL?,
        rifeModel: URL?,
        coreMLUpscaleModels: URL? = nil,
        generativeModels: URL? = nil,
        customModels: [CustomModelRecord] = [],
        customModelFilesAvailable: [String: Bool] = [:]
    ) {
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.realESRGAN = realESRGAN
        self.realESRGANModels = realESRGANModels
        self.coreMLUpscaleModels = coreMLUpscaleModels
        self.rife = rife
        self.rifeModel = rifeModel
        self.generativeModels = generativeModels
        self.customModels = customModels
        self.customModelFilesAvailable = customModelFilesAvailable
    }

    public func modelDirectory(for options: ProcessingOptions) -> URL? {
        if let customName = options.customModelName, !customName.isEmpty {
            if let snapshot = options.resolvedCurrentModel,
               case .custom(let record) = snapshot.source {
                return CustomModelStore().directory(for: record)
            }
            guard let record = customModels.first(where: { $0.name == customName || $0.id == customName }),
                  customModelFilesAvailable[record.name] != false else { return nil }
            return CustomModelStore().directory(for: record)
        }
        return realESRGANModels
    }

    public func coreMLModelURL(for options: ProcessingOptions, inferenceScale: Int) -> URL? {
        guard options.customModelName == nil, let coreMLUpscaleModels else { return nil }
        let name = options.model.coreMLModelName(forInferenceScale: inferenceScale)
        let url = coreMLUpscaleModels.appendingPathComponent(name + ".mlmodelc", isDirectory: true)
        return UpscaleModel.hasModelDirectory(url) ? url : nil
    }

    public var coreMLUpscaleReady: Bool {
        guard let coreMLUpscaleModels else { return false }
        return UpscaleModel.allCases.contains { model in
            model.coreMLModelFilenames.contains {
                UpscaleModel.hasModelDirectory(coreMLUpscaleModels.appendingPathComponent($0))
            }
        }
    }

    private var upscaleReady: Bool {
        coreMLUpscaleReady || (realESRGAN != nil && realESRGANModels != nil)
    }

    func upscaleReady(for options: ProcessingOptions) -> Bool {
        let scale = options.model.inferenceScale(for: options.scale)
        return coreMLModelURL(for: options, inferenceScale: scale) != nil
            || (realESRGAN != nil && modelDirectory(for: options) != nil)
    }

    public var imageReady: Bool { ffmpeg != nil && upscaleReady }
    public var videoUpscaleReady: Bool { imageReady && ffprobe != nil }
    public var interpolationReady: Bool { ffmpeg != nil && ffprobe != nil && rife != nil && rifeModel != nil }
    public var generativeImageReady: Bool { generativeModels != nil }

    public func isReady(for mode: TaskMode) -> Bool {
        switch mode {
        case .imageUpscale: return imageReady
        case .videoUpscale: return videoUpscaleReady
        case .videoInterpolate: return interpolationReady
        case .videoEnhance: return videoUpscaleReady && interpolationReady
        }
    }

    public func isReady(for mode: TaskMode, options: ProcessingOptions) -> Bool {
        if options.usesGenerativeImageEngine(for: mode) { return generativeImageReady }
        guard ffmpeg != nil, mode.expectsImages || ffprobe != nil else { return false }
        if mode.performsUpscale && !upscaleReady(for: options) { return false }
        if mode.performsInterpolation {
            return options.interpolationSettings.engine == .system
                ? SystemInterpolationEngineAvailability.isSupported : rife != nil && rifeModel != nil
        }
        return true
    }

    public func missingSummary(for mode: TaskMode, options: ProcessingOptions) -> String {
        if options.usesGenerativeImageEngine(for: mode) {
            return generativeImageReady ? "生成式模型已准备完成" : "缺少：VOSR 生成式模型包"
        }
        var names: [String] = []
        if ffmpeg == nil { names.append("FFmpeg") }
        if !mode.expectsImages && ffprobe == nil { names.append("FFprobe") }
        if mode.performsUpscale && !upscaleReady(for: options) {
            if let custom = options.customModelName, modelDirectory(for: options) == nil {
                names.append("自定义模型“\(custom)”（缺失或文件不完整）")
            } else {
                names.append(options.customModelName == nil ? "Core ML 超分或 Real-ESRGAN" : "Real-ESRGAN")
            }
        }
        if mode.performsInterpolation {
            if options.interpolationSettings.engine == .system {
                if !SystemInterpolationEngineAvailability.isSupported { names.append(SystemInterpolationEngineAvailability.unavailableReason) }
            } else if rife == nil || rifeModel == nil { names.append("RIFE") }
        }
        return names.isEmpty ? "环境已准备完成" : "缺少：" + names.joined(separator: "、")
    }

    public var missingSummary: String {
        var names: [String] = []
        if ffmpeg == nil { names.append("FFmpeg") }
        if ffprobe == nil { names.append("FFprobe") }
        if !upscaleReady { names.append("Core ML 超分或 Real-ESRGAN") }
        if rife == nil || rifeModel == nil { names.append("RIFE") }
        return names.isEmpty ? "环境已准备完成" : "缺少：" + names.joined(separator: "、")
    }
}

public struct VideoCoverArtInfo: Codable, Sendable, Equatable {
    public let streamIndex: Int
    public let mimeType: String
    public let filename: String
    public let isAttachment: Bool
    public var sourceURL: URL?

    public var fileExtension: String {
        switch mimeType.lowercased() {
        case "image/png": "png"
        case "image/webp": "webp"
        default: "jpg"
        }
    }

    public init(streamIndex: Int, mimeType: String = "image/jpeg", filename: String = "cover.jpg", isAttachment: Bool = false, sourceURL: URL? = nil) {
        self.streamIndex = streamIndex; self.mimeType = mimeType; self.filename = filename; self.isAttachment = isAttachment; self.sourceURL = sourceURL
    }
}

public struct MediaProbe: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let fps: Double
    public let duration: Double
    public let frameCount: Int
    public let frameCountIsReported: Bool
    public let audioStreamCount: Int
    public let videoStartTime: Double
    /// FFmpeg measures input `-ss` from this point; an audio track primed
    /// before the first video frame moves it below `videoStartTime`.
    public let containerStartTime: Double
    public let audioStreamDurations: [Double]
    /// Zero-based tracks whose duration came from the container or video.
    public let estimatedAudioDurationIndices: Set<Int>
    public let audioStreamStartTimes: [Double]
    public let audioStreamCodecs: [String]
    public let subtitleTracks: [VideoSubtitleTrack]
    public let attachments: [VideoAttachmentInfo]
    public let coverArts: [VideoCoverArtInfo]
    public let chapterCount: Int
    public let videoHasClosedCaptions: Bool
    /// Orientation, pixel shape, fields, colour and timing of the video
    /// stream. `width`, `height` and `fps` above already include them.
    public let source: VideoSourceTraits

    public var hasAudio: Bool { audioStreamCount > 0 }

    public init(
        width: Int,
        height: Int,
        fps: Double,
        duration: Double,
        frameCount: Int,
        audioStreamCount: Int,
        frameCountIsReported: Bool = true,
        videoStartTime: Double = 0,
        containerStartTime: Double = 0,
        audioStreamDurations: [Double] = [],
        audioStreamStartTimes: [Double] = [],
        audioStreamCodecs: [String] = [],
        subtitleTracks: [VideoSubtitleTrack] = [],
        attachments: [VideoAttachmentInfo] = [],
        coverArts: [VideoCoverArtInfo] = [],
        chapterCount: Int = 0,
        videoHasClosedCaptions: Bool = false,
        estimatedAudioDurationIndices: Set<Int> = [],
        source: VideoSourceTraits = VideoSourceTraits()
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.duration = duration
        self.frameCount = frameCount
        self.frameCountIsReported = frameCountIsReported
        self.audioStreamCount = audioStreamCount
        self.videoStartTime = videoStartTime
        self.containerStartTime = containerStartTime
        self.audioStreamDurations = audioStreamDurations
        self.estimatedAudioDurationIndices = estimatedAudioDurationIndices
        self.audioStreamStartTimes = audioStreamStartTimes
        self.audioStreamCodecs = audioStreamCodecs
        self.subtitleTracks = subtitleTracks
        self.attachments = attachments
        self.coverArts = coverArts
        self.chapterCount = chapterCount
        self.videoHasClosedCaptions = videoHasClosedCaptions
        self.source = source
    }
}

public struct ProgressUpdate: Sendable {
    public enum Kind: Sendable {
        case stage
        case log
        case completedFile
        case failedFile
        case workingDirectory
    }

    public let fraction: Double
    public let stage: String
    public let detail: String
    public let kind: Kind
    public let input: URL?
    /// AI upscaling speed measured so far in a video chunk, for calibrating
    /// time estimates on this Mac.
    public let aiCostSample: AIUpscaleCostSample?
    public let videoRange: VideoRangePosition?
    public let videoSegments: VideoSegmentProgress?
    public var finishesInput: Bool {
        kind == .failedFile || (kind == .completedFile && (videoRange?.isLast ?? true))
    }

    public init(
        fraction: Double,
        stage: String,
        detail: String = "",
        kind: Kind = .stage,
        input: URL? = nil,
        aiCostSample: AIUpscaleCostSample? = nil,
        videoRange: VideoRangePosition? = nil,
        videoSegments: VideoSegmentProgress? = nil
    ) {
        self.fraction = min(1, max(0, fraction))
        self.stage = stage
        self.detail = detail
        self.kind = kind
        self.input = input
        self.aiCostSample = aiCostSample
        self.videoRange = videoRange
        self.videoSegments = videoSegments
    }
}

public struct BatchProcessingFailure: Sendable, Equatable {
    public let input: URL
    public let message: String

    public init(input: URL, message: String) {
        self.input = input
        self.message = message
    }

    /// Failures can be resubmitted only while the current mode accepts every
    /// failed input. After a switch between image and video tasks, retrying
    /// would replace that family's queue with files its pipeline rejects.
    public static func retryableInputs(_ failures: [BatchProcessingFailure], for mode: TaskMode) -> [URL]? {
        guard !failures.isEmpty,
              failures.allSatisfy({ SupportedMedia.accepts($0.input, for: mode) }) else { return nil }
        return failures.map(\.input)
    }
}

public struct BatchProcessingCompletion: Sendable, Equatable {
    public let input: URL
    public let output: URL

    public let videoRange: VideoRangePosition?

    public init(input: URL, output: URL, videoRange: VideoRangePosition? = nil) {
        self.input = input
        self.output = output
        self.videoRange = videoRange
    }
}

public struct BatchProcessingReport: Sendable, Equatable {
    public let completions: [BatchProcessingCompletion]
    public var outputs: [URL] { completions.map(\.output) }
    public let failures: [BatchProcessingFailure]

    public init(outputs: [URL], failures: [BatchProcessingFailure]) {
        // Compatibility for callers that only have output URLs. Processing
        // paths always use the paired initializer below.
        self.init(completions: outputs.map { BatchProcessingCompletion(input: $0, output: $0) }, failures: failures)
    }

    public init(completions: [BatchProcessingCompletion], failures: [BatchProcessingFailure]) {
        self.completions = completions
        self.failures = failures
    }

    public var attemptedCount: Int { outputs.count + failures.count }
    public var succeededCount: Int { outputs.count }
    public var failedCount: Int { failures.count }
    public var isCompleteSuccess: Bool { failures.isEmpty }
}

public struct EncoderPreflightSize: Sendable, Equatable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public var description: String { "\(width)×\(height)" }
}

public struct EncoderFallbackRequest: Sendable, Equatable {
    public let requestedCodec: VideoCodec
    public let targetSize: EncoderPreflightSize
    public let failedHardwareChecks: [String]
    public let softwareEncoderTitle: String

    public init(
        requestedCodec: VideoCodec,
        targetSize: EncoderPreflightSize,
        failedHardwareChecks: [String],
        softwareEncoderTitle: String
    ) {
        self.requestedCodec = requestedCodec
        self.targetSize = targetSize
        self.failedHardwareChecks = failedHardwareChecks
        self.softwareEncoderTitle = softwareEncoderTitle
    }
}

public enum ProcessorError: LocalizedError {
    case missingTools(String)
    case unsupportedInput(URL)
    case invalidMedia(String)
    case processFailed(command: String, code: Int32, output: String)
    case cancelled
    case insufficientSpace(requiredGB: Double, availableGB: Double)
    case noFrames
    case invalidOptions(String)
    case outputValidationFailed(String)
    case encoderFallbackDeclined
    /// A recovery checkpoint is part of the task's commit protocol rather
    /// than a failure of one media item. When the associated change is a
    /// completed output, the destination has already been atomically
    /// published and must be folded into the in-memory snapshot before the
    /// task can be resumed.
    case recoveryCheckpointFailed(change: ProcessingSessionChange, detail: String)

    /// Per-file media failures may be isolated so later inputs still run.
    /// Cancellation, an explicitly declined global encoder fallback, and a
    /// recovery checkpoint failure instead invalidate the batch-level control
    /// flow and must escape every per-file catch boundary.
    public var requiresBatchAbort: Bool {
        switch self {
        case .cancelled, .encoderFallbackDeclined, .recoveryCheckpointFailed:
            return true
        case .missingTools, .unsupportedInput, .invalidMedia, .processFailed,
             .insufficientSpace, .noFrames, .invalidOptions, .outputValidationFailed:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case .missingTools(let detail): return "处理环境未准备完成。\(detail)"
        case .unsupportedInput(let url): return "不支持的文件：\(url.lastPathComponent)"
        case .invalidMedia(let detail): return "无法读取媒体信息：\(detail)"
        case .processFailed(let command, let code, let output):
            let tail = output.split(separator: "\n", omittingEmptySubsequences: true).suffix(18).joined(separator: "\n")
            return "工具执行失败（退出码 \(code)）\n\(command)\n\(tail)"
        case .cancelled: return "任务已取消"
        case .insufficientSpace(let required, let available):
            return String(format: "临时空间不足：当前分段约需 %.1f GB，可用 %.1f GB。可续做任务中已经完成的分段会保留，请选择空间更充足的输出磁盘后继续。", required, available)
        case .noFrames: return "没有从视频中提取到可处理的画面"
        case .invalidOptions(let detail): return "处理参数无效：\(detail)"
        case .outputValidationFailed(let detail): return "输出文件校验失败：\(detail)"
        case .encoderFallbackDeclined: return "硬件视频编码未通过预检，已取消本次任务"
        case .recoveryCheckpointFailed(_, let detail):
            return "任务恢复记录无法安全更新：\(detail)"
        }
    }
}

public enum SupportedMedia {
    public static let imageExtensions: Set<String> = Set([
        "jpg", "jpeg", "png", "webp", "heic", "heif", "tif", "tiff", "bmp", "gif", "apng", "avif",
    ] + (readsJPEGXL ? ["jxl"] : [])).union(CameraRAW.extensions)
    /// macOS 13 cannot read JPEG XL.
    static let readsJPEGXL = (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []).contains(ImageOutputFormat.jpegXL.typeIdentifier)
    public static let nativeUpscaleExtensions: Set<String> = ["jpg", "jpeg", "png", "webp"]
    public static let videoExtensions: Set<String> = ["mp4", "mov", "mkv", "avi", "webm", "m4v", "ts", "mts", "m2ts"]

    public static func accepts(_ url: URL, for mode: TaskMode) -> Bool {
        let ext = url.pathExtension.lowercased()
        return mode.expectsImages ? imageExtensions.contains(ext) : videoExtensions.contains(ext)
    }
}
