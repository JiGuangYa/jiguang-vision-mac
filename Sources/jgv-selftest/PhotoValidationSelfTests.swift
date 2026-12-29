import CoreGraphics
import CoreML
import Foundation
import ImageIO
import JiGuangVisionCore

extension SelfTest {
    static func verifyPhotoEXIFBounds(into failures: inout [String]) {
        var big = Data([77,77,0,42,0,0,0,8,0,1, 1,0,0,3,0,0,0,1,0,1,0,0, 0,0,0,0])
        var little = Data([73,73,42,0,8,0,0,0,1,0, 3,160,4,0,1,0,0,0,1,0,0,0, 0,0,0,0])
        check(PhotoPNG.updateDimensions(&big, width: 12096, height: 8064) && big[18] == 47 && big[19] == 64
              && PhotoPNG.updateDimensions(&little, width: 12096, height: 8064)
              && little[18] == 128 && little[19] == 31, "大小端 EXIF 的内联尺寸按正确字节序更新", into: &failures)
        var invalid = (0..<big.count).map { Data(big.prefix($0)) }
        var badCount = big
        badCount[8] = 255
        var nested = big
        nested[10] = 0x87
        nested[11] = 0x69
        nested[13] = 4
        nested[18] = 0
        nested[19] = 0
        nested[21] = 8
        invalid.append(contentsOf: [badCount, nested, Data(big.dropFirst()), Data(repeating: 0xff, count: 64)])
        check(invalid.allSatisfy { bytes in
            var data = bytes
            return !PhotoPNG.updateDimensions(&data, width: 6048, height: 4032)
        } && !PhotoPNG.updateDimensions(&big, width: 65536, height: 1),
              "EXIF 短表、坏计数、循环指针和尺寸溢出安全回退", into: &failures)
        check(CoreMLTilePlan(width: 3, height: 1, tileWidth: 0, tileHeight: 16).tiles.isEmpty,
              "无效分块尺寸不产生越界分块", into: &failures)
    }

    static func verifyPhotoCorruption(input: URL, output: URL, into failures: inout [String]) throws {
        let root = output.deletingLastPathComponent()
        for format in [ImageOutputFormat.png, .jpeg, .heic] where format.isAvailable {
            let file = try ImageOutputEncoder.encode(stagedPNG: output, into: root, format: format, quality: .high).url
            let size = try ImageQualityAuditor.orientedPixelSize(at: file)
            try ImageOutputEncoder.validateEncoded(file, expectedWidth: size.width, expectedHeight: size.height, expectsAlpha: false)
            let bytes = try Data(contentsOf: file)
            let damaged = root.appendingPathComponent("truncated").appendingPathExtension(format.fileExtension)
            for n in [bytes.count - 1, bytes.count / 2] {
                try bytes.prefix(n).write(to: damaged)
                let accepted = try? ImageQualityAuditor.audit(input: input, output: damaged, profile: .faithful)
                check(accepted == nil, "\(format.title) 拒绝截断到 \(n) 字节的成品", into: &failures)
                do {
                    try ImageOutputEncoder.validateEncoded(damaged, expectedWidth: size.width,
                                                           expectedHeight: size.height, expectsAlpha: false)
                    failures.append("\(format.title) 独立编码验证误收截断文件")
                } catch ProcessorError.outputValidationFailed {
                    check(true, "\(format.title) 独立编码验证拦截截断成品", into: &failures)
                }
            }
            do {
                try ImageOutputEncoder.validateEncoded(file, expectedWidth: size.width / 2, expectedHeight: size.height / 2,
                                                       expectsAlpha: false)
                failures.append("\(format.title) 实际主图尺寸不符却通过")
            } catch ProcessorError.outputValidationFailed {
                check(true, "\(format.title) 不会把原图缩小到期望尺寸通过检查", into: &failures)
            }
        }
    }

