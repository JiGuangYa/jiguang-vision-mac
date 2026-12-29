import Foundation
import JiGuangVisionCore

@main
struct JiGuangVisionCLI {
    private static let imageMetadataError = CLIError("对比和检查命令不支持 --strip-metadata，该选项用于图片和视频任务")

    static func main() async {
        let parsed = NDJSONArguments(Array(CommandLine.arguments.dropFirst()))
        let json = parsed.enabled ? NDJSONStream(command: parsed.arguments.first ?? "help") : nil
        let work = Task { try await run(parsed.arguments, json: json) }
        let interruption = CLIInterruption(cancelling: work, json: json)
        json?.cancelOnWriteFailure { work.cancel() }
        defer { withExtendedLifetime(interruption) {} }
        do {
            try await work.value
            json?.finish()
            if json?.writeFailed == true { exit(1) }
        } catch where interruption.wasRequested && !(error is GenerativeModelInstallError) {
            // Cancellation stops the external tool; the pipeline's own cleanup
            // removes its staging directories while the error unwinds. A tool
            // that received the terminal's SIGINT directly may report a plain
            // failure, so the interruption decides the outcome. The model
            // installer ignores cancellation once its commit has begun; its
            // own errors then describe the real model state (for example a
            // rollback that did not finish) and are printed as they are.
            let message = parsed.keepsSegments
                ? "已取消：外部工具已停止，已完成的视频分段已保留，下次带 --resume 可接着做。\n"
                : "已取消：外部工具已停止，未完成的临时文件已清理。\n"
            if let json { json.finish(exitCode: 130, code: "cancelled", message: String(message.dropLast())) }
            else { FileHandle.standardError.write(Data(message.utf8)) }
            exit(130)
        } catch let error as CLIError {
            if let json { json.finish(exitCode: error.exitCode, code: error.code, message: error.localizedDescription) }
            else { FileHandle.standardError.write(Data(("错误：\(error.localizedDescription)\n").utf8)) }
            exit(error.exitCode)
        } catch {
            if let json { json.finish(exitCode: 1, code: "command_failed", message: error.localizedDescription) }
            else { FileHandle.standardError.write(Data(("错误：\(error.localizedDescription)\n").utf8)) }
            exit(1)
        }
    }

