import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers

extension SelfTest {
    static func runPhotoWorkflowTests(into failures: inout [String]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("photo-tests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let input = directory.appendingPathComponent("照片.png")
            let old = try JSONDecoder().decode(ProcessingOptions.self, from: Data(#"{"scale":2,"model":"photo-fast"}"#.utf8))
            check(!old.photoAdjustments.isActive && !old.requiresPhotoFidelityProcessing(for: input)
                  && old == ProcessingOptions(scale: 2, model: .photoFast), "旧照片配方不改变默认行为", into: &failures)
            var recipe = old
            recipe.photoAdjustments.preDenoise = .standard
            recipe.photoAdjustments.grainPercent = 61
            recipe.photoAdjustments.grainSeed = 4294967295
            recipe.photoAdjustments.sharpen = .light
            recipe.photoAdjustments.crop = PhotoCrop(ratio: .portrait9, position: .focus, x: 1, y: 1)
            let encoded = try JSONEncoder().encode(recipe)
            check(try JSONDecoder().decode(ProcessingOptions.self, from: encoded) == recipe, "照片全部选项可往返", into: &failures)
            let presetURL = directory.appendingPathComponent("照片.jgvpreset")
            let store = ProcessingPresetStore(fileURL: directory.appendingPathComponent("预设.json"))
            let preset = ProcessingPreset(name: "细节与颗粒", mode: .imageUpscale, options: recipe)
            try store.export(preset, to: presetURL)
            check(try store.readForImport(from: presetURL) == preset, "可移植照片配方及最大种子准确往返", into: &failures)
            var json = try JSONSerialization.jsonObject(with: Data(contentsOf: presetURL)) as! [String: Any]
            var fields = json["options"] as! [String: Any]
            fields.removeValue(forKey: "photoAdjustments")
            json["options"] = fields
            try JSONSerialization.data(withJSONObject: json).write(to: presetURL)
            check(try store.readForImport(from: presetURL).options == old, "旧版独立预设接受缺失的整组照片选项", into: &failures)
            fields["photoAdjustments"] = ["grainPercent": 101]
            json["options"] = fields
            try JSONSerialization.data(withJSONObject: json).write(to: presetURL)
            check((try? store.readForImport(from: presetURL)) == nil, "严格拒绝残缺或越界的照片配方", into: &failures)
            var locks = QueuePresetLocks()
            locks.assign(preset, to: [input])
            let session = PendingProcessingSession(mode: .imageUpscale, options: old, remainingInputs: [input],
                                                    completedOutputs: [], presetLocks: locks)
            let restored = try JSONDecoder().decode(PendingProcessingSession.self, from: JSONEncoder().encode(session))
            check(restored.presetLocks.recipe(for: input, mode: restored.mode, options: restored.options).options == recipe,
                  "队列恢复使用锁定照片配方", into: &failures)
            check(recipe.animatedImageIssue() != nil && recipe.validationIssue(for: .videoUpscale) == nil,
                  "动图禁用静态照片调整，切换视频不受影响", into: &failures)
            let tools = ToolLocator.discover()
            if let model = tools.coreMLModelURL(for: old, inferenceScale: 2) {
                var inactive = old
                inactive.photoAdjustments.grainSeed = 73
                check(MediaProcessor.directPhotoModel(for: input, options: inactive, tools: tools) == model,
                      "仅更改种子而关闭颗粒保留直写快路", into: &failures)
                for key in 0..<4 {
                    var changed = old
                    switch key {
                    case 0: changed.photoAdjustments.crop = recipe.photoAdjustments.crop
                    case 1: changed.photoAdjustments.preDenoise = .light
                    case 2: changed.photoAdjustments.grainPercent = 1
                    default: changed.photoAdjustments.sharpen = .standard
                    }
                    check(MediaProcessor.directPhotoModel(for: input, options: changed, tools: tools) == nil,
                          "直写不能绕过照片选项 \(key)", into: &failures)
                }
            }
            for value in [-1, 101, Int.max] {
                var invalid = recipe
                invalid.photoAdjustments.grainPercent = value
                check(invalid.validationIssue(for: .imageUpscale) != nil, "拒绝非法颗粒百分比 \(value)", into: &failures)
            }
            for value in [Double.nan, .infinity, -1, 1.1] {
                var invalid = recipe
                invalid.photoAdjustments.crop.x = value
                check(invalid.validationIssue(for: .imageUpscale) != nil, "拒绝越界及非有限裁切焦点 \(value)", into: &failures)
            }
            var conflict = recipe
            conflict.imageOutputSizing = .display(DisplayTarget.presets[0], .fit)
            check(conflict.validationIssue(for: .imageUpscale) != nil, "拒绝两种画幅模式重复裁切", into: &failures)
            try photoGeometryTests(input, options: recipe, into: &failures)
            try photoFilterTests(input, into: &failures)
            try photoGridOrientationTests(into: &failures)
        } catch {
            check(false, "照片工作流自检异常 \(error)", into: &failures)
        }
    }

    /// Build a non-square JPEG grid in stored coordinates, then rotate its
    /// samples independently of BlockGrid. A mirrored partial block must
    /// stay registered to the same physical seam, even after a crop.
    private static func photoGridOrientationTests(into failures: inout [String]) throws {
        let w = 37, h = 29
        func raster(_ orientation: Int) throws -> [UInt16] {
            let transposed = orientation >= 5
            let width = transposed ? h : w, height = transposed ? w : h
            let crop = PixelRect(x: 3, y: 3, width: width - 6, height: height - 6)
            func stored(_ x: Int, _ y: Int) -> (Int, Int) {
                let u = x + 3, v = y + 3
                switch orientation {
                case 2: return (w-1-u, v)
                case 3: return (w-1-u, h-1-v)
                case 4: return (u, h-1-v)
                case 5: return (v, u)
                case 6: return (v, h-1-u)
                case 7: return (w-1-v, h-1-u)
                case 8: return (w-1-v, u)
                default: return (u, v)
                }
            }
            var samples = [UInt16](repeating: 65535, count: crop.width * crop.height * 4)
            for y in 0..<crop.height {
                for x in 0..<crop.width {
                    let (a, b) = stored(x, y)
                    let block = 2400 * ((a / 8 + b / 8) % 2)
                    samples[(y * crop.width + x) * 4] = UInt16(20101 + block + 75 * (a % 5 + b % 3))
                }
            }
            try samples.withUnsafeMutableBufferPointer {
                try PhotoFilters.clean($0.baseAddress!, width: crop.width, height: crop.height, level: .standard,
                    grid: .init(crop: crop, width: width, height: height, orientation: orientation), checkCancellation: {})
            }
            var result = [UInt16](repeating: 0, count: w * h)
            for y in 0..<crop.height {
                for x in 0..<crop.width {
                    let (a, b) = stored(x, y)
                    result[b * w + a] = samples[(y * crop.width + x) * 4]
                }
            }
            return result
        }
        let reference = try raster(1)
        for orientation in 2...8 {
            check(try raster(orientation) == reference, "JPEG 去块网格在裁切及 EXIF \(orientation) 后保持同一像素相位", into: &failures)
        }
    }

    private static func photoGeometryTests(_ input: URL, options: ProcessingOptions, into failures: inout [String]) throws {
        let width = 323, height = 193
        for (ratio, a, b) in [(PhotoCrop.Ratio.landscape16, 16, 9), (.landscape3, 3, 2), (.landscape4, 4, 3),
                              (.square, 1, 1), (.portrait9, 9, 16), (.portrait2, 2, 3), (.portrait3, 3, 4)] {
            let crop = PhotoCrop(ratio: ratio, position: .focus, x: 1, y: 1)
            let plan = ImageTargetPlan.plan(sourceWidth: width, sourceHeight: height, sizing: .scale, scale: 3, crop: crop)
            let n = min(width / a, height / b)
            check(plan.sourceCrop == PixelRect(x: width - n*a, y: height - n*b, width: n*a, height: n*b)
                  && plan.finalWidth == 3*n*a && plan.finalHeight == 3*n*b,
                  "奇数画幅 \(ratio.title) 焦点贴右下且严格保持比例", into: &failures)
        }
        let free = PhotoCrop(ratio: .free, position: .focus, x: 0, y: 1, width: 0.5, height: 0.4)
        let plan = ImageTargetPlan.plan(sourceWidth: width, sourceHeight: height, sizing: .width(324), scale: 4, crop: free)
        check(plan.sourceCrop == PixelRect(x: 0, y: 116, width: 162, height: 77)
              && plan.finalWidth == 324 && plan.finalHeight == 154 && plan.requestedScale == 2,
              "自由裁切优先于指定像素和推理倍率计算", into: &failures)
        let rect = PixelRect(x: 40, y: 30, width: 100, height: 80)
        let manual = ImageProtectionRectangle(x: 0.1, y: 0.2, width: 0.35, height: 0.3)
        let part = manual.clipped(to: rect, width: 200, height: 100)
        check(part?.id == manual.id && part?.x == 0 && part?.y == 0 && part?.width == 0.5 && part?.height == 0.25,
              "保护框只保留实际交集，换算到裁切区左上角并保留身份", into: &failures)
        check(manual.clipped(to: PixelRect(x: 91, y: 0, width: 60, height: 100), width: 200, height: 100) == nil,
              "完全在外的保护框不吸附至边缘", into: &failures)
        let touching = ImageProtectionRectangle(x: 0.01, y: 0, width: 0.14, height: 1)
        check(touching.clipped(to: PixelRect(x: 15, y: 0, width: 85, height: 90), width: 100, height: 90) == nil,
              "保护框恰在裁框边界终止时不产生一列误保护", into: &failures)
        let half = PhotoCrop(ratio: .free, position: .focus, x: 0.29, y: 0.57, width: 0.29, height: 0.57)
        let rounded = ImageTargetPlan.plan(sourceWidth: 50, sourceHeight: 50, sizing: .scale, scale: 2, crop: half)
        check(rounded.sourceCrop == PixelRect(x: 7, y: 14, width: 15, height: 29),
              "自由裁切的十进制半像素按最近像素一致舍入", into: &failures)
        let estimate = ImageUpscaleEstimate.summary(for: [.init(width: width, height: height)], options: options) { _ in 1 }
        check(estimate?.seconds == 108 * 192 / 1_000_000.0 && estimate?.inputMegapixels == estimate?.seconds,
              "估时与展示的推理像素均按实际保留面积", into: &failures)
        var oversized = options
        oversized.photoAdjustments.crop = PhotoCrop()
        check(ImageUpscaleEstimate.summary(for: [.init(width: 9504, height: 6336)], options: oversized) { _ in 1 } == nil &&
              ImageUpscaleEstimate.summary(for: [.init(width: 320, height: 240, frameCount: 6)], options: options) { _ in 1 } == nil,
              "超出保真内存预算或不兼容的动图不计入照片估时", into: &failures)
        let longName = input.deletingLastPathComponent().appendingPathComponent(String(repeating: "图", count: 78) + ".png")
        let suggested = MediaProcessor().suggestedOutputURL(for: longName, mode: .imageUpscale, options: options)
        check(suggested.lastPathComponent.hasSuffix("-Natural-2x-crop9x16-p1.0_1.0.png") &&
              suggested.lastPathComponent.utf8.count <= 244, "长文件名保留倍率和画幅焦点后缀", into: &failures)
        var custom = options
        custom.outputNaming.nameTemplate = "{name}-{width}x{height}"
        let file = MediaProcessor().suggestedOutputURL(for: input, mode: .imageUpscale, options: custom,
                                                       width: 216, height: 384, fps: nil)
        check(file.lastPathComponent == "照片-216x384-crop9x16-p1.0_1.0.png", "模板保留尺寸、比例和焦点", into: &failures)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let image = context.makeImage() else { throw CocoaError(.coderInvalidValue) }
        let raster = ComparisonRaster(image: image, pixelSize: .init(width: width, height: height))
        let exact = raster.cropped(to: plan.normalizedSourceRegion)
        let partial = raster.cropped(to: CGRect(x: 1.1 / Double(width), y: 2.9 / Double(height),
                                               width: 10.5 / Double(width), height: 7.5 / Double(height)))
        check(exact.image.width == 162 && exact.image.height == 77 && partial.image.width == 11 && partial.image.height == 9,
              "原图比较修正整数浮点漂移，非整数边界仍向外覆盖", into: &failures)
        let outside = raster.cropped(to: CGRect(x: -0.25, y: 0, width: 0.25 + 12.0 / Double(width), height: 1))
        check(outside.image.width == 12 && outside.pixelSize.width == 12 &&
              raster.cropped(to: CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1)) === raster,
              "原图比较对越界像素求交，忽略无效范围", into: &failures)
    }

    private static func photoFilterTests(_ input: URL, into failures: inout [String]) throws {
        let w = 48, h = 32
        var samples = [UInt16](repeating: 65535, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let r = (x < 24 ? 12001 : 45003) + ((x / 8) % 2) * 2500 + (x + y) % 2 * 630
                for c in 0..<3 { samples[4 * (y*w+x) + c] = UInt16(r) }
            }
        }
        func clean(_ level: PhotoFilterLevel, phase: Int = 0) throws -> [UInt16] {
            var result = samples
            let grid = PhotoFilters.BlockGrid(crop: PixelRect(x: phase, y: 0, width: w, height: h), width: w, height: h, orientation: 1)
            try result.withUnsafeMutableBufferPointer {
                try PhotoFilters.clean($0.baseAddress!, width: w, height: h, level: level, grid: grid, checkCancellation: {})
            }
            return result
        }
        let light = try clean(.light), standard = try clean(.standard), shifted = try clean(.standard, phase: 3)
        func jump(_ data: [UInt16], _ x: Int) -> Int {
            let i = (w * 12 + x) * 4
            return abs(Int(data[i]) - Int(data[i - 4]))
        }
        check(try clean(.off) == samples, "关闭降噪不改变任何位", into: &failures)
        check(jump(standard, 4) < jump(light, 4) && jump(light, 4) < jump(samples, 4), "两档抑噪随强度递增", into: &failures)
        check(jump(standard, 8) < jump(shifted, 8) && jump(standard, 24) > 30000,
              "8 像素网格有独立去块效果，强边缘不被抹平", into: &failures)
        do {
            var copy = samples, calls = 0
            try copy.withUnsafeMutableBufferPointer {
                try PhotoFilters.clean($0.baseAddress!, width: w, height: h, level: .standard,
                                       grid: .init(crop: nil, width: w, height: h, orientation: 1)) {
                    calls += 1
                    if calls == 2 { throw CancellationError() }
                }
            }
            check(false, "照片降噪未响应取消", into: &failures)
        } catch is CancellationError { check(true, "照片降噪在分带中途响应取消", into: &failures) }
        let format = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
              let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16, bytesPerRow: w*8,
                                     space: space, bitmapInfo: format), let raw = canvas.data,
              let destination = CGImageDestinationCreateWithURL(input as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        samples.withUnsafeBytes { raw.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        guard let source = canvas.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, source, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        let manual = ImageProtectionSelection(input: input, sourceSHA256: try PhotoFidelityProcessor.sourceSHA256(input),
            rectangles: [.init(x: 0, y: 0, width: 0.5, height: 1)])
        let atNativeSize = input.deletingLastPathComponent().appendingPathComponent("native.png")
        try PhotoFidelityProcessor.writeInterpolatedPNG(from: input, to: atNativeSize, scale: 1,
                                                       bitsPerComponent: 16, colorSpace: space)
        let native = try PhotoFidelityProcessor.orientedImage(at: atNativeSize)
        check(native.width == w && native.height == h && native.bitsPerComponent == 16,
              "原生 1× 自定义模型关闭 AI 时保留高精度原始尺寸", into: &failures)
        func finish(_ level: PhotoFilterLevel, _ grain: Int, _ seed: Int = 21) throws -> [UInt16] {
            var settings = ProcessingOptions(imageOutputFormat: .tiff, imageAIStrength: 0, imageProtectionSelections: [manual])
            settings.photoAdjustments.sharpen = level
            settings.photoAdjustments.grainPercent = grain
            settings.photoAdjustments.grainSeed = seed
            let output = input.deletingLastPathComponent().appendingPathComponent("\(UUID()).png")
            _ = try PhotoFidelityProcessor.process(input: input, selectionInput: input, aiOutput: input, output: output, options: settings)
            let result = try PhotoFidelityProcessor.orientedImage(at: output)
            canvas.setBlendMode(.copy)
            canvas.draw(result, in: CGRect(x: 0, y: 0, width: w, height: h))
            return Array(UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt16.self), count: samples.count))
        }
        let base = try finish(.off, 0), mild = try finish(.light, 0), sharp = try finish(.standard, 0)
        check(jump(sharp, 36) > jump(mild, 36) && jump(mild, 36) > jump(base, 36), "两档输出锐化提升微对比", into: &failures)
        let grain = try finish(.standard, 60)
        check(try finish(.standard, 60) == grain && finish(.standard, 60, 22) != grain,
              "颗粒相同种子逐像素确定，不同种子改变结果", into: &failures)
        check((0..<h).allSatisfy { y in
            let indices = (y * w * 4)..<((y * w + w/2) * 4)
            return grain[indices] == base[indices]
        }, "输出锐化和微颗粒均不改变保护区低位", into: &failures)
    }
}
