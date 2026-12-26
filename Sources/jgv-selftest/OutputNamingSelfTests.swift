import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runOutputNamingTests(into failures: inout [String]) {
        let source = URL(fileURLWithPath: "/tmp/根/子/😀.png")
        let plan = ImageTargetPlan.plan(sourceWidth: 1000, sourceHeight: 500, sizing: .longEdge(2048), scale: 2)
        check(plan.finalWidth == 2048 && plan.finalHeight == 1024 && plan.requestedScale == 4, "长边尺寸保持比例并选择 2x", into: &failures)
        check(ImageTargetPlan.plan(sourceWidth: 1000, sourceHeight: 500, sizing: .shortEdge(1), scale: 2).finalHeight == 1, "短边 1 像素边界", into: &failures)
        let giant = ImageTargetPlan.plan(sourceWidth: 100, sourceHeight: 50, sizing: .width(32768), scale: 2)
        check(giant.finalWidth == 32768 && giant.finalHeight == 16384 && giant.exceedsModel && giant.outputLimitExceeded, "自定义尺寸超过 4x 标记 Lanczos", into: &failures)
        let naming = OutputNaming(nameTemplate: "{name}/{model}:{width}😀..", preserveFolderStructure: true, folderRoots: [URL(fileURLWithPath: "/tmp/根")])
        let rendered = naming.renderedBaseName(input: source, mode: .imageUpscale, model: .general, scale: 2, width: plan.finalWidth, height: plan.finalHeight, fps: nil)
        check(rendered == "😀-realesrgan-x4plus-2048😀", "模板清洗路径和冒号并保留 Unicode", into: &failures)
        let long = OutputNaming.sanitize(String(repeating: "😀", count: 200), maxUTF8Bytes: 240)
        check(long.utf8.count <= 240 && String(data: Data(long.utf8), encoding: .utf8) != nil, "模板 UTF-8 截断不破坏 emoji", into: &failures)
        let outputRoot = URL(fileURLWithPath: "/tmp/jgv-output-\(UUID().uuidString)", isDirectory: true)
        let nested = naming.outputDirectory(for: URL(fileURLWithPath: "/tmp/根/子/😀.png"), override: outputRoot)
        check(nested.path.hasPrefix(outputRoot.path) && nested.pathComponents.suffix(2).elementsEqual(["根", "子"]), "相对文件夹路径重建且不逃出输出目录", into: &failures)
        let literalSource = URL(fileURLWithPath: "/tmp/{model}.png")
        let literal = OutputNaming(nameTemplate: "{name}-{model}").renderedBaseName(input: literalSource, mode: .imageUpscale, model: .general, scale: 2, width: 1, height: 1, fps: nil, date: Date(timeIntervalSince1970: 0))
        check(literal == "{model}-realesrgan-x4plus", "模板一次扫描，不二次替换文件名占位符", into: &failures)
        let dated = OutputNaming(nameTemplate: "{date}-{time}").renderedBaseName(input: source, mode: .imageUpscale, model: .general, scale: 2, width: 1, height: 1, fps: nil, date: Date(timeIntervalSince1970: 0))
        let local = DateFormatter()
        local.locale = Locale(identifier: "en_US_POSIX")
        local.dateFormat = "yyyy-MM-dd-HH-mm-ss"
        check(dated == local.string(from: Date(timeIntervalSince1970: 0)), "模板日期时间使用处理时刻", into: &failures)
        let sameA = OutputNaming(nameTemplate: "{name}", preserveFolderStructure: true, folderRoots: [URL(fileURLWithPath: "/tmp/A/照片"), URL(fileURLWithPath: "/tmp/B/照片")])
        let aDir = sameA.outputDirectory(for: URL(fileURLWithPath: "/tmp/A/照片/x/a.png"), override: outputRoot)
        let bDir = sameA.outputDirectory(for: URL(fileURLWithPath: "/tmp/B/照片/x/b.png"), override: outputRoot)
        check(aDir.path != bDir.path && aDir.path.contains("照片") && bDir.path.contains("照片-2"), "同名扫描根目录使用稳定后缀区分", into: &failures)
        let threeRoots = OutputNaming(preserveFolderStructure: true, folderRoots: ["/tmp/A/照片", "/tmp/B/照片", "/tmp/照片-2"].map { URL(fileURLWithPath: $0) })
        let rootNames = Set(["/tmp/A/照片/a.png", "/tmp/B/照片/a.png", "/tmp/照片-2/a.png"].map {
            threeRoots.outputDirectory(for: URL(fileURLWithPath: $0), override: outputRoot).lastPathComponent
        })
        check(rootNames.count == 3, "编号后的根目录名不与真实同名目录相撞", into: &failures)
        let photo = ImageTargetPlan.plan(sourceWidth: 6000, sourceHeight: 4000, sizing: .scale, scale: 4)
        check(!photo.outputLimitExceeded, "按倍率放大不受指定像素的总像素上限影响", into: &failures)
        let strip = ImageTargetPlan.plan(sourceWidth: 100, sourceHeight: 30_000, sizing: .width(32_768), scale: 2)
        check(strip.outputLimitExceeded, "极长图片指定宽度时超出上限", into: &failures)
        let clip = URL(fileURLWithPath: "/tmp/clip.mov")
        let systemRate = InterpolationSettings(engine: .system, target: .fps60)
        let systemDefault = MediaProcessor().suggestedOutputURL(for: clip, mode: .videoInterpolate, options: ProcessingOptions(interpolationSettings: systemRate))
        check(systemDefault.lastPathComponent == "clip-System-60FPS.mp4", "系统补帧的默认文件名写明引擎和目标帧率", into: &failures)
        let systemTemplate = MediaProcessor().suggestedOutputURL(
            for: clip, mode: .videoInterpolate,
            options: ProcessingOptions(interpolationSettings: systemRate, outputNaming: OutputNaming(nameTemplate: "{name}-{model}-{scale}x-{fps}")),
            width: 1920, height: 1080, fps: 59.94005994
        )
        check(systemTemplate.lastPathComponent == "clip-System-1x-59.94.mp4", "补帧模板使用实际引擎和输出帧率", into: &failures)
        do {
            let old = try JSONDecoder().decode(ProcessingOptions.self, from: Data("{}".utf8))
            check(old.outputNaming == OutputNaming() && old.imageOutputSizing == .scale, "旧设置缺少新结构时使用默认值", into: &failures)
            let options = ProcessingOptions(outputNaming: naming)
            let roundTrip = try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options))
            check(roundTrip.outputNaming == naming, "命名设置恢复记录往返", into: &failures)
            let snapshot = DiagnosticPrivacy.makeSnapshot(applicationVersion: "test", applicationBuild: "0", operatingSystem: "test", mode: .imageUpscale, options: options, isProcessing: false, isScanning: false, inputSummary: DiagnosticPrivacy.summarizeInputs([]), completedOutputCount: 0, failureMessages: [], toolStatus: ToolchainStatus(ffmpeg: nil, ffprobe: nil, realESRGAN: nil, realESRGANModels: nil, rife: nil, rifeModel: nil), bundleResourceURL: nil, interruptedRemainingCount: 0, interruptedCompletedCount: 0, recoveryWarningCount: 0, logLineCount: 0)
            let report = DiagnosticPrivacy.redactedReport(from: snapshot)
            check(!report.contains("{name}") && !report.contains("/tmp/根"), "脱敏诊断不包含模板文字和扫描根目录", into: &failures)
        } catch { check(false, "命名设置恢复记录往返", into: &failures) }
    }
}