    private static func run(_ tokens: [String], json: NDJSONStream?) async throws {
        var arguments = tokens
        guard let command = arguments.first else {
            printUsage(json)
            return
        }
        arguments.removeFirst()

        if json != nil {
            switch command {
            case "check", "version", "--version", "-V", "presets", "help", "--help", "-h":
                guard arguments.isEmpty else { throw CLIError("\(command) 不接受其他参数") }
            case "probe":
                guard arguments.count == 1 else { throw CLIError("probe 需要一个输入文件") }
            default: break
            }
        }

        switch command {
        case "version", "--version", "-V":
            if let json { return json.result(["version": versionString()]) }
            print("JiGuang Vision \(versionString())")

        case "install-generative-models":
            guard arguments.count == 1 else {
                throw CLIError("install-generative-models 需要一个 VOSR ZIP 或目录")
            }
            let result = try await GenerativeModelInstaller().install(
                from: URL(fileURLWithPath: arguments[0])
            ) { update in
                if let json { return json.progress(.init(fraction: update.fraction, stage: update.stage, detail: update.detail)) }
                print("[\(Int((update.fraction * 100).rounded()))%] \(update.stage) \(update.detail)")
            }
            if let json {
                json.result(["alreadyInstalled": result.wasAlreadyInstalled, "backup": result.backupURL?.path],
                            input: URL(fileURLWithPath: arguments[0]), output: result.installedURL)
                if let warning = result.warning { json.warning(warning) }
                return
            }
            if result.wasAlreadyInstalled {
                print("模型已完整安装：\(result.installedURL.path)")
            } else {
                print("模型安装完成：\(result.installedURL.path)")
                if let backup = result.backupURL { print("旧模型备份：\(backup.path)") }
            }
            if let warning = result.warning {
                FileHandle.standardError.write(Data(("警告：模型虽已安装，但需要注意：\(warning)\n").utf8))
            }

        case "models":
            guard let subcommand = arguments.first else { throw CLIError("models 需要 list、import 或 remove") }
            arguments.removeFirst()
            let store = CustomModelStore()
            switch subcommand {
            case "list":
                guard arguments.isEmpty else { throw CLIError("models list 不接受参数") }
                let records = try store.list()
                if let json { return json.result(["models": records]) }
                for record in records {
                    print("\(record.name)\t\(record.nativeScale)x\t\(record.totalBytes) bytes\t\(record.importedAt.ISO8601Format())\tSHA-256 param=\(record.paramSHA256) bin=\(record.binSHA256)")
                }
            case "import":
                var replace = false
                var paths: [URL] = []
                for argument in arguments {
                    if argument == "--replace" { replace = true } else { paths.append(URL(fileURLWithPath: argument)) }
                }
                guard !paths.isEmpty else { throw CLIError("models import 需要 .param、.bin 或模型文件夹") }
                let records = try await store.importModels(from: paths, replace: replace) { update in
                    if let json { return json.progress(.init(fraction: update.fraction, stage: "导入模型", detail: update.detail)) }
                    print("[\(Int((update.fraction * 100).rounded()))%] \(update.detail)")
                }
                if let json { return json.result(["imported": records]) }
                for record in records { print("已导入：\(record.name)（\(record.nativeScale)×）") }
            case "remove":
                guard arguments.count == 1 else { throw CLIError("models remove 需要一个模型名称") }
                try store.remove(named: arguments[0])
                if let json { return json.result(["removed": arguments[0]]) }
                print("已删除：\(arguments[0])")
            default:
                throw CLIError("未知 models 子命令：\(subcommand)")
            }

        case "presets":
            let store = ProcessingPresetStore()
            let report = store.loadReport()
            if let json {
                if let issue = report.issue { json.warning(issue) }
                struct Entry: Encodable { let name: String, mode: String, builtIn: Bool }
                return json.result(["presets": report.presets.map {
                    Entry(name: $0.name, mode: $0.mode.rawValue, builtIn: store.isBuiltIn($0))
                }])
            }
            if let issue = report.issue {
                FileHandle.standardError.write(Data(("警告：\(issue)\n").utf8))
            }
            for preset in report.presets {
                let kind = store.isBuiltIn(preset) ? "内置" : "自定义"
                print("\(preset.name)\t\(kind)\t\(preset.mode.rawValue)")
            }

        case "benchmark":
            if arguments == ["--help"] || arguments == ["-h"] {
                let usage = "jgv-cli benchmark [--json] [--show]  实测 Core ML、RIFE 与系统补帧并刷新本机校准。--show 仅读取上次报告和样例估时。"
                if let json { json.result(["help": usage]) } else { print(usage) }
                return
            }
            guard arguments.allSatisfy({ ["--show", "--json"].contains($0) }),
                  Set(arguments).count == arguments.count else {
                throw CLIError("benchmark 只接受 --json 和 --show")
            }
            let report: EngineBenchmarkReport
            if arguments.contains("--show") {
                guard let stored = BenchmarkStore().load() else { throw CLIError("没有可用的本机校准，请先运行 jgv-cli benchmark") }
                report = stored
            } else {
                report = try await EngineBenchmark.run(tools: ToolLocator.discover()) { stage in
                    if let json { return json.progress(.init(fraction: 0, stage: "正在测速", detail: stage)) }
                    FileHandle.standardError.write(Data("正在测速：\(stage)\n".utf8))
                }
            }
            if let json {
                json.result(["report": report, "estimatesSeconds": report.exampleEstimates(), "calibrationSaved": report.canSave])
            } else {
                FileHandle.standardOutput.write(try report.displayJSON() + Data([10]))
            }
            guard report.canSave else { throw CLIError("基准未全部通过，请检查本机引擎。原有校准未被覆盖。") }

        case "check":
            let status = ToolLocator.discover()
            if let json {
                json.result([
                    "ffmpeg": status.ffmpeg?.path, "ffprobe": status.ffprobe?.path,
                    "coreMLReady": status.coreMLUpscaleReady, "coreMLModels": status.coreMLUpscaleModels?.path,
                    "realESRGAN": status.realESRGAN?.path, "realESRGANModels": status.realESRGANModels?.path,
                    "rife": status.rife?.path, "rifeModel": status.rifeModel?.path,
                    "systemInterpolation": SystemInterpolationEngineAvailability.isSupported,
                    "generativeModels": status.generativeModels?.path, "imageReady": status.imageReady,
                    "interpolationReady": status.interpolationReady
                ])
                if !status.imageReady || !status.interpolationReady { throw ProcessorError.missingTools(status.missingSummary) }
                return
            }
            print("FFmpeg: \(status.ffmpeg?.path ?? "缺少")")
            print("FFprobe: \(status.ffprobe?.path ?? "缺少")")
            print("Core ML 超分: \(status.coreMLUpscaleReady ? status.coreMLUpscaleModels?.path ?? "已就绪" : "未启用或缺少模型")")
            print("Real-ESRGAN: \(status.realESRGAN?.path ?? "缺少")")
            print("Real-ESRGAN 模型: \(status.realESRGANModels?.path ?? "未安装（可选回退）")")
            print("RIFE: \(status.rife?.path ?? "缺少")")
            print("RIFE 模型: \(status.rifeModel?.path ?? "缺少")")
            print("系统补帧引擎: \(SystemInterpolationEngineAvailability.isSupported ? "可用" : SystemInterpolationEngineAvailability.unavailableReason)")
            print("VOSR Core ML（可选）: \(status.generativeModels?.path ?? "缺少")")
            if !status.imageReady || !status.interpolationReady { throw ProcessorError.missingTools(status.missingSummary) }

        case "probe":
            guard let path = arguments.first else { throw CLIError("probe 需要输入文件") }
            let input = URL(fileURLWithPath: path)
            if CameraRAW.isCandidate(input) {
                let info = try CameraRAW.information(at: input)
                if let json {
                    let size = try ImageQualityAuditor.orientedPixelSize(at: input)
                    return json.result(["cameraRAW": true, "width": size.width, "height": size.height, "summary": info], input: input)
                }
                print(info)
                return
            }
            let probe = try await MediaProcessor().probe(input)
            if let json {
                let conversions = try await MediaProcessor().videoInputConversions(for: input, handling: VideoInputHandling())
                return json.result([
                    "width": probe.width, "height": probe.height, "fps": probe.fps, "duration": probe.duration,
                    "frameCount": probe.frameCount, "frameCountIsReported": probe.frameCountIsReported,
                    "audioStreamCount": probe.audioStreamCount, "conversions": conversions
                ], input: input)
            }
            print(String(format: "%dx%d | %.6f fps | %.3f s | %d 帧 | %d 条音轨",
                         probe.width, probe.height, probe.fps, probe.duration, probe.frameCount, probe.audioStreamCount))
            for conversion in try await MediaProcessor().videoInputConversions(for: input, handling: VideoInputHandling()) {
                print("处理时转换：\(conversion)")
            }

        case "recommend":
            guard !arguments.isEmpty else { throw CLIError("recommend 需要至少一个输入文件") }
            let urls = arguments.map { URL(fileURLWithPath: $0) }
            let expectsImages: Bool
            if SupportedMedia.accepts(urls[0], for: .imageUpscale) {
                expectsImages = true
            } else if SupportedMedia.accepts(urls[0], for: .videoUpscale) {
                expectsImages = false
            } else {
                throw CLIError("不支持的素材格式：\(urls[0].lastPathComponent)")
            }
            guard urls.allSatisfy({ SupportedMedia.accepts($0, for: expectsImages ? .imageUpscale : .videoUpscale) }) else {
                throw CLIError("请勿在一次 recommend 中混合图片和视频")
            }
            guard let recommendation = await VisualContentAnalyzer.analyze(
                urls: urls,
                expectsImages: expectsImages,
                sampleLimit: 3
            ) else {
                throw CLIError("无法分析输入素材")
            }
            try Task.checkCancellation()
            if let json {
                return json.result([
                    "family": recommendation.family.rawValue, "confidence": recommendation.confidence,
                    "model": recommendation.recommendedModel.rawValue, "reason": recommendation.reason,
                    "inputs": urls.map(\.path), "analyzedCount": recommendation.analyzedCount
                ])
            }
            print("素材类型：\(recommendation.family.title)（\(recommendation.confidenceTitle)）")
            print("推荐模型：\(recommendation.recommendedModel.rawValue) · \(recommendation.recommendedModel.title)")
            print("判断依据：\(recommendation.reason)")

        case "compare":
            try await compare(arguments, json: json)

        case "compare-engines":
            guard let path = arguments.first else { throw CLIError("compare-engines 需要一个输入图片") }
            arguments.removeFirst()
            let input = URL(fileURLWithPath: path)
            guard SupportedMedia.accepts(input, for: .imageUpscale) else {
                throw CLIError("compare-engines 当前只支持图片")
            }
            var outputParent = input.deletingLastPathComponent()
                .appendingPathComponent("JiGuang Vision Engine Preview", isDirectory: true)
            var faithfulModel = UpscaleModel.general
            var seed = 42
            var colorAlignment = GenerativeColorAlignment.adaptive
            var index = 0
            while index < arguments.count {
                if arguments[index] == "--strip-metadata" { throw imageMetadataError }
                guard index + 1 < arguments.count else { throw CLIError("\(arguments[index]) 缺少值") }
                let value = arguments[index + 1]
                switch arguments[index] {
                case "--output": outputParent = URL(fileURLWithPath: value, isDirectory: true)
                case "--model":
                    guard let model = UpscaleModel(rawValue: value) else { throw CLIError("未知模型：\(value)") }
                    faithfulModel = model
                case "--seed": seed = try integer(value, for: "--seed", in: 0...999_999)
                case "--color-alignment":
                    guard let alignment = GenerativeColorAlignment(rawValue: value) else { throw CLIError("未知生成式校色：\(value)") }
                    colorAlignment = alignment
                default: throw CLIError("compare-engines 未知选项：\(arguments[index])")
                }
                index += 2
            }
            let comparison = try await EnginePreviewComparisonGenerator.generate(
                input: input,
                faithfulModel: faithfulModel,
                seed: seed,
                colorAlignment: colorAlignment,
                processor: MediaProcessor(),
                parentDirectory: outputParent
            ) { detail in
                if let json { return json.progress(.init(fraction: 0, stage: "双引擎对比", detail: detail, input: input)) }
                print("[双引擎对比] \(detail)")
            }
            if let json {
                return json.result([
                    "crop": comparison.cropKind, "original": comparison.originalURL.path,
                    "faithful": comparison.faithfulURL.path, "generative": comparison.generativeURL.path,
                    "faithfulModel": comparison.faithfulModel.rawValue, "seed": comparison.seed
                ], input: input, output: comparison.workingDirectory)
            }
            print("裁切区域：\(comparison.cropKind)")
            print("原始局部：\(comparison.originalURL.path)")
            print("忠实超分：\(comparison.faithfulURL.path)")
            print("生成式重绘：\(comparison.generativeURL.path)")

        case "audit-video":
            guard arguments.count >= 2 else { throw CLIError("audit-video 需要原片和输出视频") }
            let input = URL(fileURLWithPath: arguments.removeFirst())
            let output = URL(fileURLWithPath: arguments.removeFirst())
            var expectedScale = 1
            var expectedFPS: Double?
            var expectedFrames: Int?
            var geometry = VideoGeometryArguments()
            var index = 0
            while index < arguments.count {
                if try parseGeometry(&geometry, arguments, index: &index) { continue }
                guard index + 1 < arguments.count else { throw CLIError("\(arguments[index]) 缺少值") }
                let flag = arguments[index]
                let value = arguments[index + 1]
                switch flag {
                case "--scale": expectedScale = try integer(value, for: flag, in: 1...4)
                case "--expected-fps": expectedFPS = try decimal(value, for: flag, in: MediaProcessor.videoFrameRateRange)
                case "--expected-frames": expectedFrames = try integer(value, for: flag, in: MediaProcessor.videoFrameCountRange)
                default: throw CLIError("audit-video 未知选项：\(flag)")
                }
                index += 2
            }
            guard let expectedFPS else { throw CLIError("audit-video 需要 --expected-fps") }
            try await MediaProcessor().auditVideoOutput(
                input: input,
                output: output,
                expectedScale: expectedScale,
                expectedFPS: expectedFPS,
                expectedFrameCount: expectedFrames, geometry: geometry.value
            )
            if let json {
                return json.result(["passed": true, "scale": expectedScale, "expectedFPS": expectedFPS,
                                    "expectedFrames": expectedFrames], input: input, output: output)
            }
            print("视频审计通过：尺寸、帧率、帧数、时长、音轨、音画同步、黑帧与冻结均正常")

        case "audit-image":
            guard arguments.count >= 2 else { throw CLIError("audit-image 需要原图和输出图片") }
            let input = URL(fileURLWithPath: arguments.removeFirst())
            let output = URL(fileURLWithPath: arguments.removeFirst())
            var expectedScale: Int?
            var profile = ImageQualityProfile.faithful
            var index = 0
            while index < arguments.count {
                if arguments[index] == "--strip-metadata" { throw imageMetadataError }
                guard index + 1 < arguments.count else { throw CLIError("\(arguments[index]) 缺少值") }
                switch arguments[index] {
                case "--scale": expectedScale = try integer(arguments[index + 1], for: "--scale", in: 1...4)
                case "--engine":
                    guard let parsed = ImageQualityProfile(rawValue: arguments[index + 1]) else {
                        throw CLIError("audit-image 的 --engine 必须为 faithful 或 generative")
                    }
                    profile = parsed
                default: throw CLIError("audit-image 未知选项：\(arguments[index])")
                }
                index += 2
            }
            guard let expectedScale else { throw CLIError("audit-image 需要 --scale 1...4") }
            let inputSize = try ImageQualityAuditor.orientedPixelSize(at: input)
            let outputSize = try ImageQualityAuditor.orientedPixelSize(at: output)
            let expectedSize = (width: inputSize.width * expectedScale, height: inputSize.height * expectedScale)
            guard outputSize.width == expectedSize.width, outputSize.height == expectedSize.height else {
                throw CLIError(
                    "输出尺寸应为 \(expectedSize.width)x\(expectedSize.height)，实际为 \(outputSize.width)x\(outputSize.height)"
                )
            }
            let metrics = try ImageQualityAuditor.audit(input: input, output: output, profile: profile)
            if let json {
                return json.result([
                    "passed": true, "width": outputSize.width, "height": outputSize.height, "profile": profile.rawValue,
                    "lumaCorrelation": metrics.lumaCorrelation, "gradientCorrelation": metrics.gradientCorrelation,
                    "rgbMeanAbsoluteError": metrics.rgbMeanAbsoluteError,
                    "inputHalfPeriodicity": metrics.inputHalfPeriodicity, "outputHalfPeriodicity": metrics.outputHalfPeriodicity,
                    "inputVisibleFraction": metrics.inputVisibleFraction, "outputVisibleFraction": metrics.outputVisibleFraction
                ], input: input, output: output)
            }
            print("图片质量审计通过：\(outputSize.width)x\(outputSize.height) · \(profile.rawValue)")
            print(metrics.summary)

        case "batch-image":
            guard let delimiter = arguments.firstIndex(of: "--") else {
                throw CLIError("batch-image 需要用 -- 分隔输入图片和处理选项")
            }
            let inputPaths = Array(arguments[..<delimiter])
            let optionArguments = Array(arguments[arguments.index(after: delimiter)...])
            guard !inputPaths.isEmpty else { throw CLIError("batch-image 需要至少一张输入图片或文件夹") }
            var batchOptions = try parseOptions(optionArguments, mode: .imageUpscale, input: nil)
            let suppliedURLs = inputPaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            var roots: [URL] = []
            var inputs: [URL] = []
            for supplied in suppliedURLs {
                var isDirectory: ObjCBool = false
                if FileManager.default.fileExists(atPath: supplied.path, isDirectory: &isDirectory), isDirectory.boolValue {
                    let excluded = batchOptions.outputDirectory.map { [$0.standardizedFileURL] } ?? []
                    let result = try MediaFileDiscovery.discover(
                        in: [supplied], mode: .imageUpscale, excludingSubtrees: excluded
                    )
                    if !result.files.isEmpty { roots.append(supplied) }
                    // Discovery itself is sorted, while supplied arguments and
                    // duplicate explicit paths retain their original order.
                    inputs.append(contentsOf: result.files)
                } else {
                    inputs.append(supplied)
                }
            }
            if !roots.isEmpty { batchOptions.outputNaming.folderRoots = roots }
            guard !inputs.isEmpty else { throw CLIError("batch-image 没有找到支持的图片") }
            json?.beginProcessing(inputs)
            if json?.writeFailed == true { throw CancellationError() }
            let report = try await MediaProcessor().processBatch(
                inputs: inputs,
                mode: .imageUpscale,
                options: batchOptions
            ) { update in
                if let json { return json.progress(update) }
                let percent = Int((update.fraction * 100).rounded())
                switch update.kind {
                case .failedFile:
                    print("[\(percent)%] 失败 \(update.detail)")
                default:
                    print("[\(percent)%] \(update.stage) \(update.detail)")
                }
            }
            if json == nil {
                report.outputs.forEach { print("输出：\($0.path)") }
                report.failures.forEach { print("失败：\($0.input.path)\n  \($0.message)") }
                print("批量汇总：尝试 \(report.attemptedCount)，成功 \(report.succeededCount)，失败 \(report.failedCount)")
            }
            if !report.failures.isEmpty {
                throw CLIError(
                    "批量任务含 \(report.failedCount) 个失败项；其他 \(report.succeededCount) 个已继续处理",
                    exitCode: report.outputs.isEmpty ? 1 : 2, code: "batch_failed"
                )
            }

        case "image", "video-upscale", "interpolate", "enhance":
            guard let path = arguments.first else { throw CLIError("缺少输入文件") }
            arguments.removeFirst()
            let mode: TaskMode
            switch command {
            case "image": mode = .imageUpscale
            case "video-upscale": mode = .videoUpscale
            case "interpolate": mode = .videoInterpolate
            default: mode = .videoEnhance
            }
            let options = try parseOptions(arguments, mode: mode, input: URL(fileURLWithPath: path))
            let input = URL(fileURLWithPath: path)
            json?.beginProcessing([input], ranges: mode.expectsImages ? [] : options.videoRanges(for: input))
            if json?.writeFailed == true { throw CancellationError() }
            let outputs = try await MediaProcessor().process(
                inputs: [input],
                mode: mode,
                options: options
            ) { update in
                if let json { return json.progress(update) }
                let percent = Int((update.fraction * 100).rounded())
                print("[\(percent)%] \(update.stage) \(update.detail)")
            }
            if json == nil { outputs.forEach { print("输出：\($0.path)") } }

        case "help", "--help", "-h":
            printUsage(json)
        default:
            throw CLIError("未知命令：\(command)")
        }
    }

