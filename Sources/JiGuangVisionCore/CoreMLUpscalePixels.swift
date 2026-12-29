import Accelerate
import CoreGraphics
import CoreML
import Darwin
import Foundation
import ImageIO

/// Ranges are in unscaled source coordinates. Only the interior is written.
/// A small image uses one tile even when it leaves less than a full halo.
package struct CoreMLTilePlan: Sendable {
    package struct Tile: Sendable {
        package let x: Range<Int>
        package let y: Range<Int>
        package let left: Int
        package let top: Int
    }

    package let tiles: [Tile]

    package init(width: Int, height: Int, tileWidth: Int, tileHeight: Int, overlap: Int = 16) {
        guard width > 0, height > 0, tileWidth > 0, tileHeight > 0, overlap >= 0 else {
            tiles = []
            return
        }
        func axis(_ length: Int, _ size: Int) -> [(Range<Int>, Int)] {
            if length <= size { return [(0..<length, (size - length) / 2)] }
            let margin = min(overlap, (size - 1) / 2)
            let step = size - margin * 2
            return stride(from: 0, to: length, by: step).map { ($0..<min($0 + step, length), margin) }
        }
        let columns = axis(width, tileWidth)
        tiles = axis(height, tileHeight).flatMap { row, top in
            columns.map { column, left in Tile(x: column, y: row, left: left, top: top) }
        }
    }

    /// Reflect without repeating the edge, including arbitrarily narrow images.
    package static func reflect(_ position: Int, length: Int) -> Int {
        guard length > 1 else { return 0 }
        let period = 2 * (length - 1)
        let offset = abs(position % period)
        return min(offset, period - offset)
    }
}

