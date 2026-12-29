import CoreGraphics
import Foundation

/// All buffers are premultiplied RGBA in the chosen RGB space. A three-row
/// window holds the original samples while updating a single owned canvas.
/// Neighbourhoods, noise and JPEG phases are independent of strip boundaries.
package enum PhotoFilters {
    package struct BlockGrid {
        let x: Int
        let y: Int

        package init(crop: PixelRect?, width: Int, height: Int, orientation: Int) {
            // After mirroring, a partial last JPEG block is now the first.
            x = (crop?.x ?? 0) - ([2, 3, 6, 7].contains(orientation) ? width : 0)
            y = (crop?.y ?? 0) - ([3, 4, 7, 8].contains(orientation) ? height : 0)
        }
    }

    private typealias Row<Sample> = UnsafePointer<Sample>

    private static func scan<Sample: FixedWidthInteger>(
        pixels: UnsafeMutablePointer<Sample>, width: Int, height: Int, checkCancellation: () throws -> Void,
        apply: (Int, Row<Sample>, Row<Sample>, Row<Sample>, UnsafeMutablePointer<Sample>) -> Void
    ) throws {
        try PhotoFidelityProcessor.validateSize(width: width, height: height)
        guard width <= ImageTargetPlan.maximumDimension else {
            throw ProcessorError.invalidMedia("照片调整的画面宽度不能超过 32768 像素，请缩小尺寸。")
        }
        let stride = width * 4
        let rows = UnsafeMutablePointer<Sample>.allocate(capacity: stride * 3)
        rows.initialize(repeating: .zero, count: stride * 3)
        defer {
            rows.deinitialize(count: stride * 3)
            rows.deallocate()
        }
        var upper = rows, row = rows + stride, lower = rows + 2 * stride
        upper.update(from: pixels, count: stride)
        row.update(from: pixels, count: stride)
        for y in 0..<height {
            if y.isMultiple(of: 16) { try checkCancellation() }
            lower.update(from: pixels + min(y + 1, height - 1) * stride, count: stride)
            apply(y, upper, row, lower, pixels + y * stride)
            swap(&upper, &row)
            swap(&row, &lower)
        }
        try checkCancellation()
    }

    /// Range-weighted smoothing rejects large colour steps, including
    /// isoluminant ones. Extra support across weak 8-pixel seams attenuates
    /// blocking more than other variation at the exact same contrast.
    package static func clean(_ pixels: UnsafeMutablePointer<UInt16>, width: Int, height: Int,
                      level: PhotoFilterLevel, grid: BlockGrid, checkCancellation: () throws -> Void) throws {
        guard level != .off else { return }
        let started = PhotoPerformance.now
        PhotoPerformance.record("beforePhotoCleanup", seconds: 0)
        defer { PhotoPerformance.record("photoCleanup", since: started) }
        let threshold = (level == .light ? 32 : 52) * 257
        let center = level == .light ? 14 : 4
        try scan(pixels: pixels, width: width, height: height, checkCancellation: checkCancellation) {
            y, upper, row, lower, target in
            let top = (grid.y + y).isMultiple(of: 8)
            let bottom = (grid.y + y + 1).isMultiple(of: 8)
            for x in 0..<width {
                let i = x * 4
                let alpha = Int(row[i + 3])
                guard alpha > 0 else { continue }
                let r = Int(row[i]), g = Int(row[i + 1]), b = Int(row[i + 2])
                let limit = max(1, threshold * alpha / 65535)
                var total = center * limit, dr = 0, dg = 0, db = 0
                func add(_ line: Row<UInt16>, _ j: Int, _ weight: Int) {
                    // Do not propagate matte colours across alpha boundaries.
                    guard line[j + 3] == row[i + 3] else { return }
                    let red = Int(line[j]) - r
                    let green = Int(line[j + 1]) - g
                    let blue = Int(line[j + 2]) - b
                    let range = limit - max(abs(red), abs(green), abs(blue))
                    guard range > 0 else { return }
                    let w = weight * range
                    total += w
                    dr += w * red
                    dg += w * green
                    db += w * blue
                }
                let left = max(0, i - 4), right = min(width * 4 - 4, i + 4)
                add(row, left, (grid.x + x).isMultiple(of: 8) ? 6 : 2)
                add(row, right, (grid.x + x + 1).isMultiple(of: 8) ? 6 : 2)
                add(upper, i, top ? 6 : 2)
                add(lower, i, bottom ? 6 : 2)
                add(upper, left, 1)
                add(upper, right, 1)
                add(lower, left, 1)
                add(lower, right, 1)
                target[i] = UInt16(r + dr / total)
                target[i + 1] = UInt16(g + dg / total)
                target[i + 2] = UInt16(b + db / total)
            }
        }
    }

    /// Counter-based SplitMix64. A triangular, zero-mean luminance sample
    /// gives fine grain without adding coloured speckles or moving alpha.
    private static func noise(_ index: Int, seed: Int) -> (value: Int, rounding: Int) {
        var z = (UInt64(seed) << 32) &+ UInt64(index) &* 0x9e3779b97f4a7c15 &+ 0x9e3779b97f4a7c15
        z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        z ^= z >> 31
        return (Int(z & 0xffff) - Int((z >> 16) & 0xffff), Int((z >> 32) & 0xff))
    }

    static func finish<Sample: FixedWidthInteger & UnsignedInteger>(
        _ pixels: UnsafeMutablePointer<Sample>, width: Int, height: Int, photo: PhotoAdjustments,
        boxes: [PhotoFidelityProcessor.PixelBox], radius: Int, checkCancellation: () throws -> Void
    ) throws {
        guard photo.hasFinishing else { return }
        let started = PhotoPerformance.now
        PhotoPerformance.record("beforePhotoFinish", seconds: 0)
        defer { PhotoPerformance.record("photoFinish", since: started) }
        let maximum = Int(Sample.max), outside = UInt8(radius + 1)
        let sharpen = photo.sharpen == .off ? 0 : (photo.sharpen == .light ? 36 : 68)
        let rowWidth = photo.preview?.rowWidth ?? width
        let offset = (photo.preview?.output.y ?? 0) * rowWidth + (photo.preview?.output.x ?? 0)
        var protection = [UInt8](repeating: outside, count: boxes.isEmpty ? 0 : width)
        try scan(pixels: pixels, width: width, height: height, checkCancellation: checkCancellation) {
            y, upper, row, lower, target in
            if !protection.isEmpty {
                PhotoFidelityProcessor.distances(&protection, y: y, boxes: boxes, radius: radius)
            }
            for x in 0..<width {
                let distance = protection.isEmpty ? Int(outside) : Int(protection[x])
                let i = x * 4, alpha = Int(row[i + 3])
                guard distance > 0, alpha > 0 else { continue }
                func luma(_ line: Row<Sample>, _ j: Int) -> Int {
                    (54 * Int(line[j]) + 183 * Int(line[j + 1]) + 19 * Int(line[j + 2]) + 128) >> 8
                }
                // Keep eight fractional bits until after feathering. Use
                // independent bits of the same seeded sample to round grain
                // stochastically. Otherwise levels 1–4% vanish on RGB8.
                let value = luma(row, i)
                var delta = 0, rounding = 128
                if sharpen > 0 {
                    func highPass(_ line: Row<Sample>, _ j: Int) -> Int {
                        line[j + 3] == row[i + 3] ? value - luma(line, j) : 0
                    }
                    let residual = highPass(row, max(i - 4, 0)) + highPass(row, min(i + 4, 4 * width - 4))
                        + highPass(upper, i) + highPass(lower, i)
                    let cap = alpha * 256 * 9 / 255
                    delta = min(cap, max(-cap, residual * sharpen * 256 / 400))
                }
                if photo.grainPercent > 0 {
                    let envelope = max(0, min(alpha, min(value, alpha - value) * 4))
                    let sample = noise(offset + y * rowWidth + x, seed: photo.grainSeed)
                    delta += sample.value * envelope * photo.grainPercent * 12 * 256 / (65535 * 100 * 255)
                    rounding = sample.rounding
                }
                delta = delta * distance / Int(outside)
                let change = (delta + (delta < 0 ? -rounding : rounding)) / 256
                guard change != 0 else { continue }
                for c in i..<(i + 3) {
                    target[c] = Sample(min(alpha, maximum, max(0, Int(row[c]) + change)))
                }
            }
        }
    }
}