    private static func integer(_ text: String, for flag: String, in range: ClosedRange<Int>) throws -> Int {
        guard let value = Int(text), range.contains(value) else {
            throw CLIError("\(flag) 必须是 \(range.lowerBound)–\(range.upperBound) 之间的整数")
        }
        return value
    }

    private static func decimal(_ text: String, for flag: String, in range: ClosedRange<Double>) throws -> Double {
        guard let value = Double(text), value.isFinite, range.contains(value) else {
            throw CLIError("\(flag) 必须是 \(range.lowerBound)–\(range.upperBound) 之间的有限数值")
        }
        return value
    }

    private static func compare(_ arguments: [String], json: NDJSONStream?) async throws {
        guard let path = arguments.first, !path.hasPrefix("--") else { throw CLIError("compare 需要一张图片或一段视频") }
        let input = URL(fileURLWithPath: path)
        let video = SupportedMedia.accepts(input, for: .videoUpscale)
        guard video || SupportedMedia.accepts(input, for: .imageUpscale) else { throw CLIError("不支持的对比素材格式") }
        var parent = input.deletingLastPathComponent().appendingPathComponent("JiGuang Vision Preview", isDirectory: true)
        var request = ComparisonVideoRequest()
        var photoArguments: [String] = []
        var geometry = VideoGeometryArguments()
        var seen: Set<String> = []
        var index = 1
        while index < arguments.count {
            let flag = arguments[index]
            if flag == "--strip-metadata" { throw imageMetadataError }
            guard seen.insert(flag).inserted else { throw CLIError("请勿重复指定 \(flag)") }
            if !video && flag != "--output" {
                let switches = ["--protect-text", "--protect-faces", "--tta"]
                let values = ["--pre-denoise", "--grain", "--grain-seed", "--sharpen", "--crop", "--crop-focus",
                              "--crop-size", "--ai-strength", "--protection-feather", "--scale", "--color-space",
                              "--format", "--width", "--height", "--long-edge", "--short-edge", "--tile", "--preset", "--model"]
                guard switches.contains(flag) || values.contains(flag) else {
                    throw CLIError("图片 compare 不支持 \(flag)，请使用照片调整选项")
                }
                photoArguments.append(flag)
                index += 1
                if switches.contains(flag) { continue }
                guard index < arguments.count, !arguments[index].hasPrefix("--") else { throw CLIError("\(flag) 缺少值") }
                if flag == "--format", !["png", "tiff"].contains(arguments[index]) {
                    throw CLIError("图片 compare 的 --format 仅支持无损 png 或 tiff")
                }
                if flag == "--model", UpscaleModel(rawValue: arguments[index]) == nil {
                    throw CLIError("图片 compare 的 --model 需要内置模型名称")
                }
                photoArguments.append(arguments[index])
                index += 1
                continue
            }
            if try parseGeometry(&geometry, arguments, index: &index) { continue }
            index += 1
            switch flag {
            case "--left-deblock": request.left.deblock = true; continue
            case "--right-deblock": request.right.deblock = true; continue
            case "--left-deband": request.left.deband = true; continue
            case "--right-deband": request.right.deband = true; continue
            default: break
            }
            guard index < arguments.count, !arguments[index].isEmpty, !arguments[index].hasPrefix("--") else {
                throw CLIError("\(flag) 缺少值")
            }
            let value = arguments[index]
            index += 1
            switch flag {
            case "--output": parent = URL(fileURLWithPath: value, isDirectory: true)
            case "--at": request.seconds = try decimal(value, for: flag, in: 0...1_000_000)
            case "--scale": request.scale = try integer(value, for: flag, in: 2...4)
            case "--center-x": request.center.x = try decimal(value, for: flag, in: 0...1)
            case "--center-y": request.center.y = try decimal(value, for: flag, in: 0...1)
            case "--left-model", "--right-model":
                guard let model = UpscaleModel(rawValue: value) else { throw CLIError("未知模型：\(value)") }
                if flag == "--left-model" { request.left.model = model } else { request.right.model = model }
            case "--left-denoise", "--right-denoise":
                guard let level = VideoDenoiseLevel(rawValue: value) else {
                    throw CLIError("\(flag) 支持 off、light、medium 或 strong")
                }
                if flag == "--left-denoise" { request.left.denoise = level } else { request.right.denoise = level }
            default: throw CLIError("compare 未知选项：\(flag)")
            }
        }
        let stage = video ? "视频局部对比" : "局部对比"
        let notify: @Sendable (String) -> Void = { detail in
            if let json { json.progress(.init(fraction: 0, stage: stage, detail: detail, input: input)) }
            else { print("[\(stage)] \(detail)") }
        }
        let comparison: PreviewComparison
        if video {
            comparison = try await PreviewComparisonGenerator.generateVideo(input: input, request: request,
                processor: MediaProcessor(), handling: .init(geometry: geometry.value), parentDirectory: parent, progress: notify)
        } else {
            var photo = try parseOptions(photoArguments, mode: .imageUpscale, input: input)
            if !seen.contains("--scale") && !seen.contains("--preset") { photo.scale = 4 }
            guard photo.imageEngine == .faithful else { throw CLIError("双模型局部对比仅适用于忠实超分预设") }
            let recommendation = await VisualContentAnalyzer.analyze(urls: [input], expectsImages: true, sampleLimit: 1)
            comparison = try await PreviewComparisonGenerator.generate(input: input, family: recommendation?.family ?? .photo,
                processor: MediaProcessor(), options: photo, parentDirectory: parent, progress: notify)
        }
        if let json {
            var fields: [String: any Encodable] = [
                "crop": comparison.cropKind, "original": comparison.originalURL.path,
                "left": comparison.leftURL.path, "right": comparison.rightURL.path,
                "leftModel": comparison.leftModel.rawValue, "rightModel": comparison.rightModel.rawValue
            ]
            if let video = comparison.video { fields["at"] = video.seconds }
            return json.result(fields, input: input, output: comparison.workingDirectory)
        }
        print("裁切区域：\(comparison.cropKind)")
        if !video { print("局部输出：\(comparison.photoOutput)") }
        print("原始局部：\(comparison.originalURL.path)")
        print("左侧 \(comparison.leftTitle)：\(comparison.leftURL.path)")
        print("右侧 \(comparison.rightTitle)：\(comparison.rightURL.path)")
    }

