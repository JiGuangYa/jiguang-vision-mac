import CoreGraphics
import CoreML
import Foundation
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers

extension SelfTest {
    static func runGenerativeTests(into failures: inout [String]) async {
        // A [1, 2, 3, 4] Float32 tensor whose rows are padded to 8 elements,
        // as Core ML can return; padding holds a sentinel that must not leak.
        let paddedStrides = [2 * 3 * 8, 3 * 8, 8, 1]
        let paddedStorage = UnsafeMutablePointer<Float>.allocate(capacity: 2 * 3 * 8)
        paddedStorage.initialize(repeating: 999, count: 2 * 3 * 8)
        var expected: [Float] = []
        for channel in 0..<2 {
            for row in 0..<3 {
                for column in 0..<4 {
                    let value = Float(channel * 100 + row * 10 + column)
                    paddedStorage[channel * paddedStrides[1] + row * paddedStrides[2] + column] = value
                    expected.append(value)
                }
            }
        }
        let padded = try? MLMultiArray(
            dataPointer: paddedStorage, shape: [1, 2, 3, 4], dataType: .float32,
            strides: paddedStrides.map { NSNumber(value: $0) },
            deallocator: { $0.deallocate() }
        )
        check(padded.flatMap { try? CoreMLTensor.floatValues(of: $0) } == expected,
              "Core ML 输出按 stride 读取，不读入行尾填充", into: &failures)

        // A column-major Float16 [2, 3] tensor: element (i, j) is at i + 2j.
        let columnStorage = UnsafeMutablePointer<Float16>.allocate(capacity: 6)
        for index in 0..<6 { columnStorage[index] = Float16(index) }
        let columnMajor = try? MLMultiArray(
            dataPointer: columnStorage, shape: [2, 3], dataType: .float16, strides: [1, 2],
            deallocator: { $0.deallocate() }
        )
        check(columnMajor.flatMap { try? CoreMLTensor.floatValues(of: $0) } == [0, 2, 4, 1, 3, 5],
              "Core ML 输出支持非连续的最内层 stride", into: &failures)

        check(!MediaProcessor.resizesVideoFramesBeforeEncoding(mode: .videoUpscale, inferenceScale: 4, requestedScale: 2)
                && MediaProcessor.resizesVideoFramesBeforeEncoding(mode: .videoEnhance, inferenceScale: 4, requestedScale: 2)
                && !MediaProcessor.resizesVideoFramesBeforeEncoding(mode: .videoEnhance, inferenceScale: 2, requestedScale: 2)
                && MediaProcessor.videoEncodeFilter(resize: "scale=iw*2/4:ih*2/4:flags=lanczos")
                    == "scale=iw*2/4:ih*2/4:flags=lanczos,format=gbrp,scale=trunc(iw/2)*2:trunc(ih/2)*2:out_color_matrix=bt709:out_range=tv,format=yuv420p,setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709"
                && MediaProcessor.videoEncodeFilter(resize: nil) == "scale=trunc(iw/2)*2:trunc(ih/2)*2:out_color_matrix=bt709:out_range=tv,format=yuv420p,setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709",
              "只超分的视频由编码器缩放到目标倍率，补帧前才单独缩放", into: &failures)

        let ffmpeg7Help = """
        h264_videotoolbox AVOptions:
          -allow_sw          <boolean>    E..V....... Allow software encoding (default false)
          -constant_bit_rate <boolean>    E..V....... Require constant bit rate (macOS 13 or newer) (default false)
        """
        let ffmpeg8Help = ffmpeg7Help + "\n  -spatial_aq        <int>        E..V....... Set spatial AQ mode (from -1 to 1) (default -1)"
        check(!MediaProcessor.videoToolboxHelpListsSpatialAQ(ffmpeg7Help)
                && MediaProcessor.videoToolboxHelpListsSpatialAQ(ffmpeg8Help)
                && !MediaProcessor.videoToolboxHelpListsSpatialAQ(""),
              "仅在 FFmpeg 支持时向 VideoToolbox 传 spatial_aq", into: &failures)

        let labeledFreeze = "[freezedetect@jgv1 @ 0x1] lavfi.freezedetect.freeze_start: 0.5"
        let unlabeledFreeze = "[freezedetect @ 0x77dd109540] lavfi.freezedetect.freeze_start: 0"
        check(!MediaProcessor.freezeEventsNeedPerWindowAnalysis(in: labeledFreeze, windowCount: 3)
                && MediaProcessor.freezeEventsNeedPerWindowAnalysis(in: unlabeledFreeze, windowCount: 3)
                && !MediaProcessor.freezeEventsNeedPerWindowAnalysis(in: unlabeledFreeze, windowCount: 1)
                && !MediaProcessor.freezeEventsNeedPerWindowAnalysis(in: "", windowCount: 3),
              "FFmpeg 7 未标注实例名的冻结事件改为逐窗口分析", into: &failures)

        let small = GenerativeImageProcessor.workingCanvas(sourceWidth: 100, sourceHeight: 50)
        check(small.map { $0 == (11, 1_100, 550) } == true
                && GenerativeImageProcessor.workingCanvas(sourceWidth: 1_500, sourceHeight: 1_500).map { $0 == (4, 6_000, 6_000) } == true
                && GenerativeImageProcessor.workingCanvas(sourceWidth: 2_000, sourceHeight: 1_500) == nil
                && GenerativeImageProcessor.workingCanvas(sourceWidth: 0, sourceHeight: 10) == nil
                && GenerativeImageProcessor.workingCanvas(sourceWidth: Int.max / 2, sourceHeight: 10) == nil,
              "生成式工作画布按短边 512 与 4000 万像素上限规划", into: &failures)

        // An oversized input is rejected from its header before the models
        // are loaded: with no models installed it must not report them missing.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-generative-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oversized = directory.appendingPathComponent("oversized.png")
        let wrote = writeSolidPNG(width: 3_200, height: 3_200, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  rgb: (40, 80, 120), to: oversized)
        var oversizedMessage = ""
        do {
            try await GenerativeImageProcessor().process(
                input: oversized,
                output: directory.appendingPathComponent("out.png"),
                modelDirectory: directory.appendingPathComponent("missing-models", isDirectory: true),
                seed: 1,
                colorAlignment: .adaptive,
                progress: { _ in },
                checkCancellation: {}
            )
        } catch {
            oversizedMessage = error.localizedDescription
        }
        check(wrote && oversizedMessage.contains("过大") && !oversizedMessage.contains("缺少"),
              "生成式超大图片在载入模型和解码前被拒绝", into: &failures)

        // Display P3 green outside sRGB keeps its values in the P3 working
        // space instead of being clipped through sRGB.
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let wideGreen = directory.appendingPathComponent("p3.png")
        let gray = directory.appendingPathComponent("gray.png")
        if writeSolidPNG(width: 8, height: 8, colorSpace: p3, rgb: (30, 230, 20), to: wideGreen),
           writeSolidPNG(width: 8, height: 8, colorSpace: CGColorSpaceCreateDeviceGray(), rgb: (128, 128, 128), to: gray),
           let wideImage = decodedImage(at: wideGreen), let grayImage = decodedImage(at: gray) {
            let space = GenerativeImageProcessor.workingColorSpace(for: wideImage)
            let bytes = (try? GenerativeImageProcessor.rgbaBytes(from: wideImage, width: 8, height: 8, colorSpace: space)) ?? []
            let srgbBytes = (try? GenerativeImageProcessor.rgbaBytes(
                from: wideImage, width: 8, height: 8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
            )) ?? []
            check(space.name == CGColorSpace.displayP3
                    && bytes.count == 256 && abs(Int(bytes[0]) - 30) <= 1 && abs(Int(bytes[1]) - 230) <= 1 && abs(Int(bytes[2]) - 20) <= 1
                    && srgbBytes.count == 256 && srgbBytes[0] == 0,
                  "生成式工作空间保留 Display P3 广色域", into: &failures)
            check(GenerativeImageProcessor.workingColorSpace(for: grayImage).name == CGColorSpace.sRGB,
                  "灰度图片按 sRGB 生成", into: &failures)
        } else {
            check(false, "生成式色彩空间夹具可写入", into: &failures)
        }
    }

    private static func writeSolidPNG(
        width: Int, height: Int, colorSpace: CGColorSpace, rgb: (UInt8, UInt8, UInt8), to url: URL
    ) -> Bool {
        let isGray = colorSpace.model == .monochrome
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
            bitmapInfo: isGray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return false }
        if isGray {
            context.setFillColor(gray: CGFloat(rgb.0) / 255, alpha: 1)
        } else {
            context.setFillColor(CGColor(colorSpace: colorSpace, components: [
                CGFloat(rgb.0) / 255, CGFloat(rgb.1) / 255, CGFloat(rgb.2) / 255, 1,
            ])!)
        }
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }

    private static func decodedImage(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
