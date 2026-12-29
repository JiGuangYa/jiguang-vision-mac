import Darwin
import Foundation

public enum DiagnosticDisclosure: String, Sendable, Equatable {
    case redacted
    case full
}

public enum DiagnosticToolSource: String, Sendable, Equatable {
    case bundled = "应用内置"
    case system = "系统或包管理器"
    case custom = "自定义位置（路径已隐藏）"
}

public struct DiagnosticToolSummary: Sendable, Equatable {
    public let name: String
    public let isAvailable: Bool
    public let source: DiagnosticToolSource?

    fileprivate init(name: String, isAvailable: Bool, source: DiagnosticToolSource?) {
        self.name = name
        self.isAvailable = isAvailable
        self.source = source
    }
}

public struct DiagnosticMediaSummary: Sendable, Equatable {
    public let anonymousName: String
    public let sizeBand: String

    fileprivate init(anonymousName: String, sizeBand: String) {
        self.anonymousName = anonymousName
        self.sizeBand = sizeBand
    }
}

/// A bounded, path-free description of a logical input batch. Keeping this
/// value after a batch completes lets diagnostics report the attempted count
/// without retaining successful source paths or filenames.
public struct DiagnosticInputSummary: Sendable, Equatable {
    public let totalCount: Int
    public let files: [DiagnosticMediaSummary]

    fileprivate init(totalCount: Int, files: [DiagnosticMediaSummary]) {
        self.totalCount = max(0, totalCount)
        self.files = files
    }
}

public struct DiagnosticFailureSummary: Sendable, Equatable {
    public let safeReason: String
    public let count: Int

    fileprivate init(safeReason: String, count: Int) {
        self.safeReason = safeReason
        self.count = count
    }
}

public struct DiagnosticProcessingSummary: Sendable, Equatable {
    public let imageOutputFormat: ImageOutputFormat
    public let imageOutputQuality: ImageOutputQuality
    public let imageEngine: ImageProcessingEngine
    public let imageOutputSizing: String
    public let scale: Int
    public let interpolationFactor: Int
    public let interpolationEngine: InterpolationEngine
    public let interpolationTarget: InterpolationTargetRate
    public let slowMotionFactor: Int
    public let deduplicateAnimationFrames: Bool
    public let model: UpscaleModel
    public let customModelName: String?
    public let tileSize: Int
    public let usesCustomOutputDirectory: Bool
    public let chunkStorageLimitGB: Double
    public let useTTA: Bool
    public let videoCodec: VideoCodec
    public let videoQuality: VideoQuality
    public let preserveMetadata: Bool
    public let preserveLocation: Bool
    public let imageColorSpace: ImageColorSpace
    public let videoContainer: VideoOutputContainer
    public let preserveSubtitles: Bool
    public let generativeSeed: Int
    public let generativeColorAlignment: GenerativeColorAlignment
    public let videoDenoise: VideoDenoiseLevel
    public let videoDeblock: Bool
    public let videoDeband: Bool

    fileprivate init(options: ProcessingOptions) {
        imageOutputSizing = options.imageOutputSizing.diagnosticSummary
        imageOutputFormat = options.imageOutputFormat
        imageOutputQuality = options.imageOutputQuality
        imageEngine = options.imageEngine
        scale = options.scale
        interpolationFactor = options.interpolationFactor
        interpolationEngine = options.interpolationSettings.engine
        interpolationTarget = options.interpolationSettings.target
        slowMotionFactor = options.interpolationSettings.slowMotionFactor
        deduplicateAnimationFrames = options.interpolationSettings.deduplicateAnimationFrames
        model = options.model
        customModelName = options.customModelName.map { _ in "自定义模型" }
        tileSize = options.tileSize
        usesCustomOutputDirectory = options.outputDirectory != nil
        chunkStorageLimitGB = options.chunkStorageLimitGB
        useTTA = options.useTTA
        videoCodec = options.videoCodec
        videoQuality = options.videoQuality
        preserveMetadata = options.preserveMetadata
        preserveLocation = options.preserveLocation
        imageColorSpace = options.imageColorSpace
        videoContainer = options.videoContainerSettings.container
        preserveSubtitles = options.videoContainerSettings.preserveSubtitles
        generativeSeed = options.generativeSeed
        generativeColorAlignment = options.generativeColorAlignment
        videoDenoise = options.videoInputHandling.denoise
        videoDeblock = options.videoInputHandling.deblock
        videoDeband = options.videoInputHandling.deband
    }
}