    private static func parseGeometry(_ geometry: inout VideoGeometryArguments, _ arguments: [String], index: inout Int) throws -> Bool {
        do { return try geometry.consume(arguments, index: &index) }
        catch { throw CLIError(error.localizedDescription) }
    }

    private static func parseOptions(_ arguments: [String], mode: TaskMode, input: URL?) throws -> ProcessingOptions {
        var optionArguments = arguments
        var options = ProcessingOptions()
        if let presetIndex = NDJSONArguments.optionIndex("--preset", in: optionArguments) {
            guard presetIndex + 1 < optionArguments.count else { throw CLIError("--preset 缺少名称或文件") }
            let reference = optionArguments[presetIndex + 1]
            let preset: ProcessingPreset
            do { preset = try ProcessingPresetStore().preset(fromReference: reference) }
            catch { throw CLIError(error.localizedDescription) }
            guard preset.mode == mode else { throw CLIError("预设“\(preset.name)”用于 \(preset.mode.title)，不能用于当前任务") }
            options = preset.options
            optionArguments.removeSubrange(presetIndex...presetIndex + 1)
        }
        // Resolve custom model before --scale so 1× remains order-independent.
        if let modelIndex = NDJSONArguments.optionIndex("--model", in: optionArguments), modelIndex + 1 < optionArguments.count {
            let modelValue = optionArguments[modelIndex + 1]
            if modelValue.hasPrefix("custom:") {
                let name = String(modelValue.dropFirst("custom:".count))
                guard let record = try CustomModelStore().record(named: name) else {
                    throw CLIError("缺少自定义模型：\(name)，请先运行 models import")
                }
                options.customModelName = record.name
            }
        }
        var displayTarget: DisplayTarget?
        var displayFit: DisplayFit?
        var explicitScale: Int?
        var customSizing: ImageOutputSizing?
        var stillQuality: String?
        var tiffCompression: TIFFCompression?
        var usedFaithfulOnlyOption: String?
        var usedGenerativeOnlyOption: String?
        var usedPhotoFidelityOption: String?
        var photoFlags: Set<String> = []
        var explicitInterpolationEngine: InterpolationEngine?
        var sawTargetFPS = false
        var sawSlowMotion = false
        var sawFPSFactor = false
        var sawDedupe = false
        var rangeStart: String?
        var rangeEnd: String?
        var ranges: [VideoRange] = []
        var geometry = VideoGeometryArguments(options.videoInputHandling.geometry)
        var index = 0
        while index < optionArguments.count {
            let flag = optionArguments[index]
            if flag == "--protect-text" || flag == "--protect-faces" {
                usedPhotoFidelityOption = flag
                if flag == "--protect-text" { options.protectImageText = true }
                else { options.protectImageFaces = true }
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
                index += 1
                continue
            }
            if flag == "--tta" {
                options.useTTA = true
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
                index += 1
                continue
            }
            if flag == "--preserve-folders" {
                options.outputNaming.preserveFolderStructure = true
                index += 1
                continue
            }
            if flag == "--preserve-dates" {
                options.outputNaming.preserveFileDates = true
                index += 1
                continue
            }
            if flag == "--name-template" {
                guard index + 1 < optionArguments.count else { throw CLIError("--name-template 缺少值") }
                options.outputNaming.nameTemplate = optionArguments[index + 1]
                index += 2
                continue
            }
            if flag == "--resume" {
                guard !mode.expectsImages else { throw CLIError("--resume 仅用于视频") }
                options.resumeVideoSegments = true
                index += 1
                continue
            }
            if !(mode.expectsImages && flag == "--crop"), try parseGeometry(&geometry, optionArguments, index: &index) {
                guard !mode.expectsImages else { throw CLIError("\(flag) 仅用于视频") }
                options.videoInputHandling.geometry = geometry.value
                continue
            }
            if flag == "--deblock" || flag == "--deband" || flag == "--dedupe" {
                if flag == "--dedupe" {
                    guard mode.performsInterpolation else { throw CLIError("--dedupe 仅支持视频补帧任务") }
                    options.interpolationSettings.deduplicateAnimationFrames = true
                    sawDedupe = true
                } else {
                    guard !mode.expectsImages else { throw CLIError("\(flag) 仅支持视频任务") }
                    if flag == "--deblock" { options.videoInputHandling.deblock = true }
                    else { options.videoInputHandling.deband = true }
                }
                index += 1
                continue
            }
            if flag == "--strip-metadata" {
                options.preserveMetadata = false
                index += 1
                continue
            }
            if flag == "--keep-location" {
                guard mode.expectsImages else { throw CLIError("--keep-location 仅支持图片任务") }
                options.preserveLocation = true
                index += 1
                continue
            }
            if flag == "--no-subtitles" {
                guard !mode.expectsImages else { throw CLIError("--no-subtitles 仅用于视频") }
                options.videoContainerSettings.preserveSubtitles = false
                index += 1
                continue
            }
            guard index + 1 < optionArguments.count else { throw CLIError("\(flag) 缺少值") }
            let value = optionArguments[index + 1]
            switch flag {
            case "--long-edge", "--short-edge", "--width", "--height":
                guard mode == .imageUpscale else { throw CLIError("\(flag) 仅支持图片任务") }
                let pixels = try integer(value, for: flag, in: 1...32768)
                guard customSizing == nil else { throw CLIError("--long-edge、--short-edge、--width 和 --height 只能选一个") }
                customSizing = switch flag {
                case "--long-edge": .longEdge(pixels)
                case "--short-edge": .shortEdge(pixels)
                case "--width": .width(pixels)
                default: .height(pixels)
                }
            case "--fit-display":
                guard mode == .imageUpscale else { throw CLIError("--fit-display 仅支持图片任务") }
                if let preset = DisplayTarget.presets.first(where: { $0.name.lowercased() == value.lowercased() }) {
                    displayTarget = preset
                } else {
                    let parts = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
                    guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else {
                        throw CLIError("--fit-display 需要 WxH 或 4k|5k|6k")
                    }
                    let target = DisplayTarget(width: width, height: height, name: "自定尺寸")
                    guard target.isValid else { throw CLIError("--fit-display 的目标显示器尺寸必须在 1–32768 像素之间") }
                    displayTarget = target
                }
            case "--display-fit":
                guard mode == .imageUpscale, let fit = DisplayFit(rawValue: value) else {
                    throw CLIError("--display-fit 仅支持图片任务，值为 fill|fit")
                }
                displayFit = fit
            case "--format":
                guard mode == .imageUpscale else { throw CLIError("--format 仅支持图片任务") }
                guard let format = ImageOutputFormat(rawValue: value) else { throw CLIError("未知图片格式：\(value)") }
                options.selectImageOutputFormat(format)
            case "--quality":
                guard mode == .imageUpscale else { throw CLIError("--quality 仅支持图片任务") }
                guard stillQuality == nil else { throw CLIError("--quality 只能指定一次") }
                stillQuality = value
            case "--tiff-compression":
                guard mode == .imageUpscale else { throw CLIError("--tiff-compression 仅支持图片任务") }
                guard tiffCompression == nil else { throw CLIError("--tiff-compression 只能指定一次") }
                guard let compression = TIFFCompression(rawValue: value) else {
                    throw CLIError("--tiff-compression 需要 lzw、zip 或 none")
                }
                tiffCompression = compression
            case "--color-space":
                guard mode == .imageUpscale, let colorSpace = ImageColorSpace(rawValue: value) else {
                    throw CLIError("--color-space 仅支持图片任务，值为 source|srgb")
                }
                options.imageColorSpace = colorSpace
            case "--animated-format":
                guard mode == .imageUpscale else { throw CLIError("--animated-format 仅支持图片任务") }
                let format = AnimatedImage.Format(rawValue: value)
                guard value == "auto" || format != nil else { throw CLIError("未知动图格式：\(value)") }
                options.animatedImageFormat = format
            case "--protection-feather":
                usedPhotoFidelityOption = flag
                options.imageProtectionFeatherRadius = try integer(value, for: flag, in: PhotoFidelityProcessor.featherRange)
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
            case "--ai-strength":
                usedPhotoFidelityOption = flag
                options.imageAIStrength = try decimal(value, for: flag, in: 0...1)
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
            case "--pre-denoise", "--grain", "--grain-seed", "--sharpen", "--crop", "--crop-focus", "--crop-size":
                guard mode == .imageUpscale else { throw CLIError("\(flag) 仅支持静态图片任务") }
                guard photoFlags.insert(flag).inserted else { throw CLIError("请勿重复指定 \(flag)") }
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
                switch flag {
                case "--pre-denoise", "--sharpen":
                    guard let level = PhotoFilterLevel(rawValue: value) else {
                        throw CLIError("\(flag) 仅支持 off、light 或 standard")
                    }
                    if flag == "--pre-denoise" { options.photoAdjustments.preDenoise = level }
                    else { options.photoAdjustments.sharpen = level }
                case "--grain":
                    options.photoAdjustments.grainPercent = try integer(value, for: flag, in: 0...100)
                case "--grain-seed":
                    options.photoAdjustments.grainSeed = try integer(value, for: flag, in: PhotoAdjustments.seedRange)
                case "--crop":
                    guard let ratio = PhotoCrop.Ratio(rawValue: value) else {
                        throw CLIError("--crop 仅支持 off、free、16:9、3:2、4:3、1:1、9:16、2:3 或 3:4")
                    }
                    options.photoAdjustments.crop.ratio = ratio
                case "--crop-focus" where value == "center":
                    options.photoAdjustments.crop.position = .center
                default:
                    let pair = value.split(separator: ",", omittingEmptySubsequences: false)
                    guard pair.count == 2 else { throw CLIError("\(flag) 需要两个以逗号分隔的数值") }
                    let a = try decimal(String(pair[0]), for: flag, in: 0...1)
                    let b = try decimal(String(pair[1]), for: flag, in: 0...1)
                    if flag == "--crop-size" {
                        guard a > 0, b > 0 else { throw CLIError("--crop-size 宽高比例必须大于 0") }
                        options.photoAdjustments.crop.width = a
                        options.photoAdjustments.crop.height = b
                    } else {
                        options.photoAdjustments.crop.position = .focus
                        options.photoAdjustments.crop.x = a
                        options.photoAdjustments.crop.y = b
                    }
                }
            case "--scale":
                let scale: Int
                if mode.performsUpscale && options.customModelName == nil {
                    scale = try integer(value, for: flag, in: 2...4)
                } else {
                    scale = try integer(value, for: flag, in: 1...4)
                }
                options.scale = scale
                explicitScale = scale
            case "--engine":
                guard let engine = ImageProcessingEngine(rawValue: value) else { throw CLIError("未知图片引擎：\(value)") }
                options.imageEngine = engine
            case "--seed":
                options.generativeSeed = try integer(value, for: flag, in: 0...999_999)
                usedGenerativeOnlyOption = usedGenerativeOnlyOption ?? flag
            case "--color-alignment":
                guard let alignment = GenerativeColorAlignment(rawValue: value) else { throw CLIError("未知生成式校色：\(value)") }
                options.generativeColorAlignment = alignment
                usedGenerativeOnlyOption = usedGenerativeOnlyOption ?? flag
            case "--fps-factor":
                guard let factor = Int(value), factor == 2 || factor == 4 else {
                    throw CLIError("--fps-factor 必须是 2 或 4")
                }
                options.interpolationFactor = factor
                options.interpolationSettings.target = .factor
                sawFPSFactor = true
            case "--target-fps":
                guard mode.performsInterpolation, value == "60" || value == "120" else {
                    throw CLIError("--target-fps 仅支持 60 或 120，且只用于视频补帧")
                }
                options.interpolationSettings.target = value == "60" ? .fps60 : .fps120
                if !sawSlowMotion { options.interpolationSettings.slowMotionFactor = 1 }
                sawTargetFPS = true
            case "--interpolation-engine":
                guard mode.performsInterpolation, let engine = InterpolationEngine(rawValue: value) else {
                    throw CLIError("未知补帧引擎：\(value)，可用 rife|system")
                }
                options.interpolationSettings.engine = engine
                explicitInterpolationEngine = engine
            case "--slow-motion":
                guard mode.performsInterpolation, let factor = Int(value), [2, 4, 8].contains(factor) else {
                    throw CLIError("--slow-motion 必须是 2、4 或 8")
                }
                options.interpolationSettings.slowMotionFactor = factor
                if !sawTargetFPS { options.interpolationSettings.target = .factor }
                sawSlowMotion = true
            case "--model":
                if value.hasPrefix("custom:") {
                    let name = String(value.dropFirst("custom:".count))
                    guard !name.isEmpty else { throw CLIError("--model custom: 需要模型名称") }
                    guard let record = try CustomModelStore().record(named: name) else {
                        throw CLIError("缺少自定义模型：\(name)，请先运行 models import")
                    }
                    options.customModelName = record.name
                } else {
                    guard let model = UpscaleModel(rawValue: value) else { throw CLIError("未知模型：\(value)") }
                    options.customModelName = nil
                    options.model = model
                }
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
            case "--tile":
                guard let tile = Int(value), tile == 0 || (32...32_768).contains(tile) else {
                    throw CLIError("--tile 必须是 0（自动）或 32–32768 之间的整数")
                }
                options.tileSize = tile
                usedFaithfulOnlyOption = usedFaithfulOnlyOption ?? flag
            case "--deinterlace":
                guard !mode.expectsImages, ["auto", "off"].contains(value) else {
                    throw CLIError("--deinterlace 必须是 auto 或 off，且只用于视频")
                }
                options.videoInputHandling.deinterlace = value == "auto" ? .automatic : .off
            case "--hdr":
                guard !mode.expectsImages, ["sdr", "keep", "stop"].contains(value) else {
                    throw CLIError("--hdr 必须是 sdr、keep 或 stop，且只用于视频")
                }
                options.videoInputHandling.hdr = switch value {
                case "sdr": .convertToSDR
                case "keep": .keep
                default: .stop
                }
            case "--denoise":
                guard !mode.expectsImages, let level = VideoDenoiseLevel(rawValue: value) else {
                    throw CLIError("--denoise 必须是 off、light、medium 或 strong，且只用于视频")
                }
                options.videoInputHandling.denoise = level
            case "--output": options.outputDirectory = URL(fileURLWithPath: value, isDirectory: true)
            case "--chunk-gb": options.chunkStorageLimitGB = try decimal(value, for: flag, in: 1...64)
            case "--codec":
                guard let codec = VideoCodec(rawValue: value) else { throw CLIError("未知视频编码：\(value)") }
                options.videoCodec = codec
            case "--video-quality":
                guard let quality = VideoQuality(rawValue: value) else { throw CLIError("未知视频质量：\(value)") }
                options.videoQuality = quality
            case "--container":
                guard !mode.expectsImages, let container = VideoOutputContainer(rawValue: value) else {
                    throw CLIError("--container 仅支持视频，值为 auto|mp4|mov|mkv")
                }
                options.videoContainerSettings.container = container
            case "--range":
                guard !mode.expectsImages, rangeStart == nil, rangeEnd == nil else {
                    throw CLIError("--range 仅用于视频，不能与 --start 或 --end 混用")
                }
                let pair = value.split(separator: "-", omittingEmptySubsequences: false)
                guard pair.count == 2, !pair[0].isEmpty, !pair[1].isEmpty else {
                    throw CLIError("--range 需要起点-终点，例如 --range 0-3 --range 5-10")
                }
                guard ranges.count < VideoRangeSelection.maximumCount else {
                    throw CLIError("每个视频最多标记 \(VideoRangeSelection.maximumCount) 个区间")
                }
                ranges.append(VideoRange(start: try VideoRange.parse(String(pair[0]), field: "起点"),
                                         end: try VideoRange.parse(String(pair[1]), field: "终点")))
            case "--start", "--end":
                guard ranges.isEmpty else { throw CLIError("--start 或 --end 不能与 --range 混用") }
                guard flag == "--start" ? rangeStart == nil : rangeEnd == nil else {
                    throw CLIError("请用多个 --range 起点-终点 标记多段处理范围")
                }
                guard !mode.expectsImages else { throw CLIError("\(flag) 仅用于视频，指定只处理哪一段") }
                if flag == "--start" { rangeStart = value } else { rangeEnd = value }
            default: throw CLIError("未知选项：\(flag)")
            }
            index += 2
        }
        // Resolve against the final format, including an overridden preset,
        // regardless of the order of the three encoding arguments.
        if let stillQuality {
            options.imageCompression.qualityPercent = nil
            options.imageCompression.lossless = false
            if let quality = ImageOutputQuality(rawValue: stillQuality) {
                options.imageOutputQuality = quality
            } else if stillQuality == "lossless" {
                options.imageCompression.lossless = true
            } else if let percent = Int(stillQuality), String(percent) == stillQuality,
                      ImageCompression.qualityRange.contains(percent) {
                options.imageCompression.qualityPercent = percent
            } else {
                throw CLIError("--quality 需要 60–100 的整数、standard、high、maximum 或 lossless")
            }
        }
        if let tiffCompression {
            guard options.imageOutputFormat == .tiff else { throw CLIError("--tiff-compression 需要 --format tiff") }
            options.imageCompression.tiff = tiffCompression
        }
        if mode == .imageUpscale, let issue = options.imageCompression.validationIssue(for: options.imageOutputFormat) {
            throw CLIError("--quality：\(issue)")
        }
        if let displayTarget {
            guard explicitScale == nil, customSizing == nil else { throw CLIError("--fit-display 不能与 --scale 或自定义尺寸同时使用") }
            options.imageOutputSizing = .display(displayTarget, displayFit ?? .fill)
        } else if let customSizing {
            guard explicitScale == nil, displayFit == nil else { throw CLIError("自定义尺寸不能与 --scale 或 --display-fit 同时使用") }
            options.imageOutputSizing = customSizing
        } else if displayFit != nil {
            throw CLIError("--display-fit 需要 --fit-display")
        } else if explicitScale != nil {
            // An explicit scale also replaces a pixel size that came from a preset.
            options.imageOutputSizing = .scale
        }
        if sawTargetFPS && sawFPSFactor { throw CLIError("--target-fps 不能与 --fps-factor 同时使用") }
        if sawTargetFPS && sawSlowMotion { throw CLIError("--target-fps 不能与 --slow-motion 同时使用") }
        if sawDedupe, explicitInterpolationEngine == .rife {
            throw CLIError("--dedupe 只支持系统补帧引擎，请改用 --interpolation-engine system")
        }
        if let legacy = try VideoRange.parse(start: rangeStart, end: rangeEnd) { ranges = [legacy] }
        if let issue = VideoRangeSelection.issue(ranges) { throw CLIError(issue) }
        if let input { options.setVideoRanges(ranges, for: input) }
        // RIFE stays usable for exact 2x/4x targets; processing checks the ratio
        // once the source frame rate is known.
        if sawTargetFPS, explicitInterpolationEngine == nil { options.interpolationSettings.engine = .system }
        if let issue = options.validationIssue(for: mode), displayTarget != nil { throw CLIError(issue) }
        if mode != .imageUpscale && (options.imageEngine == .generative || usedGenerativeOnlyOption != nil) {
            throw CLIError("生成式引擎和参数仅支持 image 图片任务")
        }
        if photoFlags.contains("--crop-focus"), !options.photoAdjustments.crop.isActive {
            throw CLIError("--crop-focus 需要启用 --crop")
        }
        if photoFlags.contains("--crop-size"), options.photoAdjustments.crop.ratio != .free {
            throw CLIError("--crop-size 仅支持 --crop free")
        }
        if mode != .imageUpscale && usedPhotoFidelityOption != nil {
            throw CLIError("AI 强度与文字保护仅支持 image 图片任务")
        }
        if options.imageEngine == .generative {
            if let explicitScale, explicitScale != 4 {
                throw CLIError("生成式重绘固定为 4x，不能使用 --scale \(explicitScale)")
            }
            if let usedFaithfulOnlyOption {
                throw CLIError("生成式重绘不使用 \(usedFaithfulOnlyOption)")
            }
            options.scale = 4
            options.tileSize = 0
            options.useTTA = false
        } else if let usedGenerativeOnlyOption {
            throw CLIError("\(usedGenerativeOnlyOption) 仅用于 --engine generative")
        }
        return options
    }

