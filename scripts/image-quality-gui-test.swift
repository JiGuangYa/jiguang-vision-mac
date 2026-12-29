import AppKit
import JiGuangVisionCore
import SwiftUI

/// Exercise the real inspector bindings, preview loader, AppModel and queue
/// without adopting the user's defaults, opening a window or requiring AX.
@main @MainActor
private enum ImageQualityGUIChecks {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func main() async {
        do {
            let env = ProcessInfo.processInfo.environment
            guard CommandLine.arguments.count == 3, GUISmokeSession.current != nil,
                  let path = env["JGV_UI_SMOKE_TEST_ROOT"], env["HOME"] == path, env["CFFIXED_USER_HOME"] == path,
                  env["JGV_DISABLE_UPDATES"] == "1", env["JGV_ISOLATED_TOOL_DISCOVERY"] == "1" else {
                throw Failure("必须使用隔离家目录和本机测试资源")
            }
            let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
            let input = URL(fileURLWithPath: CommandLine.arguments[2]).resolvingSymlinksInPath()
            guard input.deletingLastPathComponent() == root else { throw Failure("素材应在测试目录内") }
            for kind in [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory] {
                guard let url = FileManager.default.urls(for: kind, in: .userDomainMask).first,
                      url.resolvingSymlinksInPath().path.hasPrefix(root.path + "/") else {
                    throw Failure("系统目录未隔离")
                }
            }
            _ = NSApplication.shared.setActivationPolicy(.prohibited)
            try await run(input, root: root)
        } catch {
            FileHandle.standardError.write(Data("图片质量界面验收失败：\(error)\n".utf8))
            exit(1)
        }
    }

    static func run(_ input: URL, root: URL) async throws {
        let model = AppModel()
        guard model.processInstanceLease.isHeld, model.settingsStore == nil,
              model.toolStatus.coreMLUpscaleReady else { throw Failure("测试实例未隔离或模型未就绪") }
        let catalog = DisplayCatalog()
        let actions = InspectorActions(model: model, displayCatalog: catalog, openImageProtectionEditor: {})
        let host = NSHostingView(rootView: InspectorPanel(
            model: model, displayCatalog: catalog, openImageProtectionEditor: {}
        ).frame(width: 360, height: 760))
        host.layoutSubtreeIfNeeded()
        let controls = ImageOutputBindings(options: actions.options)
        func display() -> ImageSizePresentation { ImageSizePresentation(model: model, animations: [:]) }
        func estimate() throws -> ImageOutputSizeEstimate {
            guard case .estimate(let value, false) = display() else { throw Failure("未显示当前图片的估算区间") }
            return value
        }
        guard case .message = display() else { throw Failure("未选择素材时显示了旧区间") }
        for format in [ImageOutputFormat.jpeg, .webp, .tiff] {
            model.clearFiles()
            let output = root.appendingPathComponent("gui-\(format.rawValue)", isDirectory: true)
            model.options = ProcessingOptions(model: .photoFast, outputDirectory: output)
            model.openExternalURLs([input])
            guard let url = model.browsingURL else { throw Failure("未载入测试图片") }
            model.workspacePreviewDidStart(url)
            guard case .message = display() else { throw Failure("切换图片时显示了旧区间") }
            let media = try await WorkspaceMediaLoader.shared.load(url)
            model.workspacePreviewDidFinish(url, media: media)
            controls.format.wrappedValue = format
            if format == .jpeg {
                let initial = try estimate()
                guard controls.percent.wrappedValue == 90, initial.width == 448, initial.height == 320 else {
                    throw Failure("默认档位或原生倍率错误")
                }
                controls.quality.wrappedValue = .maximum
                guard controls.percent.wrappedValue == 97 else { throw Failure("最高档位错误") }
                controls.percent.wrappedValue = 74
                let low = try estimate()
                guard low.bytes.upperBound < initial.bytes.upperBound, controls.quality.wrappedValue == nil,
                      model.options.imageCompression.qualityPercent == 74 else { throw Failure("滑块未更新估算或设置") }
                model.options.imageOutputSizing = .longEdge(336)
                guard try estimate().width == 336 else { throw Failure("长边修改未改变体积预估") }
                model.options.imageOutputSizing = .scale
                let preset = ProcessingPreset(name: "锁定设置", mode: .imageUpscale,
                    options: ProcessingOptions(imageOutputFormat: .tiff, imageCompression: .init(tiff: .zip)))
                model.lockQueueSelection(to: preset)
                guard case .estimate(let locked, true) = display(), locked.basis.contains("ZIP") else {
                    throw Failure("锁定素材没有使用自己的预设估算")
                }
                model.lockQueueSelection(to: nil)
                guard try estimate() == low else { throw Failure("解除锁定后预估未恢复") }
                print("界面默认 \(initial.rangeText)，自定 74% \(low.rangeText)，锁定 ZIP \(locked.rangeText)")
            } else if format == .webp {
                controls.percent.wrappedValue = 88
                let lossy = try estimate()
                controls.options.imageCompression.lossless.wrappedValue = true
                guard try estimate().bytes.upperBound > lossy.bytes.upperBound else { throw Failure("无损预估未更新") }
                controls.format.wrappedValue = .jpeg
                guard !model.options.imageCompression.lossless, controls.percent.wrappedValue == 88 else {
                    throw Failure("切换 JPEG 后保留了无损模式或丢失质量")
                }
                controls.format.wrappedValue = .webp
                controls.options.imageCompression.lossless.wrappedValue = true
            } else {
                let lzw = try estimate()
                controls.options.imageCompression.tiff.wrappedValue = .none
                let raw = try estimate()
                controls.options.imageCompression.tiff.wrappedValue = .zip
                let zip = try estimate()
                guard lzw.bytes != raw.bytes, raw.bytes != zip.bytes, zip.basis.contains("ZIP") else {
                    throw Failure("TIFF 压缩方式未改变预估")
                }
            }
            host.layoutSubtreeIfNeeded()
            guard model.canStart, await model.beginProcessing(preservingCompletedOutputs: false) else {
                throw Failure("无法开始处理 \(model.alertMessage ?? "")")
            }
            let deadline = ContinuousClock.now + .seconds(40)
            while model.isProcessing {
                guard ContinuousClock.now < deadline else {
                    model.cancel()
                    throw Failure("等待输出超时")
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard model.failedItems.isEmpty, model.completedOutputs.count == 1,
                  model.completedOutputs[0].pathExtension == format.fileExtension,
                  model.live.logLines.contains(where: { $0.contains("span-photo-x2") }) else {
                throw Failure("未使用 SPAN 完成 \(format.title) 输出 \(model.live.logLines.suffix(8))")
            }
            print("界面实际输出 \(format.title) \(model.completedOutputs[0].lastPathComponent)")
        }
        model.clearFiles()
        guard case .message = display() else { throw Failure("清空队列后估算未清除") }
        withExtendedLifetime(host) {}
    }
}