/// Privacy-by-construction snapshot used by the default diagnostic channel.
/// It intentionally cannot hold paths, filenames, commands, stderr, metadata,
/// or arbitrary UI/log text.
public struct RedactedDiagnosticSnapshot: Sendable, Equatable {
    public let generatedAt: Date
    public let applicationVersion: String
    public let applicationBuild: String
    public let operatingSystem: String
    public let architecture: String
    public let mode: TaskMode
    public let options: DiagnosticProcessingSummary
    public let isProcessing: Bool
    public let isScanning: Bool
    public let totalInputCount: Int
    public let inputFiles: [DiagnosticMediaSummary]
    public let completedOutputCount: Int
    public let failures: [DiagnosticFailureSummary]
    public let tools: [DiagnosticToolSummary]
    public let interruptedRemainingCount: Int
    public let interruptedCompletedCount: Int
    public let recoveryWarningCount: Int
    public let logLineCount: Int

    fileprivate init(
        generatedAt: Date,
        applicationVersion: String,
        applicationBuild: String,
        operatingSystem: String,
        architecture: String,
        mode: TaskMode,
        options: DiagnosticProcessingSummary,
        isProcessing: Bool,
        isScanning: Bool,
        totalInputCount: Int,
        inputFiles: [DiagnosticMediaSummary],
        completedOutputCount: Int,
        failures: [DiagnosticFailureSummary],
        tools: [DiagnosticToolSummary],
        interruptedRemainingCount: Int,
        interruptedCompletedCount: Int,
        recoveryWarningCount: Int,
        logLineCount: Int
    ) {
        self.generatedAt = generatedAt
        self.applicationVersion = applicationVersion
        self.applicationBuild = applicationBuild
        self.operatingSystem = operatingSystem
        self.architecture = architecture
        self.mode = mode
        self.options = options
        self.isProcessing = isProcessing
        self.isScanning = isScanning
        self.totalInputCount = max(0, totalInputCount)
        self.inputFiles = inputFiles
        self.completedOutputCount = max(0, completedOutputCount)
        self.failures = failures
        self.tools = tools
        self.interruptedRemainingCount = max(0, interruptedRemainingCount)
        self.interruptedCompletedCount = max(0, interruptedCompletedCount)
        self.recoveryWarningCount = max(0, recoveryWarningCount)
        self.logLineCount = max(0, logLineCount)
    }
}

public enum DiagnosticPrivacy {
    /// Inspect the same two required files as the packaging check without
    /// loading any model or exposing the resource directory in the report.
    package static func engineSummary(_ root: URL?, calibration: EngineBenchmarkReport?) -> String {
        let names = Set(UpscaleModel.allCases.flatMap(\.coreMLModelFilenames))
        let present = names.filter { name in
            guard let directory = root?.appendingPathComponent(name) else { return false }
            return ["coremldata.bin", "weights/weight.bin"].allSatisfy { file in
                let url = directory.appendingPathComponent(file)
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
                return values.isRegularFile == true && (values.fileSize ?? 0) > 0
            }
        }
        var lines = [
            "芯片：\(EngineBenchmarkReport.chipName) · 内存：\(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GiB",
            "Core ML 内置模型：\(present.count)/\(names.count) 个核心文件与权重齐全"
        ]
        let missing = names.subtracting(present).sorted()
        if !missing.isEmpty {
            lines.append("未启用或文件缺失：" + missing.map { String($0.dropLast(".mlmodelc".count)) }.joined(separator: "、"))
        }
        if let calibration, calibration.canSave {
            lines.append("最近校准：\(minuteTimestamp(calibration.measuredAt))")
            for model in calibration.models {
                if let rate = model.megapixelsPerSecond {
                    lines.append("\(model.id)：\(String(format: "%.2f", rate)) MP/s")
                }
            }
            for item in calibration.interpolation {
                if let fps = item.framesPerSecond {
                    let engine = item.id == InterpolationEngine.system.rawValue ? "系统补帧" : "RIFE"
                    lines.append("\(engine)：\(String(format: "%.2f", fps)) 帧/秒")
                }
            }
        } else { lines.append("最近校准：暂无有效记录") }
        return lines.joined(separator: "\n")
    }