    private static func printUsage(_ json: NDJSONStream?) {
        let usage = """
        JiGuang Vision 命令行工具

          jgv-cli [--json] 命令 …（也可将 --json 放在命令选项中）
          --json 以 NDJSON 逐行输出，包含 schema、sequence、command 和 event。
          处理事件包括 start、progress、result（input、output 或失败信息）和 summary。
          警告、错误和取消（cancelling、cancelled）也写入标准输出。退出码：成功 0，失败 1，部分失败 2，取消 130。
          示例：jgv-cli batch-image 照片 -- --json --scale 2
          如果输入名为 --json，请写作 ./--json，或将输出标记放在命令前。
          --output、--name-template、--preset 后的 --json 会保留为参数值。

          jgv-cli version
          jgv-cli benchmark [--json] [--show]（实测超分与补帧，输出 JSON 并刷新本机耗时校准。--show 仅读取上次报告和样例估时）
          jgv-cli check
          jgv-cli presets
          jgv-cli models list
          jgv-cli models import <.param/.bin/文件夹>… [--replace]
          jgv-cli models remove <名称>
          jgv-cli install-generative-models <VOSR ZIP 或目录>
          jgv-cli probe <视频或相机 RAW 原图>
          jgv-cli recommend <图片或视频> [更多同类素材…]
          jgv-cli compare <图片> [--output 目录] [照片调整、裁切、--ai-strength 与自动保护选项]
            [--preset 名称或文件] [--model 内置模型] [--scale 2|3|4 或指定像素] [--format png|tiff]
            [--color-space source|srgb] [--tile 分块] [--tta]
            左侧使用所选内置模型，右侧自动选择另一模型。默认展示 4 倍局部，预览不写拍摄信息。
          jgv-cli compare <视频> [--at 秒] [--scale 2|3|4] [--output 目录]
            [--left-model 模型] [--right-model 模型] [--center-x 0...1] [--center-y 0...1]
            [--left-denoise off|light|medium|strong] [--right-denoise off|light|medium|strong]
            [--left-deblock] [--right-deblock] [--left-deband] [--right-deband]
            从首帧起计时，默认为 0 秒、中心局部、2 倍。左上角坐标为 0,0。
            可比较两种内置模型，也可用同一模型对比不同的降噪、去方块或去色带设置。
          jgv-cli compare-engines <图片> [--model 模型] [--seed 数字] [--color-alignment adaptive|none] [--output 目录]
          jgv-cli audit-image <原图> <输出> --scale 1|2|3|4 [--engine faithful|generative]
          jgv-cli batch-image <图片或文件夹> [更多输入…] -- [图片处理选项]
          jgv-cli audit-video <原片> <输出> --scale 1|2|3|4 --expected-fps FPS [--expected-frames 数量]
          jgv-cli image <图片> [--preset 名称或 JSON 文件] [--engine faithful|generative] [--scale 1|2|3|4] [--model 模型或 custom:名称] [--output 目录]
          图片尺寸：--fit-display WxH|4k|5k|6k [--display-fit fill|fit]，或 --long-edge/--short-edge/--width/--height 像素（与 --scale 互斥）
          输出：--name-template 模板 [--preserve-folders] [--preserve-dates]
          模板变量：{name} {model} {scale} {width} {height} {date} {time} {mode} {fps}；其他写法按原样保留
          jgv-cli video-upscale <视频> [--preset 名称或 JSON 文件] [选项]
          jgv-cli interpolate <视频> [--preset 名称或 JSON 文件] [--fps-factor 2|4 | --target-fps 60|120] [--interpolation-engine rife|system] [--slow-motion 2|4|8] [选项]
          jgv-cli enhance <视频> [--preset 名称或 JSON 文件] [--scale 2|3|4] [--fps-factor 2|4 | --target-fps 60|120] [--interpolation-engine rife|system] [--slow-motion 2|4|8] [选项]

        模型：realesrgan-x4plus | realesrnet-x4plus | photo-fast | realesr-animevideov3 | realesrgan-x4plus-anime | custom:名称
        相机 RAW 输入（image / batch-image / compare）：
          DNG、NEF、CR3、ARW、RAF、ORF、RW2，具体机型与压缩方式需本机 macOS 支持。
          在本机显影为 16 位工作图，默认使用 Display P3，按 EXIF 方向转正。默认不写 GPS。
          内置忠实超分将 RAW 工作图直接转换为半精度模型输入，模型结果按 8 位输出。
          选择 16 位 TIFF 可保留原图插值和保护区域的高位深细节。
        图片输出（image / batch-image）：
          --format png|heic|jpeg|webp|avif|tiff|jpegxl（静态图默认 png，AVIF 需要系统支持，JPEG XL 需要 macOS 14）
          --animated-format auto|gif|apng|webp（动图的输出格式，默认 auto 与原图相同）
          --quality standard|high|maximum|60…100|lossless（默认 high，三档对应 80、90、97）
            JPEG、WebP、HEIC、AVIF、JPEG XL 静态图可选 60–100 的整数。100 仍是有损模式。
            lossless 仅适用于静态 WebP、JPEG XL。动图仍按三档处理，WebP 动图 maximum 为无损。
          --tiff-compression lzw|zip|none（16 位 TIFF，默认 LZW，none 表示无压缩）
          含透明像素的图片选择 JPEG 时自动改存 PNG。
        其他选项：
          --ai-strength 0...1（忠实图片：原图插值与 AI 输出的融合比例）
          以下照片调整默认关闭，仅用于忠实超分静态图片，保护框内保留原图插值。
          --pre-denoise off|light|standard（推理前降噪与去压缩块，强度为零时先清理再插值）
          --sharpen off|light|standard（融合后轻量锐化）
          --grain 0...100（自然微颗粒百分比） --grain-seed 0...4294967295（默认 42）
          --crop off|free|16:9|3:2|4:3|1:1|9:16|2:3|3:4（先裁切，再按倍率或像素输出，与适配显示器互斥）
          --crop-focus center|X,Y（默认居中，定向原图左上角为 0,0，右下角为 1,1，靠边时自动限位）
          --crop-size W,H（仅自由裁切，宽高占比均大于 0 且不超过 1，默认 0.8,0.8）
          例：jgv-cli image 照片.tif --crop 3:2 --crop-focus 0.8,0.5 --pre-denoise light --grain 20 --format tiff
          相机 RAW 显影后可直接送入半精度模型。模型结果为 8 位 RGB，高精度原图分量可通过 TIFF 插值或混合保留。
          --protect-text（忠实图片：自动检测文字区域，仅保留原图插值）
          --protect-faces（忠实图片：在本机检测人脸并保留原图插值）
          --protection-feather 0...64（保护框外侧的输出像素数，默认 4，0 为硬边）
          --tile 0 或 32...32768（0 为自动，仅显存不足时递减重试）
          --seed 0...999999
          --color-alignment adaptive|none
          --chunk-gb 1...64
          --resume（视频：保留并复用已编码分段）
          --tta
          --codec automatic|hevc|h264|hevc10|prores422|prores422hq
          --video-quality compact|balanced|high
          --container auto|mp4|mov|mkv（默认 auto）
          --no-subtitles（视频：不保留字幕与字体附件）
          --range 起点-终点（视频：可重复，按时间排序且不重叠，最多 \(VideoRangeSelection.maximumCount) 段，各自输出；不可混用 --start/--end）
            例如 --range 0-3 --range 00:05-00:10.5，含起点、不含终点，--resume 接续未完成区间
          --start 时间 --end 时间（视频：只处理这一段，从第一帧画面算起；写秒数或 [时:]分:秒，可只写一个）
          视频画面选项也适用于视频 compare 和 audit-video。先定方向、再翻转、最后在推理前裁切。
          --rotate auto|0|90|180|270（默认 auto 采用来源旋转和镜像。指定角度则从原始像素顺时针旋转）
          --flip-horizontal  --flip-vertical（可同时使用，单独使用时按 0° 覆写，不能与 --rotate auto 混用）
          --crop off|auto|上:右:下:左（默认 off。auto 全片多点检测黑边，不确定时保留画面）
            边距为转正后以左上角为原点的非负整数像素，例如 --crop 12:0:12:0。奇数宽高从右、下收去 1 像素。
          --crop-aspect 宽:高（如 16:9，按显示比例居中裁切，计入非方形像素，不能与 --crop 混用）
            compare 的区域中心以裁切后的画面为准，audit-video 请传入处理时相同的画面选项。
          --deinterlace auto|off（隔行视频，默认 auto）
          --hdr sdr|keep|stop（HDR 视频转换为 SDR、保留 HDR 或停止，默认 sdr；keep 只用于系统补帧）
          --denoise off|light|medium|strong（素材清理，默认 off）
          --deblock（去压缩方块） --deband（去色带）
          --dedupe（系统补帧前合并短重复帧）
          --strip-metadata（图片或视频：不保留拍摄/媒体元数据）
          --keep-location（图片：在保留拍摄信息时包含 GPS 与城市国家字段）
          --color-space source|srgb（图片：跟随原图或兼容 sRGB）
        """
        if let json { json.result(["usage": usage]) } else { print(usage) }
    }