    static func verifyConcurrentPhotoCaptures(_ root: URL, into failures: inout [String]) async throws {
        let input = root.appendingPathComponent("portrait.jpg")
        let context = CGContext(data: nil, width: 1051, height: 1013, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in stride(from: 0, to: 1013, by: 4) {
            context.setFillColor(red: 0.8, green: CGFloat(y) / 1013, blue: 0.05, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: 1051, height: 4))
        }
        let destination = CGImageDestinationCreateWithURL(input as CFURL, "public.jpeg" as CFString, 1, nil)!
        let tags: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifExposureTime: 0.02],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 1.0, kCGImagePropertyGPSLatitudeRef: "N",
                                           kCGImagePropertyGPSLongitude: 2.0, kCGImagePropertyGPSLongitudeRef: "E"]
        ]
        CGImageDestinationAddImage(destination, context.makeImage()!, tags as CFDictionary)
        guard CGImageDestinationFinalize(destination), ImageMetadata.hasLocationData(at: input) else {
            throw ProcessorError.noFrames
        }
        let directory = root.appendingPathComponent("parallel")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let sentinel = directory.appendingPathComponent("metadata.png")
        try Data([1, 2, 3]).write(to: sentinel)
        @Sendable func process(_ gps: Bool) async throws -> URL {
            var recipe = ProcessingOptions(scale: 2, model: .photoFast)
            recipe.outputDirectory = directory
            recipe.preserveLocation = gps
            recipe.imageColorSpace = .source
            let results = try await MediaProcessor().process(inputs: [input], mode: .imageUpscale, options: recipe) { _ in }
            guard let file = results.first else { throw ProcessorError.noFrames }
            return file
        }
        async let stripped = process(false)
        async let retained = process(true)
        let pair = try await [stripped, retained]
        check(try Set(pair).count == 2 && Data(contentsOf: sentinel) == Data([1, 2, 3])
              && FileManager.default.contentsOfDirectory(atPath: directory.path).count == 3,
              "同目录同名并发照片独立提交，无误删、覆盖或残留", into: &failures)
        for (index, file) in pair.enumerated() {
            let properties = ImageMetadata.sourceProperties(at: file)
            let exif = properties?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            try ImageOutputEncoder.validateEncoded(file, expectedWidth: 2026, expectedHeight: 2102, expectsAlpha: false)
            check(ImageMetadata.workingColorSpace(at: file, preference: .source).isWideGamutRGB
                  && ImageQualityAuditor.orientation(at: file) == 1
                  && (exif?[kCGImagePropertyExifPixelXDimension] as? Int) == 2026
                  && (exif?[kCGImagePropertyExifPixelYDimension] as? Int) == 2102
                  && exif?[kCGImagePropertyExifExposureTime] != nil
                  && ImageMetadata.hasLocationData(at: file) == (index == 1),
                  "P3 竖拍原生直写保留色域和曝光，更新尺寸并独立处理位置开关 \(index)", into: &failures)
        }
    }

    /// The reference never overlaps preparation, prediction and composition.
    /// Compare every output byte for two uneven tiles, across all eight passes.
    static func verifySerialTTA(_ root: URL, modelURL: URL, into failures: inout [String]) async throws {
        let width = 529, height = 29, scale = 2
        let input = root.appendingPathComponent("tta.png")
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        var rgba = Data(count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[4 * i] = UInt8(truncatingIfNeeded: i)
            rgba[4 * i + 1] = UInt8(truncatingIfNeeded: i / width * 7)
            rgba[4 * i + 2] = UInt8(truncatingIfNeeded: i / 9)
            rgba[4 * i + 3] = 255
        }
        let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                            provider: CGDataProvider(data: rgba as CFData)!, decode: nil, shouldInterpolate: false,
                            intent: .defaultIntent)!
        let destination = CGImageDestinationCreateWithURL(input as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ProcessorError.noFrames }
        var options = ProcessingOptions(scale: scale, model: .photoFast, useTTA: true)
        options.outputDirectory = root
        let urls = try await MediaProcessor().process(inputs: [input], mode: .imageUpscale, options: options) { _ in }
        guard let file = urls.first, let source = CGImageSourceCreateWithURL(file as CFURL, nil),
              let actual = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw ProcessorError.noFrames }
        await CoreMLUpscaleRunner.releaseModels()
        let outputWidth = width * scale, outputHeight = height * scale
        let context = CGContext(data: nil, width: outputWidth, height: outputHeight, bitsPerComponent: 8,
                                bytesPerRow: outputWidth * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(actual, in: CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))
        let config = MLModelConfiguration()
        config.computeUnits = .all
        config.allowLowPrecisionAccumulationOnGPU = true
        let model = try MLModel(contentsOf: modelURL, configuration: config)
        let tileInput = try MLMultiArray(shape: [1, 3, 512, 512], dataType: .float16)
        var expected = Data(repeating: 255, count: outputWidth * outputHeight * 4)
        for tile in CoreMLTilePlan(width: width, height: height, tileWidth: 512, tileHeight: 512).tiles {
            var sums = [Float](repeating: 0, count: tile.x.count * tile.y.count * scale * scale * 3)
            for t in 0..<8 {
                try autoreleasepool {
                    CoreMLUpscalePixels.prepare(tileInput, rgba: rgba, width: width, height: height, tile: tile, transform: t)
                    let sample = try MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: tileInput)])
                    let prediction = try model.prediction(from: sample)
                    guard let output = prediction.featureValue(for: "output")?.multiArrayValue else { throw ProcessorError.noFrames }
                    CoreMLUpscalePixels.write(output, tile: tile, transform: t, scale: scale, width: outputWidth,
                                              rgba: &expected, sums: &sums)
                }
            }
        }
        check(expected == Data(bytes: context.data!, count: expected.count),
              "奇数尺寸 TTA 异步交替输入和有序回写与完全串行预测逐字节一致", into: &failures)
    }
}