    /// A full export can contain a home path inside JSON, a file URL or a tool log.
    package static func abbreviatingHome(_ text: String, home: String = NSHomeDirectory()) -> String {
        guard home.hasPrefix("/"), home.count > 1 else { return text }
        var result = text
        for path in Set([home, home.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? home,
                         home.replacingOccurrences(of: "/", with: "\\/")]) {
            result = result.replacingOccurrences(of: path, with: "~")
        }
        return result
    }

    private static let maximumFailureClassificationCharacters = 2_048
    private static let maximumClassifiedFailures = 1_000

    public static var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    public static func makeSnapshot(
        generatedAt: Date = Date(),
        applicationVersion: String,
        applicationBuild: String,
        operatingSystem: String,
        mode: TaskMode,
        options: ProcessingOptions,
        isProcessing: Bool,
        isScanning: Bool,
        inputSummary: DiagnosticInputSummary,
        completedOutputCount: Int,
        failureMessages: [String],
        toolStatus: ToolchainStatus,
        bundleResourceURL: URL?,
        interruptedRemainingCount: Int,
        interruptedCompletedCount: Int,
        recoveryWarningCount: Int,
        logLineCount: Int
    ) -> RedactedDiagnosticSnapshot {
        RedactedDiagnosticSnapshot(
            generatedAt: generatedAt,
            applicationVersion: applicationVersion,
            applicationBuild: applicationBuild,
            operatingSystem: operatingSystem,
            architecture: currentArchitecture,
            mode: mode,
            options: DiagnosticProcessingSummary(options: options),
            isProcessing: isProcessing,
            isScanning: isScanning,
            totalInputCount: inputSummary.totalCount,
            inputFiles: inputSummary.files,
            completedOutputCount: completedOutputCount,
            failures: summarizedFailures(failureMessages),
            tools: toolSummaries(
                status: toolStatus,
                bundleResourceURL: bundleResourceURL,
                mode: mode,
                options: options
            ),
            interruptedRemainingCount: interruptedRemainingCount,
            interruptedCompletedCount: interruptedCompletedCount,
            recoveryWarningCount: recoveryWarningCount,
            logLineCount: logLineCount
        )
    }

    /// Builds the only input representation accepted by a redacted snapshot.
    /// The optional total supports restored batches whose already-completed
    /// source paths are intentionally unavailable; it can never reduce the
    /// number of supplied samples.
    public static func summarizeInputs(
        _ inputURLs: [URL],
        totalCount: Int? = nil
    ) -> DiagnosticInputSummary {
        DiagnosticInputSummary(
            totalCount: max(inputURLs.count, totalCount ?? inputURLs.count),
            files: inputURLs.prefix(100).enumerated().map { index, url in
                DiagnosticMediaSummary(
                    anonymousName: anonymousMediaName(index: index, url: url),
                    sizeBand: "未读取文件属性"
                )
            }
        )
    }

