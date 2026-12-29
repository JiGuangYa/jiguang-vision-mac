import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func runComparisonTests(into failures: inout [String]) async {
        checkComparisonGeometry(into: &failures)
        checkVideoFrameComparison(into: &failures)
        checkReviewControls(into: &failures)
        let root = URL(fileURLWithPath: "/tmp/jgv-phase4/selftest-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            try await checkComparisonPipeline(root: root, into: &failures)
            let inputs = ["a", "c"].map { root.appendingPathComponent("\($0).png") }
            let pairs = inputs.map { BatchProcessingCompletion(input: $0, output: $0.appendingPathExtension("heic")) }
            let report = BatchProcessingReport(completions: pairs, failures: [])
            check(report.completions.map(\.input) == inputs && report.outputs == pairs.map(\.output),
                  "结果配对保持输入顺序与原有 outputs", into: &failures)
            check(BatchProcessingReport(outputs: report.outputs, failures: []).outputs == report.outputs,
                  "旧报告构造方式兼容", into: &failures)
            try await checkComparisonBatches(root: root, into: &failures)
        } catch { failures.append("结果对比自检异常：\(error)") }
    }

    static func checkReviewControls(into failures: inout [String]) {
        var state = ComparisonReviewState()
        state.mode = .grid
        let panes = ComparisonReviewState.cells(count: 5, selected: 3)
        check(panes.map(\.index) == [3, 4, 0, 1] && panes.allSatisfy { !$0.original },
              "四宫格以当前选择开始，四个不同结果循环排布", into: &failures)
        let pair = ComparisonReviewState.cells(count: 2, selected: 0)
        check(pair.map(\.index) == [0, 1, 0, 1] && pair.map(\.original) == [false, false, true, true]
              && ComparisonReviewState.cells(count: 0, selected: 0).isEmpty, "双模型以对应原图补位，空结果不伪造内容", into: &failures)
        let same = ComparisonReviewState.cells(count: 2, selected: 1, shareSource: { _, _ in true })
        check(same.map(\.index) == [1, 0, 1] && same.map(\.original) == [false, false, true]
              && ComparisonReviewState.cells(count: -1, selected: 0).isEmpty
              && ComparisonReviewState.cells(count: Int.max, selected: Int.max - 1).map(\.index) == [Int.max-1, 0, 1, 2],
              "同一来源只补一格原图，数量越界时不创建无效区间", into: &failures)
        let pane = state.paneSize(in: CGSize(width: 801, height: 601))
        check(pane == CGSize(width: 400, height: 300), "四宫格按两个轴分配等大画布", into: &failures)
        let images = [ComparisonPixelSize(width: 3200, height: 1800), .init(width: 1900, height: 2400),
                      .init(width: 1300, height: 1300), .init(width: 2000, height: 1800)]
        let offset = CGSize(width: 35, height: -60)
        for scale in [1, 2, 4] {
            state.actualPixels(scale)
            state.move(to: offset, images: images, pane: pane, backing: 2)
            check(images.allSatisfy { image in
                let viewport = state.viewport(for: image, pane: pane, backing: 2)
                guard let crop = viewport.crop(imageSize: image, rasterSize: image) else { return false }
                return viewport.offset == offset && abs(2 * crop.frame.width / crop.pixels.width - CGFloat(scale)) < 0.0001
            }, "四个不同尺寸结果同步平移，物理像素倍率 \(scale)", into: &failures)
        }
        state.actualPixels(2)
        check(state.pan == CGSize(width: 17.5, height: -30), "从四倍回到两倍时保持同一处画面居中", into: &failures)
        state.magnify(by: 2)
        check(state.pan == offset && state.pixelMultiplier == 4, "触控缩放和预设倍率联动保持中心点", into: &failures)
        check(state.key(code: 49, down: true) == .consume && state.holdingOriginal,
              "按住空格显示对应原图", into: &failures)
        _ = state.key(code: 49, down: true, repeated: true)
        check(state.holdingOriginal && state.key(code: 49, down: false, modified: true) == .consume
              && !state.holdingOriginal, "忽略空格连发，更改修饰键后松开也恢复", into: &failures)
        _ = state.key(code: 49, down: true)
        state.releaseKeys()
        check(!state.holdingOriginal && state.key(code: 49, down: true, modified: true) == .pass,
              "窗口失焦恢复原状态，不拦截系统组合键", into: &failures)
        check(state.key(code: 123, down: true) == .previous && state.key(code: 125, down: true) == .next
              && state.key(code: 126, down: true, shift: true) == .pan(CGSize(width: 0, height: -64))
              && ComparisonReviewState.neighbor(0, count: 5, next: false) == 4
              && ComparisonReviewState.neighbor(4, count: 5, next: true) == 0
              && ComparisonReviewState.neighbor(0, count: 1, next: true) == nil,
              "方向键循环切换、换挡键平移，单项无越界", into: &failures)
        state.fit()
        check(state.pan == .zero && state.pixelMultiplier == nil && state.relativeZoom == 1,
              "适应窗口同时重置平移与缩放", into: &failures)
    }

    private static func checkVideoFrameComparison(into failures: inout [String]) {
        let probe = MediaProbe(width: 640, height: 480, fps: 12, duration: 2, frameCount: 24,
                               audioStreamCount: 0, videoStartTime: 5)
        var request = ComparisonVideoRequest(seconds: 1.25, center: CGPoint(x: 0, y: 1))
        let frame = try? request.sample(in: probe)
        check(frame?.frame == 15 && frame?.x == 0 && frame?.y == 160 && frame?.side == 320,
              "视频对比按第一帧计时并裁切同一原生像素区域", into: &failures)
        check((try? ComparisonVideoRequest(seconds: 0.24999999).sample(in: probe).frame) == 2
              && (try? ComparisonVideoRequest(seconds: 0.25).sample(in: probe).frame) == 3,
              "帧起点之前不可提前进入下一帧", into: &failures)
        let timeline = VariableFrameTimeline(timestamps: [2.75, 2.8, 2.95, 3.1, 3.45, 3.85, 4, 4.5, 4.7], endTime: 4.75)
        let vfr = MediaProbe(width: 192, height: 384, fps: 10, duration: 2, frameCount: 20,
                             audioStreamCount: 0, videoStartTime: 2.75,
                             source: VideoSourceTraits(orientation: .counterclockwise, timeline: timeline))
        let moments = [0.0, 0.05, 0.349999, 0.35, 1.999999].map { seconds in
            try? ComparisonVideoRequest(seconds: seconds).sample(in: vfr).frame
        }
        check(moments == [0, 1, 2, 3, 8], "变帧率按原始显示时间取帧，保留短帧和末帧", into: &failures)
        check([-1, .nan, .infinity, 2, 3].allSatisfy { seconds in
            (try? ComparisonVideoRequest(seconds: seconds).sample(in: probe)) == nil
        }, "视频参考帧拒绝越界和非有限秒数", into: &failures)
        request.right = request.left
        check((try? request.validate()) == nil, "对比拒绝完全相同的双侧设置", into: &failures)
        request.right.denoise = .strong
        request.useTTA = true
        request.tileSize = 128
        let inference = request.options(for: request.right, directory: URL(fileURLWithPath: "/tmp"))
        check(inference.useTTA && inference.tileSize == 128 && inference.model == request.right.model
              && inference.scale == request.scale, "预览推理使用所选分块、增强与模型倍率", into: &failures)
        let configuration = request.right.applying(to: ProcessingOptions(customModelName: "old", protectImageText: true))
        check((try? request.validate()) != nil && configuration.customModelName == nil
              && configuration.videoInputHandling.denoise == .strong && configuration.protectImageText,
              "同模型不同降噪可选用，不覆盖其他图片配置", into: &failures)
    }

    private static func checkComparisonGeometry(into failures: inout [String]) {
        for (size, backing, zoom, expected) in [
            (CGSize(width: 42, height: 42), CGFloat(2), CGFloat(1), 128),
            (CGSize(width: 1000, height: 700), 2, 1, 2048),
            (CGSize(width: 1000, height: 700), 2, 2, 4096),
            (CGSize(width: 10000, height: 8000), 3, 12, 32768)
        ] {
            check(ComparisonResolution.targetPixelDimension(viewSize: size, backingScale: backing, zoom: zoom) == expected,
                  "对比分辨率档位 \(expected)", into: &failures)
        }
        let canvas = CGSize(width: 800, height: 300)
        for size in [ComparisonPixelSize(width: 8000, height: 4000), ComparisonPixelSize(width: 4000, height: 8000)] {
            for scale: CGFloat in [1, 1.1, 1.15] {
                for split in [false, true] {
                    let zoom = ComparisonResolution.actualPixelZoom(imageSize: size, canvasSize: canvas,
                        sideBySide: split, padding: 18, backingScale: 2, interfaceScale: scale)
                    let pane = CGSize(width: (split ? 399.5 : 800) - 36, height: 264)
                    check(ComparisonResolution.targetPixelDimension(viewSize: pane, backingScale: 2 * scale,
                        zoom: zoom, imageSize: size) == 8192, "1:1 保留 8192 档（含并排及界面倍率）", into: &failures)
                    let fit = min(pane.width / CGFloat(size.width), pane.height / CGFloat(size.height))
                    check(abs(fit * zoom * 2 * scale - 1) < 0.000001, "1:1 每个源像素对应一个物理像素", into: &failures)
                }
            }
        }
        check(ComparisonResolution.targetPixelDimension(viewSize: CGSize(width: 1000, height: 200), backingScale: 2,
            zoom: 1, imageSize: ComparisonPixelSize(width: 4000, height: 8000)) == 512,
              "竖图按实际适应高度选档", into: &failures)
        let landscape = ComparisonPixelSize(width: 400, height: 200)
        let limits = ComparisonResolution.panLimits(imageSize: landscape, canvasSize: canvas, sideBySide: false, padding: 18, zoom: 1.5)
        check(limits == CGSize(width: 14, height: 66), "平移限制数值", into: &failures)
        check(ComparisonResolution.clampedPan(CGSize(width: 9000, height: -9000), limits: limits) == CGSize(width: 14, height: -66),
              "超范围平移钳制", into: &failures)
        check(ComparisonResolution.clampedPan(CGSize(width: CGFloat.infinity, height: CGFloat.nan), limits: limits) == .zero,
              "非有限平移回退零", into: &failures)
        check(ComparisonResolution.panLimits(imageSize: ComparisonPixelSize(width: 200, height: 400), canvasSize: canvas,
            sideBySide: false, padding: 18, zoom: 1.5) == CGSize(width: 0, height: 66), "黑边轴固定居中", into: &failures)
        check(ComparisonResolution.panLimits(imageSize: landscape, canvasSize: canvas, sideBySide: true, padding: 18, zoom: 2)
            == CGSize(width: 181.75, height: 49.75), "左右并排同步平移限制", into: &failures)
        var valid = true
        var mappings = 0
        for image in [ComparisonPixelSize(width: 16384, height: 8192), ComparisonPixelSize(width: 8192, height: 16384),
                      ComparisonPixelSize(width: 32768, height: 64), ComparisonPixelSize(width: 64, height: 32)] {
            for canvas in [canvas, CGSize(width: 399.5, height: 300), CGSize(width: 1200, height: 700)] {
                for scale: CGFloat in [1, 1.1, 1.15] {
                    let native = ComparisonResolution.actualPixelZoom(imageSize: image, canvasSize: canvas,
                        sideBySide: false, padding: 18, backingScale: 2, interfaceScale: scale)
                    for zoom in [1, 1.5, native, native * 2] {
                        let limits = ComparisonResolution.panLimits(imageSize: image, canvasSize: canvas,
                            sideBySide: false, padding: 18, zoom: zoom)
                        for offset in [CGSize.zero, limits, CGSize(width: -limits.width, height: -limits.height),
                                       ComparisonResolution.clampedPan(CGSize(width: 1.75, height: -3.25), limits: limits)] {
                            mappings += 1
                            guard let crop = ComparisonViewport(size: canvas, padding: 18, zoom: zoom, offset: offset)
                                .crop(imageSize: image, rasterSize: image) else { valid = false; continue }
                            let factor = min((canvas.width - 36) / CGFloat(image.width), (canvas.height - 36) / CGFloat(image.height)) * zoom
                            let frame = CGRect(x: (canvas.width - CGFloat(image.width) * factor) / 2 + offset.width,
                                y: (canvas.height - CGFloat(image.height) * factor) / 2 + offset.height,
                                width: CGFloat(image.width) * factor, height: CGFloat(image.height) * factor)
                            let visible = frame.intersection(CGRect(origin: .zero, size: canvas))
                            valid = valid && crop.pixels == crop.pixels.integral && crop.pixels.minX >= 0 && crop.pixels.minY >= 0
                                && crop.pixels.maxX <= CGFloat(image.width) && crop.pixels.maxY <= CGFloat(image.height)
                                && crop.frame.minX <= visible.minX + 0.0001 && crop.frame.minY <= visible.minY + 0.0001
                                && crop.frame.maxX >= visible.maxX - 0.0001 && crop.frame.maxY >= visible.maxY - 0.0001
                                && abs(crop.frame.minX - (frame.minX + crop.pixels.minX * factor)) < 0.0001
                                && abs(crop.frame.minY - (frame.minY + crop.pixels.minY * factor)) < 0.0001
                                && abs(crop.frame.width - crop.pixels.width * factor) < 0.0001
                                && abs(crop.frame.height - crop.pixels.height * factor) < 0.0001
                            if zoom == native {
                                valid = valid && crop.pixels.width <= ceil(canvas.width * 2 * scale) + 10
                                    && crop.pixels.height <= ceil(canvas.height * 2 * scale) + 10
                            }
                        }
                    }
                }
            }
        }
        check(valid && mappings == 576, "576 组可见区域裁切保持精确像素位置、范围和间距", into: &failures)
        let rounded = ComparisonViewport(size: canvas, padding: 18, zoom: 1, offset: .zero)
            .crop(imageSize: ComparisonPixelSize(width: 301, height: 501), rasterSize: ComparisonPixelSize(width: 77, height: 128))
        check(rounded?.pixels == CGRect(x: 0, y: 0, width: 77, height: 128)
              && abs((rounded?.frame.width ?? 0) / (rounded?.frame.height ?? 1) - 301.0 / 501.0) < 0.0001,
              "缩略图取整不改变原图宽高比", into: &failures)
        check(ComparisonViewport(size: .zero, padding: 18, zoom: 1, offset: .zero)
            .crop(imageSize: landscape, rasterSize: landscape) == nil, "空画布没有可见区域", into: &failures)
    }

    private static func checkComparisonPipeline(root: URL, into failures: inout [String]) async throws {
        let url = root.appendingPathComponent("source.png")
        try writeComparisonImage(url, width: 400, height: 200)
        let factory = ComparisonDecoder()
        let pipeline = ComparisonImagePipeline(decoder: factory.decode)
        async let a = pipeline.raster(at: url, maximumPixelDimension: 128)
        async let b = pipeline.raster(at: url, maximumPixelDimension: 128)
        let (first, second) = await (a, b)
        check(first != nil && first === second && factory.calls == 1, "相同请求合并且只解码一次", into: &failures)
        async let c = pipeline.raster(at: url, maximumPixelDimension: 512)
        async let d = pipeline.raster(at: url, maximumPixelDimension: 16384)
        let (native, larger) = await (c, d)
        check(native === larger && native?.image.width == 400 && factory.calls == 2 && factory.lastDimension == 400,
              "超过原图尺寸按原图最大尺寸解码并复用", into: &failures)
        try writeComparisonImage(url, width: 200, height: 200)
        let replaced = await pipeline.raster(at: url, maximumPixelDimension: 8192)
        check(replaced?.image.width == 200 && replaced?.image.height == 200 && replaced !== native,
              "替换文件同时使尺寸与像素缓存失效", into: &failures)
        let oriented = root.appendingPathComponent("orientation.tiff")
        try writeComparisonImage(oriented, width: 300, height: 500, type: "public.tiff", orientation: 6)
        let turned = await pipeline.raster(at: oriented, maximumPixelDimension: 200)
        check(turned?.pixelSize == ComparisonPixelSize(width: 500, height: 300)
            && turned?.image.width == 200 && turned?.image.height == 120, "ImageIO 遵循 EXIF 方向", into: &failures)
        let jpg = root.appendingPathComponent("source.jpg")
        try writeComparisonImage(jpg, width: 80, height: 40, type: "public.jpeg")
        let jpeg = await pipeline.raster(at: jpg, maximumPixelDimension: 128)
        check(jpeg?.image.width == 80, "ImageIO 解码非 PNG 结果", into: &failures)
        let beforePurge = factory.calls
        await pipeline.purge()
        // Existing views still share a live raster; request a previously unheld resolution after purging.
        _ = await pipeline.raster(at: url, maximumPixelDimension: 100)
        await pipeline.purge()
        _ = await pipeline.raster(at: url, maximumPixelDimension: 100)
        check(factory.calls == beforePurge + 2, "purge 释放未被视图持有的缓存", into: &failures)
        guard let raster = first else { throw ProcessorError.invalidMedia("假解码夹具失败") }
        let gate = ComparisonDecodeGate(raster: raster)
        let bounded = ComparisonImagePipeline(decoder: gate.decode)
        let firstURL = root.appendingPathComponent("active-a")
        let secondURL = root.appendingPathComponent("active-b")
        let activeA = Task { await bounded.raster(at: firstURL, maximumPixelDimension: 128) }
        let activeB = Task { await bounded.raster(at: secondURL, maximumPixelDimension: 128) }
        for _ in 0..<500 {
            if gate.snapshot().calls == 2 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let shared = Task { await bounded.raster(at: secondURL, maximumPixelDimension: 128) }
        let abandoned = (0..<100).map { index in
            Task { await bounded.raster(at: root.appendingPathComponent("cancel-\(index)"), maximumPixelDimension: 512) }
        }
        try await Task.sleep(for: .milliseconds(100))
        check(gate.snapshot().calls == 2, "解码最多两路并发", into: &failures)
        for task in abandoned { task.cancel() }
        var cancelled = true
        for task in abandoned { if await task.value != nil { cancelled = false } }
        activeA.cancel(); activeB.cancel()
        let cancelledA = await activeA.value
        let cancelledB = await activeB.value
        check(cancelled && cancelledA == nil && cancelledB == nil, "取消等待者立即返回，不等待同步解码", into: &failures)
        let replacement = Task { await bounded.raster(at: firstURL, maximumPixelDimension: 128) }
        gate.open()
        let survivor = await shared.value
        let replacementValue = await replacement.value
        check(survivor != nil && replacementValue != nil && gate.snapshot().maximum <= 2 && gate.snapshot().calls == 3,
              "100 个已取消请求不解码，共享等待者和替代请求存活", into: &failures)
        let smallBudget = ComparisonDecoder()
        let limited = ComparisonImagePipeline(cacheCostLimit: 1, decoder: smallBudget.decode)
        weak var weakRaster: ComparisonRaster?
        func borrow() async -> Bool {
            let one = await limited.raster(at: url, maximumPixelDimension: 128)
            let two = await limited.raster(at: url, maximumPixelDimension: 128)
            weakRaster = one
            return one != nil && one === two
        }
        let sharedOversized = await borrow()
        for _ in 0..<100 where weakRaster != nil { try await Task.sleep(for: .milliseconds(2)) }
        let released = weakRaster == nil
        _ = await limited.raster(at: url, maximumPixelDimension: 128)
        check(sharedOversized && released && smallBudget.calls == 2, "超预算图只弱引用复用，不进入缓存", into: &failures)
    }

    private static func writeComparisonImage(_ url: URL, width: Int, height: Int,
                                             type: String = "public.png", orientation: Int = 1) throws {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in 0..<height {
            for x in 0..<width {
                context.setFillColor(CGColor(srgbRed: Double(x) / Double(width), green: Double(y) / Double(height), blue: 0.4, alpha: 1))
                context.fill(CGRect(x: x, y: y, width: 1, height: 1))
            }
        }
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.invalidMedia("无法生成对比夹具") }
    }

    private static func checkComparisonBatches(root: URL, into failures: inout [String]) async throws {
        let discovered = ToolLocator.discover()
        guard let ffmpeg = discovered.ffmpeg, let ffprobe = discovered.ffprobe else {
            print("跳过配对批次自检：本机未安装 FFmpeg / FFprobe")
            return
        }
        let tools = root.appendingPathComponent("tools")
        let modelRoot = root.appendingPathComponent("models")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: modelRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: tools.appendingPathComponent("ffmpeg"), withDestinationURL: ffmpeg)
        try FileManager.default.createSymbolicLink(at: tools.appendingPathComponent("ffprobe"), withDestinationURL: ffprobe)
        let models = modelRoot.appendingPathComponent("realesrgan")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        // The fake engine never reads weights; placeholders satisfy discovery
        // without requiring or modifying a real model installation.
        for name in ProcessingOptions().model.requiredModelFilenames {
            try Data().write(to: models.appendingPathComponent(name))
        }
        let engine = tools.appendingPathComponent("realesrgan-ncnn-vulkan")
        let script = #"""
        #!/bin/zsh
        set -eu
        tool="${0:A:h}/ffmpeg"
        input=""; output=""; scale=4
        while (( $# )); do
          case "$1" in
            -i) input="$2"; shift 2 ;;
            -o) output="$2"; shift 2 ;;
            -s) scale="$2"; shift 2 ;;
            *) shift ;;
          esac
        done
        if [[ -d "$input" ]]; then
          echo grouped >> "${0:A:h}/calls"
          for file in "$input"/*; do
            "$tool" -v error -y -i "$file" -vf "scale=iw*${scale}:ih*${scale}:flags=lanczos" "$output/${file:t:r}.png"
          done
        else
          echo single >> "${0:A:h}/calls"
          "$tool" -v error -y -i "$input" -vf "scale=iw*${scale}:ih*${scale}:flags=lanczos" "$output"
        fi
        """#
        try Data(script.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
        try writeComparisonImage(root.appendingPathComponent("a.png"), width: 40, height: 32)
        try writeComparisonImage(root.appendingPathComponent("c.png"), width: 60, height: 48)
        try Data("broken".utf8).write(to: root.appendingPathComponent("bad.png"))
        let executable = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0]).standardizedFileURL.path
        for kind in ["individual", "grouped"] {
            _ = try await ProcessRunner().run(executable: URL(fileURLWithPath: "/usr/bin/env"),
                arguments: ["JGV_RESOURCES_DIR=\(root.path)", executable, "--comparison-batch-fixture", root.path, kind])
            check(true, "\(kind) 实际批次经验收和提交后保持 input/output 配对", into: &failures)
        }
        let calls = try String(contentsOf: tools.appendingPathComponent("calls"), encoding: .utf8)
        check(calls.split(separator: "\n") == ["grouped"], "合并路径只调用一次假引擎，0% 路径完全跳过引擎", into: &failures)
    }

    static func runComparisonBatchFixture(root: URL, grouped: Bool) async -> Int32 {
        if let kind = CommandLine.arguments.last, kind.hasPrefix("review-") {
            return await runReviewFixture(root: root, scenario: kind)
        }
        do {
            guard ToolLocator.discover().realESRGAN?.standardizedFileURL ==
                root.appendingPathComponent("tools/realesrgan-ncnn-vulkan").standardizedFileURL else {
                throw ProcessorError.invalidMedia("配对自检拒绝运行非夹具引擎")
            }
            let inputs = ["a.png", "bad.png", "c.png"].map { root.appendingPathComponent($0) }
            let output = root.appendingPathComponent(grouped ? "grouped" : "individual")
            var options = ProcessingOptions(scale: 2)
            options.outputDirectory = output
            options.imageAIStrength = grouped ? 1 : 0
            options.imageOutputFormat = grouped ? .png : .jpeg
            let checkpoints = ComparisonCheckpoints()
            let report = try await MediaProcessor().processBatch(inputs: inputs, mode: .imageUpscale, options: options,
                recoveryCheckpointHandler: checkpoints.record, progress: { _ in })
            guard report.completions.map(\.input) == [inputs[0], inputs[2]],
                  report.failures.map(\.input) == [inputs[1]],
                  report.outputs == report.completions.map(\.output),
                  checkpoints.pairs == report.completions else {
                throw ProcessorError.invalidMedia("报告与恢复提交配对不一致：\(report.failures)")
            }
            for (pair, size) in zip(report.completions, [(80, 64), (120, 96)]) {
                let actual = ComparisonImagePipeline.pixelSize(at: pair.output)
                guard actual == ComparisonPixelSize(width: size.0, height: size.1),
                      pair.output.lastPathComponent.hasPrefix(pair.input.deletingPathExtension().lastPathComponent + "-") else {
                    throw ProcessorError.invalidMedia("输出像素或文件名对应错误")
                }
            }
            return 0
        } catch { print(error); return 1 }
    }
}

private final class ComparisonDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var dimension = 0
    var calls: Int { lock.withLock { count } }
    var lastDimension: Int { lock.withLock { dimension } }
    func decode(_ url: URL, _ dimension: Int) -> ComparisonRaster? {
        lock.withLock { count += 1; self.dimension = dimension }
        return ComparisonImagePipeline.decode(url: url, maximumPixelDimension: dimension)
    }
}

private final class ComparisonDecodeGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private var active = 0
    private var maximum = 0
    private var calls = 0
    private let raster: ComparisonRaster
    init(raster: ComparisonRaster) { self.raster = raster }
    func decode(_ url: URL, _ dimension: Int) -> ComparisonRaster? {
        condition.lock()
        active += 1; calls += 1; maximum = max(maximum, active)
        while !released { condition.wait() }
        active -= 1
        condition.unlock()
        return raster
    }
    func open() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
    func snapshot() -> (calls: Int, maximum: Int) {
        condition.lock(); defer { condition.unlock() }
        return (calls, maximum)
    }
}

private final class ComparisonCheckpoints: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [BatchProcessingCompletion] = []
    var pairs: [BatchProcessingCompletion] { lock.withLock { values } }
    func record(_ change: ProcessingSessionChange) throws {
        if case .completed(let input, let output) = change {
            lock.withLock { values.append(BatchProcessingCompletion(input: input, output: output)) }
        }
    }
}
