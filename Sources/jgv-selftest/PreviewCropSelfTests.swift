import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers

extension SelfTest {
    static func runPreviewCropTests(into failures: inout [String]) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-crop-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (width, height, orientation) in [(1200, 800, 1), (800, 1200, 1), (1000, 1000, 1), (1200, 800, 6)] {
                let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else {
                    throw CocoaError(.coderInvalidValue)
                }
                context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.4, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
                context.fillEllipse(in: CGRect(x: width / 2 - 60, y: height / 2 - 60, width: 120, height: 120))
                let input = directory.appendingPathComponent("circle-\(width)-\(height)-\(orientation).tiff")
                guard let image = context.makeImage(),
                      let destination = CGImageDestinationCreateWithURL(input as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
                guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
                let crop = try SmartPreviewCropper.makeCrop(from: input, in: directory)
                guard let source = CGImageSourceCreateWithURL(crop.url as CFURL, nil),
                      let result = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      let pixels = CGContext(data: nil, width: 320, height: 320, bitsPerComponent: 8, bytesPerRow: 1280,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                pixels.draw(result, in: CGRect(x: 0, y: 0, width: 320, height: 320))
                let bytes = pixels.data!.assumingMemoryBound(to: UInt8.self)
                var minX = 320, minY = 320, maxX = -1, maxY = -1
                for y in 0..<320 {
                    for x in 0..<320 {
                        let offset = y * 1280 + x * 4
                        if bytes[offset] > 180 && bytes[offset + 1] < 80 && bytes[offset + 2] < 80 {
                            minX = min(minX, x); maxX = max(maxX, x)
                            minY = min(minY, y); maxY = max(maxY, y)
                        }
                    }
                }
                check(result.width == 320 && result.height == 320, "局部预览保持 320×320 输出", into: &failures)
                check(maxX - minX > 10 && abs((maxX - minX) - (maxY - minY)) <= 2,
                      "\(width)×\(height) 方向 \(orientation) 的圆形裁切不被拉伸", into: &failures)
            }
            // The display checkerboard must never be baked into the crop that
            // is sent to either inference engine. Also cover the smaller crop.
            for (alpha, targetSize) in [(0.0, 320), (0.5, 320), (0.5, 128), (1.0, 320)] {
                let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                guard let context = CGContext(data: nil, width: 600, height: 400, bitsPerComponent: 8,
                                              bytesPerRow: 2400, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else {
                    throw CocoaError(.coderInvalidValue)
                }
                context.setFillColor(CGColor(red: 0.8, green: 0.2, blue: 0.4, alpha: alpha))
                context.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
                let input = directory.appendingPathComponent("alpha-\(alpha)-\(targetSize).png")
                guard let image = context.makeImage(),
                      let destination = CGImageDestinationCreateWithURL(input as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
                let crop = try SmartPreviewCropper.makeCrop(from: input, in: directory, targetSize: targetSize)
                guard let source = CGImageSourceCreateWithURL(crop.url as CFURL, nil),
                      let result = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      let pixels = CGContext(data: nil, width: targetSize, height: targetSize, bitsPerComponent: 8,
                                             bytesPerRow: targetSize * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: format) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                pixels.draw(result, in: CGRect(x: 0, y: 0, width: targetSize, height: targetSize))
                let bytes = pixels.data!.assumingMemoryBound(to: UInt8.self)
                let expectedAlpha = Int((alpha * 255).rounded())
                let keepsAlpha = (0..<(targetSize * targetSize)).allSatisfy {
                    abs(Int(bytes[$0 * 4 + 3]) - expectedAlpha) <= 1
                }
                check(result.width == targetSize && result.height == targetSize && keepsAlpha,
                      "\(targetSize) 像素局部裁切保留 alpha \(alpha)，不写入显示背景", into: &failures)
            }
        } catch {
            check(false, "局部预览比例与透明测试：\(error.localizedDescription)", into: &failures)
        }
    }
}