    public static func redactedReport(from snapshot: RedactedDiagnosticSnapshot) -> String {
        let inputText = snapshot.inputFiles.isEmpty
            ? "无"
            : snapshot.inputFiles.map { "- \($0.anonymousName)（\($0.sizeBand)）" }.joined(separator: "\n")
        let failureCount = snapshot.failures.reduce(0) { $0 + $1.count }
        let failureText = snapshot.failures.isEmpty
            ? "无"
            : snapshot.failures.map { "- \($0.safeReason)：\($0.count) 项" }.joined(separator: "\n")
        let toolText = snapshot.tools.map { tool in
            guard tool.isAvailable else { return "\(tool.name)：缺少" }
            return "\(tool.name)：已就绪 · \(tool.source?.rawValue ?? "来源未知")"
        }.joined(separator: "\n")
        let options = snapshot.options
        let outputLocation = options.usesCustomOutputDirectory ? "自定义目录（路径已隐藏）" : "素材旁默认目录"
        let tile = options.tileSize == 0 ? "自动" : String(options.tileSize)
        let recovery = snapshot.interruptedRemainingCount + snapshot.interruptedCompletedCount == 0
            ? "无"
            : "待处理 \(snapshot.interruptedRemainingCount) 个 / 已完成 \(snapshot.interruptedCompletedCount) 个"
        let omittedInputCount = max(0, snapshot.totalInputCount - snapshot.inputFiles.count)
        let omittedInputText = omittedInputCount == 0
            ? ""
            : "\n其余 \(omittedInputCount) 项未展开，以保持报告有界。"

        return """
        JiGuang Vision 脱敏诊断报告
        ========================================
        隐私级别：脱敏（默认）
        隐私说明：文件名、绝对路径、工具命令、原始输出、媒体标签及逐行日志均未写入。
        生成时间：\(minuteTimestamp(snapshot.generatedAt))
        应用版本：\(snapshot.applicationVersion) (\(snapshot.applicationBuild))
        macOS：\(snapshot.operatingSystem)
        架构：\(snapshot.architecture)

        当前任务：\(snapshot.mode.title)
        是否处理中：\(snapshot.isProcessing ? "是" : "否")
        是否扫描文件夹：\(snapshot.isScanning ? "是" : "否")
        待恢复任务：\(recovery)
        恢复警告：\(snapshot.recoveryWarningCount) 项

        处理设置（路径字段已隐藏）
        ----------------------------------------
        图片引擎：\(options.imageEngine.title)
        图片输出尺寸：\(options.imageOutputSizing)
        图片输出格式：\(options.imageOutputFormat.title)
        图片输出质量：\(options.imageOutputQuality.title)
        超分倍率：\(options.scale)x
        补帧倍率：\(options.interpolationFactor)x
        补帧引擎：\(options.interpolationEngine.title)
        目标帧率：\(options.interpolationTarget.title)
        慢动作：\(options.slowMotionFactor > 1 ? "\(options.slowMotionFactor)x" : "关闭")
        动画去重复帧：\(options.deduplicateAnimationFrames ? "开启" : "关闭")
        超分模型：\(options.customModelName.map { "\($0)（当前模型）" } ?? options.model.title)
        显存分块：\(tile)
        输出位置：\(outputLocation)
        分段空间上限：\(String(format: "%.1f GB", options.chunkStorageLimitGB))
        TTA：\(options.useTTA ? "开启" : "关闭")
        视频编码：\(options.videoCodec.title)
        视频质量：\(options.videoQuality.title)
        保留元数据：\(options.preserveMetadata ? "是" : "否")
        图片位置：\(options.preserveLocation ? "包含" : "不包含")
        图片色彩空间：\(options.imageColorSpace.title)
        生成式随机种子：\(options.generativeSeed)
        生成式校色：\(options.generativeColorAlignment.title)
        素材清理：降噪 \(options.videoDenoise.title)，去方块 \(options.videoDeblock ? "开启" : "关闭")，去色带 \(options.videoDeband ? "开启" : "关闭")

        工具链（仅状态与来源类别）
        ----------------------------------------
        \(toolText)

        匿名输入（展示 \(snapshot.inputFiles.count)/\(snapshot.totalInputCount)）
        ----------------------------------------
        \(inputText)\(omittedInputText)

        结果汇总
        ----------------------------------------
        成功输出：\(snapshot.completedOutputCount) 项
        失败：\(failureCount) 项
        \(failureText)

        日志摘要
        ----------------------------------------
        原始日志：已隐藏
        已记录行数：\(snapshot.logLineCount)
        """
    }