package enum CoreMLUpscalePixels {
    package static let normalized = (0...255).map { Float16(Float($0) / 255) }
    // Only camera tiles need this 128 KiB table. Round to the model's actual
    // precision once, without passing the 16-bit code through an 8-bit image.
    private static let cameraValues = (0...UInt16.max).map { Float16(Double($0) / 65535) }
    // Quantize once per half-float bit pattern. The normal path needs just
    // three table reads per output pixel, including clamping and rounding.
    private static let bytes: [UInt8] = (0...UInt16.max).map { bits in
        quantize(Float(Float16(bitPattern: bits)))
    }

    private static func quantize(_ value: Float) -> UInt8 {
        guard value > 0 else { return 0 }
        return value >= 1 ? 255 : UInt8((value * 255).rounded())
    }

    /// A transpose and two sign bits enumerate D4. Walking the same logical
    /// coordinates on both sides of prediction also applies the inverse, with
    /// no intermediate rotated rasters. Strides are in elements, not bytes.
    private struct Layout {
        let width: Int, height: Int
        let origin: Int, dx: Int, dy: Int, channel: Int

        init(_ shape: [Int], strides: [Int], transform: Int) {
            let transpose = transform & 4 != 0
            width = shape[transpose ? 2 : 3]
            height = shape[transpose ? 3 : 2]
            dx = strides[transpose ? 2 : 3] * (transform & 1 == 0 ? 1 : -1)
            dy = strides[transpose ? 3 : 2] * (transform & 2 == 0 ? 1 : -1)
            origin = max(0, -dx) * (width - 1) + max(0, -dy) * (height - 1)
            channel = strides[1]
        }
    }

    package static func prepare(
        _ input: MLMultiArray, rgba: Data, width: Int, height: Int,
        tile: CoreMLTilePlan.Tile, transform: Int
    ) {
        prepare(input, rgba: rgba, width: width, height: height, tile: tile, transform: transform,
                component: UInt8.self, normalized: normalized)
    }

    package static func prepare(
        _ input: MLMultiArray, image: CoreMLUpscaleImage, tile: CoreMLTilePlan.Tile, transform: Int
    ) {
        if image.cameraRGB16 {
            prepare(input, rgba: image.rgba, width: image.width, height: image.height, tile: tile, transform: transform,
                    component: UInt16.self, normalized: cameraValues)
        } else {
            prepare(input, rgba: image.rgba, width: image.width, height: image.height, tile: tile, transform: transform)
        }
    }

    private static func prepare<Component: UnsignedInteger>(
        _ input: MLMultiArray, rgba: Data, width: Int, height: Int,
        tile: CoreMLTilePlan.Tile, transform: Int, component: Component.Type, normalized: [Float16]
    ) {
        let shape = input.shape.map(\.intValue)
        input.withUnsafeMutableBytes { storage, strides in
            let buffer = storage.bindMemory(to: Float16.self)
            let layout = Layout(shape, strides: strides, transform: transform)
            let plane = buffer.baseAddress! + layout.origin
            let columns = (0..<layout.width).map {
                4 * CoreMLTilePlan.reflect(tile.x.lowerBound - tile.left + $0, length: width)
            }
            rgba.withUnsafeBytes { raw in
                let pixels = raw.bindMemory(to: component).baseAddress!
                normalized.withUnsafeBufferPointer { table in
                    let values = table.baseAddress!
                    for y in 0..<layout.height {
                        let sy = CoreMLTilePlan.reflect(tile.y.lowerBound - tile.top + y, length: height)
                        let source = pixels + sy * width * 4
                        let red = plane + y * layout.dy
                        let green = red + layout.channel, blue = green + layout.channel
                        for x in 0..<layout.width {
                            let i = columns[x], j = x * layout.dx
                            red[j] = values[Int(source[i])]
                            green[j] = values[Int(source[i + 1])]
                            blue[j] = values[Int(source[i + 2])]
                        }
                    }
                }
            }
        }
    }

    /// Accumulate only valid pixels, in Float32. Empty sums select a single
    /// pass. Alpha is populated independently before writing the RGB channels.
    package static func write(
        _ output: MLMultiArray, tile: CoreMLTilePlan.Tile, transform: Int, scale: Int,
        width: Int, rgba: inout Data, sums: inout [Float]
    ) {
        let layout = Layout(output.shape.map(\.intValue), strides: output.strides.map(\.intValue), transform: transform)
        let start = layout.origin + (tile.top * layout.dy + tile.left * layout.dx) * scale
        let columns = tile.x.count * scale
        output.withUnsafeBytes { storage in
            let buffer = storage.bindMemory(to: Float16.self)
            let source = buffer.baseAddress! + start
            rgba.withUnsafeMutableBytes { raw in
                let pixels = raw.bindMemory(to: UInt8.self).baseAddress!
                bytes.withUnsafeBufferPointer { table in
                    let values = table.baseAddress!
                    for y in 0..<(tile.y.count * scale) {
                        let red = source + y * layout.dy
                        let green = red + layout.channel, blue = green + layout.channel
                        let row = pixels + ((tile.y.lowerBound * scale + y) * width + tile.x.lowerBound * scale) * 4
                        if sums.isEmpty {
                            for x in 0..<columns {
                                let j = x * layout.dx
                                row[4 * x] = values[Int(red[j].bitPattern)]
                                row[4 * x + 1] = values[Int(green[j].bitPattern)]
                                row[4 * x + 2] = values[Int(blue[j].bitPattern)]
                            }
                        } else {
                            for x in 0..<columns {
                                let i = (y * columns + x) * 3, j = x * layout.dx
                                sums[i] += Float(red[j])
                                sums[i + 1] += Float(green[j])
                                sums[i + 2] += Float(blue[j])
                                if transform == 7 {
                                    row[4 * x] = quantize(sums[i] / 8)
                                    row[4 * x + 1] = quantize(sums[i + 1] / 8)
                                    row[4 * x + 2] = quantize(sums[i + 2] / 8)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    package static func scaledAlpha(_ rgba: Data, width: Int, height: Int, scale: Int) throws -> [UInt8]? {
        var alpha = [UInt8](repeating: 0, count: width * height)
        rgba.withUnsafeBytes { raw in
            let pixels = raw.bindMemory(to: UInt8.self)
            for i in alpha.indices { alpha[i] = pixels[i * 4 + 3] }
        }
        guard alpha.contains(where: { $0 != 255 }) else { return nil }
        let w = width * scale, h = height * scale
        var scaled = [UInt8](repeating: 0, count: w * h)
        let error = alpha.withUnsafeMutableBytes { source in
            scaled.withUnsafeMutableBytes { target in
                var input = vImage_Buffer(data: source.baseAddress!, height: UInt(height), width: UInt(width), rowBytes: width)
                var output = vImage_Buffer(data: target.baseAddress!, height: UInt(h), width: UInt(w), rowBytes: w)
                return vImageScale_Planar8(&input, &output, nil, vImage_Flags(kvImageHighQualityResampling))
            }
        }
        guard error == kvImageNoError else { throw ProcessorError.invalidMedia("无法放大透明通道（\(error)）") }
        return scaled
    }
}

package struct CoreMLUpscaleImage: Sendable {
    let width: Int, height: Int
    let space: CGColorSpace
    let hasAlpha: Bool
    var rgba: Data
    // Source-only. Output canvases, video frames and prewarm inputs retain
    // the existing UInt8 RGBA initializer and representation.
    var cameraRGB16 = false

    /// Large malloc blocks can stay resident after free, overlapping the
    /// final decoder's two full-size surfaces. Anonymous, zero-filled pages
    /// return to the kernel on the last Data/CGDataProvider release.
    private static func storage(bytes: Int) throws -> Data {
        guard bytes >= 32 << 20 else { return Data(count: bytes) }
        guard let base = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              base != MAP_FAILED else { throw ProcessorError.invalidMedia("可用内存不足，无法创建超分画布") }
        return Data(bytesNoCopy: base, count: bytes, deallocator: .unmap)
    }

    package static func decode(_ url: URL, scale: Int, cameraRGB16: Bool = false) throws -> Self {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ProcessorError.invalidMedia("无法解码图片：\(url.lastPathComponent)")
        }
        let width = image.width, height = image.height
        guard (1...4).contains(scale), width > 0, height > 0, width <= Int.max / 4 / scale / scale / height else {
            throw ProcessorError.invalidMedia("Core ML 图片尺寸无效")
        }
        // Preserve the working RGB space and request straight RGBA, including
        // for partly transparent PNGs. No intermediate sRGB drawing context.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpaceCreateDeviceRGB()
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        if cameraRGB16 {
            guard image.bitsPerComponent == 16, image.colorSpace?.model == .rgb, !hasAlpha,
                  !image.bitmapInfo.contains(.floatComponents), max(width, height) <= 32_768,
                  width * height <= 100_000_000 else {
                throw ProcessorError.invalidMedia("相机 RAW 工作图尺寸、色彩或位深异常，请重新显影。")
            }
        }
        let stride = cameraRGB16 ? 8 : 4
        var format = vImage_CGImageFormat(
            bitsPerComponent: cameraRGB16 ? 16 : 8, bitsPerPixel: cameraRGB16 ? 64 : 32,
            colorSpace: Unmanaged.passUnretained(space),
            bitmapInfo: cameraRGB16
                ? [.byteOrder16Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)]
                : CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            version: 0, decode: nil, renderingIntent: .defaultIntent
        )
        var rgba = try storage(bytes: width * height * stride)
        let error = rgba.withUnsafeMutableBytes { storage in
            var buffer = vImage_Buffer(data: storage.baseAddress!, height: UInt(height), width: UInt(width), rowBytes: width * stride)
            return vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, vImage_Flags(kvImageNoAllocate))
        }
        guard error == kvImageNoError, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else {
            throw ProcessorError.invalidMedia("Core ML 无法读取图片像素：\(url.lastPathComponent)（\(error)）")
        }
        return Self(width: width, height: height, space: space, hasAlpha: hasAlpha, rgba: rgba, cameraRGB16: cameraRGB16)
    }

    func canvas(scale: Int) throws -> Self {
        guard (1...4).contains(scale), width > 0, height > 0, width <= Int.max / 4 / scale / scale / height,
              !cameraRGB16 || (!hasAlpha && width <= Int.max / 8 / height),
              rgba.count == width * height * (cameraRGB16 ? 8 : 4) else {
            throw ProcessorError.invalidMedia("超分源图像素或尺寸不完整")
        }
        let w = width * scale, h = height * scale
        var data = try Self.storage(bytes: w * h * 4)
        let alpha = hasAlpha ? try CoreMLUpscalePixels.scaledAlpha(rgba, width: width, height: height, scale: scale) : nil
        if let alpha {
            data.withUnsafeMutableBytes { raw in
                let pixels = raw.bindMemory(to: UInt8.self)
                for i in alpha.indices { pixels[4 * i + 3] = alpha[i] }
            }
        }
        return Self(width: w, height: h, space: space, hasAlpha: alpha != nil, rgba: data)
    }

    func cgImage(in workingSpace: CGColorSpace? = nil) throws -> CGImage {
        guard !cameraRGB16 else { throw ProcessorError.outputValidationFailed("不能把相机 RAW 输入当作超分成品") }
        let alpha: CGImageAlphaInfo = hasAlpha ? .last : .noneSkipLast
        guard let provider = CGDataProvider(data: rgba as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: workingSpace ?? space,
                                  bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw ProcessorError.outputValidationFailed("Core ML 无法创建输出图片")
        }
        return image
    }

    func writePNG(to url: URL, finalPNG: ImageMetadata.Input?, preserveLocation: Bool) throws {
        try ImageOutputEncoder.write(cgImage(in: finalPNG?.workingColorSpace), to: url, format: .png, quality: .high,
                                     capture: finalPNG?.capture, preserveLocation: preserveLocation)
    }
}