    private static func versionString() -> String {
        let executableDirectory = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
            .standardizedFileURL
            .deletingLastPathComponent()
        let packagedInfo = executableDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: packagedInfo),
           let properties = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
           ) as? [String: Any],
           let version = properties["CFBundleShortVersionString"] as? String,
           !version.isEmpty {
            return version
        }

        return "开发版"
    }
}

private struct CLIError: LocalizedError {
    let message: String
    let exitCode: Int32
    let code: String
    init(_ message: String, exitCode: Int32 = 1, code: String = "invalid_arguments") {
        self.message = message
        self.exitCode = exitCode
        self.code = code
    }
    var errorDescription: String? { message }
}

/// Turns the first SIGINT or SIGTERM into cancellation of the running command
/// so external tools stop and partial outputs are cleaned up; a second signal
/// exits immediately.
private final class CLIInterruption: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var sources: [DispatchSourceSignal] = []

    init(cancelling work: Task<Void, Error>, json: NDJSONStream?) {
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .global(qos: .userInitiated))
            source.setEventHandler { [weak self] in
                guard let self else { return }
                if self.markRequested() {
                    if let json {
                        json.cancelling()
                    } else {
                        FileHandle.standardError.write(Data("\n正在取消并清理临时文件…（再按一次 Ctrl-C 立即退出）\n".utf8))
                    }
                    work.cancel()
                } else {
                    exit(130)
                }
            }
            source.resume()
            sources.append(source)
        }
    }

    var wasRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    /// Returns true for the first request only.
    private func markRequested() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !requested else { return false }
        requested = true
        return true
    }
}
