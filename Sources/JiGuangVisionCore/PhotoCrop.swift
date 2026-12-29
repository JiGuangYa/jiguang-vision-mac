import CoreGraphics
import Foundation

/// Ignore only the floating-point residue of normalizing and then projecting
/// a pixel boundary. Fractional edges still cover every intersected pixel.
func photoPixelEdge(_ pixel: Double, dimension: Int) -> Double {
    let nearest = pixel.rounded()
    return abs(pixel - nearest) <= 4 * Double(dimension).ulp ? nearest : pixel
}

/// All dimensions and focus coordinates refer to the upright, uncropped
/// photograph. Focus is the desired centre, clamped to keep the crop inside.
public struct PhotoCrop: Codable, Sendable, Equatable {
    public enum Ratio: String, CaseIterable, Codable, Sendable {
        case off, free
        case landscape16 = "16:9", landscape3 = "3:2", landscape4 = "4:3"
        case square = "1:1", portrait9 = "9:16", portrait2 = "2:3", portrait3 = "3:4"

        public var title: String {
            switch self {
            case .off: "关闭"
            case .free: "自由"
            default: rawValue
            }
        }

        var units: (Int, Int)? {
            switch self {
            case .off, .free: nil
            case .landscape16: (16, 9)
            case .landscape3: (3, 2)
            case .landscape4: (4, 3)
            case .square: (1, 1)
            case .portrait9: (9, 16)
            case .portrait2: (2, 3)
            case .portrait3: (3, 4)
            }
        }
    }

    public enum Position: String, Codable, Sendable { case center, focus }
    public var ratio: Ratio
    public var position: Position
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(ratio: Ratio = .off, position: Position = .center, x: Double = 0.5, y: Double = 0.5,
                width: Double = 0.8, height: Double = 0.8) {
        self.ratio = ratio
        self.position = position
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isActive: Bool { ratio != .off }

    public var validationIssue: String? {
        guard (0...1).contains(x), (0...1).contains(y) else { return "裁切焦点的横纵坐标必须在 0–1 之间" }
        guard width > 0, width <= 1, height > 0, height <= 1 else {
            return "自由裁切的宽高比例必须大于 0 且不超过 1"
        }
        return nil
    }

    public var summary: String {
        let size = ratio == .free ? "自由 \(width)×\(height)" : ratio.title
        let location = position == .center ? "居中" : "焦点 \(x), \(y)"
        return "裁切 \(size) · \(location)"
    }

    var fileSuffix: String {
        guard isActive else { return "" }
        let size = ratio == .free ? "free\(width)x\(height)" : ratio.rawValue.replacingOccurrences(of: ":", with: "x")
        let location = position == .center ? "center" : "p\(x)_\(y)"
        return "-crop\(size)-\(location)"
    }

    func region(width w: Int, height h: Int) -> PixelRect? {
        guard isActive, validationIssue == nil, w > 0, h > 0,
              w <= Int(Int32.max), h <= Int(Int32.max) else { return nil }
        let cw: Int, ch: Int
        func pixelPosition(_ fraction: Double, _ size: Int) -> Double {
            // Half-pixel ties must round the same for a decimal from the CLI
            // and for its nearest floating-point representation in a slider.
            photoPixelEdge(fraction * Double(size) * 2, dimension: size * 2) / 2
        }
        if let (a, b) = ratio.units {
            // Whole multiples avoid a second resize and a near-but-incorrect
            // aspect ratio on odd-sized originals.
            let multiple = min(w / a, h / b)
            guard multiple > 0 else { return nil }
            cw = a * multiple
            ch = b * multiple
        } else {
            cw = max(1, Int(pixelPosition(width, w).rounded()))
            ch = max(1, Int(pixelPosition(height, h).rounded()))
        }
        func origin(_ size: Int, _ kept: Int, _ focus: Double) -> Int {
            if position == .center || focus == 0.5 { return (size - kept) / 2 }
            let offset = pixelPosition(focus, size) - Double(kept) / 2
            return min(size - kept, max(0, Int(offset.rounded())))
        }
        return PixelRect(x: origin(w, cw, x), y: origin(h, ch, y), width: cw, height: ch)
    }
}

extension PixelRect {
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    func normalized(width w: Int, height h: Int) -> CGRect {
        CGRect(x: Double(x) / Double(w), y: Double(y) / Double(h),
               width: Double(width) / Double(w), height: Double(height) / Double(h))
    }
}

extension ImageProtectionRectangle {
    /// Intersect in oriented source pixels before rounding to output pixels.
    /// Do not slide an outside rectangle onto the nearest retained edge.
    package func clipped(to crop: PixelRect, width w: Int, height h: Int) -> Self? {
        guard isValid, w > 0, h > 0, crop.width > 0, crop.height > 0 else { return nil }
        let left = max(Double(crop.x), photoPixelEdge(x * Double(w), dimension: w))
        let top = max(Double(crop.y), photoPixelEdge(y * Double(h), dimension: h))
        let right = min(crop.rect.maxX, photoPixelEdge((x + width) * Double(w), dimension: w))
        let bottom = min(crop.rect.maxY, photoPixelEdge((y + height) * Double(h), dimension: h))
        guard left < right, top < bottom else { return nil }
        let result = Self(x: (left - Double(crop.x)) / Double(crop.width),
                          y: (top - Double(crop.y)) / Double(crop.height),
                          width: (right - left) / Double(crop.width), height: (bottom - top) / Double(crop.height), id: id)
        return result.isValid ? result : nil
    }
}