    public static func safeFailureSummary(_ message: String) -> String {
        let boundedMessage = String(message.prefix(maximumFailureClassificationCharacters))
        if let exitCode = processExitCode(in: boundedMessage) {
            return "外部媒体工具执行失败（退出码 \(exitCode)）。可展开完整技术详情继续定位。"
        }
        if boundedMessage.contains("处理环境未准备完成") || boundedMessage.contains("缺少：") {
            return "处理环境未准备完成。请在“本机环境”中重新检查工具与模型。"
        }
        if boundedMessage.contains("不支持的文件") {
            return "素材格式不受当前任务支持。"
        }
        if boundedMessage.contains("生成式工作画布过大") {
            return "图片超过生成式处理的安全画布上限。请先裁切图片后重试。"
        }
        if boundedMessage.contains("没有从视频中提取到可处理的画面") {
            return "视频中没有可处理的画面。请确认视频可正常播放且包含画面轨道。"
        }
        if boundedMessage.contains("分辨率、帧率或时长无效") {
            return "视频的分辨率、帧率或时长无效。请先转换为常规视频格式。"
        }
        if boundedMessage.contains("没有可用的视频编码器") {
            return "没有可用的视频编码器。请重新检查环境或改用其他编码设置。"
        }
        if boundedMessage.contains("同名文件过多") {
            return "输出目录中的同名结果过多。请整理结果或更换输出目录。"
        }
        if boundedMessage.contains("超分工具没有生成输出文件") {
            return "AI 超分工具没有生成结果。请重新检查工具与模型。"
        }
        if boundedMessage.contains("相机 RAW") {
            return "无法显影相机原片。请确认文件完整、系统支持此机型，或先导出 16 位 TIFF。"
        }
        if boundedMessage.contains("VOSR") || boundedMessage.contains("生成式工作画布") {
            return "生成式处理引擎未能完成。请重新检查 VOSR 模型包后重试。"
        }
        if boundedMessage.contains("Core ML") {
            return "本机超分未能完成。请在“本机环境”检查内置模型，或换一张完整原图重试。"
        }
        if boundedMessage.contains("权限") || boundedMessage.localizedCaseInsensitiveContains("permission denied") {
            return "无法访问素材或输出目录。请在访达确认读写权限，再重新选择目录。"
        }
        if boundedMessage.contains("空间不足") || boundedMessage.localizedCaseInsensitiveContains("no space left") {
            return "磁盘空间不足。请清理空间或改用可用空间更大的输出磁盘。"
        }
        if boundedMessage.contains("无法读取媒体信息")
            || boundedMessage.contains("无法读取图片尺寸")
            || boundedMessage.contains("无法解码") {
            return "无法读取媒体信息。请确认文件完整且能正常打开。"
        }
        if boundedMessage.contains("处理参数无效") {
            return "处理参数无效。请恢复默认设置后重试。"
        }
        if boundedMessage.contains("输出文件校验失败") || boundedMessage.contains("质量") {
            return "输出未通过完整性或质量验收，因此没有交付。"
        }
        if boundedMessage.contains("任务已取消") {
            return "任务已取消。"
        }
        if boundedMessage.contains("硬件视频编码未通过预检") {
            return "硬件视频编码未通过预检，本次任务未继续。"
        }
        if boundedMessage.contains("恢复记录") || boundedMessage.contains("续跑点") {
            return "任务恢复记录暂时无法安全更新。完整技术详情已保留在本机日志中。"
        }
        return "处理未完成。可展开完整技术详情继续定位。"
    }

    private static func anonymousMediaName(index: Int, url: URL) -> String {
        let candidate = url.pathExtension.lowercased()
        let supported = SupportedMedia.imageExtensions.union(SupportedMedia.videoExtensions)
        let safeExtension = supported.contains(candidate) ? candidate : "media"
        return String(format: "输入 #%03d.%@", index + 1, safeExtension)
    }

    private static func summarizedFailures(_ messages: [String]) -> [DiagnosticFailureSummary] {
        var counts: [String: Int] = [:]
        for message in messages.prefix(maximumClassifiedFailures) {
            counts[safeFailureSummary(message), default: 0] += 1
        }
        let unclassifiedCount = max(0, messages.count - maximumClassifiedFailures)
        if unclassifiedCount > 0 {
            counts["其余失败未逐项分析（报告保持有界）", default: 0] += unclassifiedCount
        }
        return counts.keys.sorted().map { reason in
            DiagnosticFailureSummary(safeReason: reason, count: counts[reason] ?? 0)
        }
    }

