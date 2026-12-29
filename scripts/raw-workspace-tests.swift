import AppKit
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers

/// Exercise actual workspace commands without showing a modal system picker
/// or using the user's pasteboard, defaults, history or recovery store.
@MainActor
private final class CameraPanel: AppDialogPresenting {
    var picked = [URL]()
    var panel: AppOpenPanel?
    func choose(_ dialog: AppDialog) -> Int { 0 }
    func chooseItems(_ request: AppOpenPanel) -> [URL] {
        panel = request
        return picked
    }
    func chooseText(_ dialog: AppDialog, initialValue: String) -> String? { nil }
    func chooseSaveLocation(_ panel: AppSavePanel) -> URL? { nil }
}

@main
@MainActor
private enum CameraWorkspace {
    static func require(_ valid: Bool, _ reason: String) throws {
        if !valid { throw ProcessorError.invalidMedia(reason) }
    }

    static func wait(_ reason: String, until done: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !done() {
            try require(ContinuousClock.now < deadline, reason)
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func main() async {
        do {
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL
            let home = root.appendingPathComponent("home", isDirectory: true)
            let env = ProcessInfo.processInfo.environment
            try require(env["JGV_UI_SMOKE_TEST_ROOT"] == home.path && env["HOME"] == home.path &&
                        env["CFFIXED_USER_HOME"] == home.path && env["JGV_DISABLE_UPDATES"] == "1" &&
                        env["JGV_ISOLATED_TOOL_DISCOVERY"] == "1", "原生 RAW 验收未隔离")
            for kind: FileManager.SearchPathDirectory in [.applicationSupportDirectory, .cachesDirectory] {
                let url = FileManager.default.urls(for: kind, in: .userDomainMask).first
                try require(url?.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path + "/") == true,
                            "无法隔离用户资料")
            }
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
            try await exercise(root)
        } catch {
            FileHandle.standardError.write(Data("原生相机验收失败：\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func exercise(_ root: URL) async throws {
        let files = root.appendingPathComponent("inputs")
        let first = files.appendingPathComponent("vertical.dNg")
        let second = files.appendingPathComponent("nested/level.DNG")
        let panel = CameraPanel()
        let model = AppModel(dialogs: panel)
        defer { model.closePreview() }
        try require(model.processInstanceLease.isHeld && model.toolStatus.imageReady, "图片工具或应用实例锁未就绪")
        panel.picked = [files]
        model.chooseFolder()
        try await wait("递归扫描超时") { !model.isScanningFiles }
        try require(panel.panel?.canChooseDirectories == true && Set(model.selectedFiles) == [first, second], "工作区遗漏子目录 RAW")
        model.clearFiles()
        panel.picked = [first]
        model.chooseFiles()
        try require(panel.panel?.allowedContentTypes.contains(.rawImage) == true &&
                    panel.panel?.allowsMultipleSelection == true && model.selectedFiles == [first], "文件面板未接收 RAW")
        model.clearFiles()
        model.mode = .videoUpscale
        // File-URL drops, Finder services and Open With share this entry.
        model.openExternalURLs([first, second])
        try require(model.mode == .imageUpscale && model.selectedFiles == [first, second], "外部打开 RAW 未切换为图片")
        model.selectBrowsingFile(first)
        model.workspacePreviewDidStart(first)
        let preview = try await WorkspaceMediaLoader.shared.load(first)
        model.workspacePreviewDidFinish(first, media: preview)
        try await wait("图片工具或预览未就绪") { model.canStart && model.canGeneratePreview }
        try require(model.workspacePreviewPixelSize == CGSize(width: 256, height: 384) &&
                    model.workspacePreviewSourceRevision == preview.sourceRevision, "工作区显示尺寸或素材版本错误")
        model.generatePreview()
        await model.previewTask?.value
        guard let comparison = model.previewComparison else {
            throw ProcessorError.invalidMedia(model.alertMessage ?? "未生成双模型预览")
        }
        try require(ImageMetadata.sourceProperties(at: comparison.originalURL)?[kCGImagePropertyDepth] as? Int == 16 &&
                    ComparisonImagePipeline.pixelSize(at: comparison.leftURL) == .init(width: 1280, height: 1280) &&
                    ComparisonImagePipeline.pixelSize(at: comparison.rightURL) == .init(width: 1280, height: 1280),
                    "双模型审片未使用定向原图")
        model.closePreview()
        try require(!FileManager.default.fileExists(atPath: comparison.workingDirectory.path), "预览临时目录未回收")
        let output = root.appendingPathComponent("workspace-results")
        let locked = ProcessingPreset(name: "三倍兼容 JPEG", mode: .imageUpscale,
            options: .init(imageOutputFormat: .jpeg, scale: 3, model: .anime, imageColorSpace: .sRGB))
        model.options = ProcessingOptions(outputDirectory: output)
        model.selectQueueItems([second])
        model.lockQueueSelection(to: locked)
        try require(await model.beginProcessing(preservingCompletedOutputs: false), "未能提交 RAW 队列")
        await model.processingTask?.value
        let records = try await model.historyStore.load()
        let results = model.imageResults
        guard model.failedItems.isEmpty, records.count == 2, results.count == 2, let firstResult = results.first(where: { $0.input == first }),
              let secondResult = results.first(where: { $0.input == second }) else {
            throw ProcessorError.invalidMedia("RAW 结果缺失：\(model.failedItems) \(model.live.logLines.suffix(4))")
        }
        try require(firstResult.reviewModelTitle == UpscaleModel.general.title && firstResult.title == "原图 256×384 → 结果 512×768"
                    && firstResult.output.pathExtension == "png" && secondResult.reviewModelTitle == UpscaleModel.anime.title
                    && secondResult.title == "原图 384×256 → 结果 1152×768" && secondResult.output.pathExtension == "jpg"
                    && records.first(where: { $0.input == second })?.options.imageColorSpace == .sRGB,
                    "审片尺寸、标签和历史未使用每项实际配方：\(results.map(\.reviewLabel))")
        print("原生 AppModel 通过文件面板请求、递归扫描、外部打开、实时预览、双模型和历史测试")
        for result in results { print(result.title, result.reviewModelTitle, result.output.pathExtension) }
    }
}