    private static func toolSummaries(
        status: ToolchainStatus,
        bundleResourceURL: URL?,
        mode: TaskMode,
        options: ProcessingOptions
    ) -> [DiagnosticToolSummary] {
        let validatesSelectedUpscaleModel = mode.performsUpscale
            && !options.usesGenerativeImageEngine(for: mode)
        let coreML = status.coreMLModelURL(for: options, inferenceScale: options.model.inferenceScale(for: options.scale))
        let selectedUpscaleModelIsAvailable = !validatesSelectedUpscaleModel || coreML != nil
            || status.modelDirectory(for: options).map { directory in
                options.currentModel.isCustom || options.model.isAvailable(in: directory)
            } ?? false
        let engine = coreML == nil ? "Real-ESRGAN" : "Core ML 超分"
        let name = options.customModelName == nil ? options.model.title : "自定义模型"
        let upscaleModelName = validatesSelectedUpscaleModel
            ? "\(engine) 模型（当前选择：\(name)）"
            : "\(engine) 模型"
        let tools: [(name: String, url: URL?, isAvailable: Bool)] = [
            ("FFmpeg", status.ffmpeg, status.ffmpeg != nil),
            ("FFprobe", status.ffprobe, status.ffprobe != nil),
            ("Real-ESRGAN", status.realESRGAN, status.realESRGAN != nil),
            (upscaleModelName, coreML ?? status.modelDirectory(for: options), selectedUpscaleModelIsAvailable),
            ("RIFE", status.rife, status.rife != nil),
            ("RIFE 模型", status.rifeModel, status.rifeModel != nil),
            ("VOSR Core ML", status.generativeModels, status.generativeModels != nil),
        ]
        return tools.map { tool in
            DiagnosticToolSummary(
                name: tool.name,
                isAvailable: tool.isAvailable,
                source: tool.isAvailable
                    ? tool.url.map { toolSource(for: $0, bundleResourceURL: bundleResourceURL) }
                    : nil
            )
        }
    }

    private static func toolSource(for url: URL, bundleResourceURL: URL?) -> DiagnosticToolSource {
        let standardized = url.standardizedFileURL
        if let bundleResourceURL,
           isSameOrDescendant(standardized, of: bundleResourceURL.standardizedFileURL) {
            return .bundled
        }
        let systemRoots = ["/usr", "/bin", "/sbin", "/opt/homebrew", "/usr/local"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if systemRoots.contains(where: { isSameOrDescendant(standardized, of: $0) }) {
            return .system
        }
        return .custom
    }

    private static func isSameOrDescendant(_ candidate: URL, of root: URL) -> Bool {
        let candidateComponents = candidate.pathComponents
        let rootComponents = root.pathComponents
        guard candidateComponents.count >= rootComponents.count else { return false }
        return candidateComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
    }

    private static func processExitCode(in message: String) -> Int32? {
        guard let marker = message.range(of: "退出码") else { return nil }
        let tail = message[marker.upperBound...].drop(while: { $0 == " " || $0 == "：" || $0 == "(" })
        let token = tail.prefix { $0 == "-" || $0.isNumber }
        guard !token.isEmpty else { return nil }
        return Int32(token)
    }

    private static func minuteTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm zzz"
        return formatter.string(from: date)
    }
}

public enum DiagnosticReportFileWriter {
    /// Publishes a report through a same-directory rename and leaves the final
    /// file readable only by its owner. A failed write never exposes a partial
    /// report at the selected destination.
    ///
    /// The temporary file is created with `O_CREAT | O_EXCL | O_NOFOLLOW` and
    /// mode 0600, and any ACL inherited from the folder is removed through the
    /// open descriptor before the first byte is written, so the report is
    /// never readable by anyone else, even briefly.
    public static func write(_ report: String, to destination: URL) throws {
        try write(report, to: destination, beforeWriting: { _ in })
    }

    /// `beforeWriting` receives the secured temporary file's path after its
    /// permissions are final and before any report byte is written.
    package static func write(
        _ report: String,
        to destination: URL,
        beforeWriting: (URL) throws -> Void
    ) throws {
        try DurableFileSystem.writeAtomically(
            Data(report.utf8),
            to: destination,
            permissions: mode_t(S_IRUSR | S_IWUSR),
            temporaryPrefix: ".jgv-diagnostics-"
        ) { descriptor in
            try secureTemporaryReport(descriptor: descriptor)
            if let path = temporaryPath(of: descriptor) {
                try beforeWriting(path)
            }
        }
    }

    private static func secureTemporaryReport(descriptor: Int32) throws {
        guard let emptyACL = acl_init(0) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM)
        }
        defer { acl_free(UnsafeMutableRawPointer(emptyACL)) }
        if acl_set_fd_np(descriptor, emptyACL, ACL_TYPE_EXTENDED) != 0,
           errno != ENOTSUP,
           errno != ENOSYS {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_mode & mode_t(0o777) == mode_t(0o600),
              metadata.st_size == 0 else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    private static func temporaryPath(of descriptor: Int32) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) != -1 else { return nil }
        let path = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return URL(fileURLWithPath: String(decoding: path, as: UTF8.self))
    }
}
