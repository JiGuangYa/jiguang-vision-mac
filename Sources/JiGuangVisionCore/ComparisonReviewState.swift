import CoreGraphics
import Foundation

/// Shared by every pane, including the paired original. Point offsets are
/// clamped per pane so a smaller result can never be dragged off screen.
public struct ComparisonReviewState: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        case toggle = "点击切换", sideBySide = "左右并排", slider = "滑块", grid = "四宫格"
    }

    public struct Cell: Equatable, Sendable {
        public let index: Int
        public let original: Bool
    }

    public enum KeyAction: Equatable, Sendable {
        case consume, previous, next, pan(CGSize), pass
    }

    public var mode: Mode = .slider {
        didSet { if oldValue != mode { fit(); showsOriginal = false } }
    }
    public var split = 0.5
    public var showsOriginal = false
    public var sameInputOnly = false
    public private(set) var holdingOriginal = false
    public private(set) var relativeZoom: CGFloat = 1
    public private(set) var pixelMultiplier: CGFloat?
    public private(set) var pan = CGSize.zero

    public init() {}

    public mutating func fit() {
        relativeZoom = 1
        pixelMultiplier = nil
        pan = .zero
    }

    public mutating func actualPixels(_ multiplier: Int) {
        guard [1, 2, 4].contains(multiplier) else { return }
        if let pixelMultiplier { rescalePan(CGFloat(multiplier) / pixelMultiplier) }
        pixelMultiplier = CGFloat(multiplier)
        relativeZoom = 1
    }

    public mutating func magnify(by factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        if let pixelMultiplier {
            let clamped = min(16, max(0.01, pixelMultiplier * factor))
            rescalePan(clamped / pixelMultiplier)
            self.pixelMultiplier = clamped
        } else {
            let clamped = min(32, max(1, relativeZoom * factor))
            rescalePan(clamped / relativeZoom)
            relativeZoom = clamped
        }
    }

    private mutating func rescalePan(_ factor: CGFloat) {
        // The point under the center crosshair stays fixed while inspecting
        // a detail at successively higher physical resolutions.
        pan = CGSize(width: pan.width * factor, height: pan.height * factor)
    }

    public func paneSize(in canvas: CGSize) -> CGSize {
        CGSize(width: max(1, mode == .sideBySide || mode == .grid ? (canvas.width - 1) / 2 : canvas.width),
               height: max(1, mode == .grid ? (canvas.height - 1) / 2 : canvas.height))
    }

    public var padding: CGFloat { mode == .grid ? 6 : 18 }

    public func zoom(for image: ComparisonPixelSize, pane: CGSize, backing: CGFloat) -> CGFloat {
        guard let pixelMultiplier else { return relativeZoom }
        return pixelMultiplier * ComparisonResolution.actualPixelZoom(imageSize: image, canvasSize: pane,
            sideBySide: false, padding: padding, backingScale: backing, interfaceScale: 1)
    }

    private func limits(for image: ComparisonPixelSize, pane: CGSize, backing: CGFloat) -> CGSize {
        ComparisonResolution.panLimits(imageSize: image, canvasSize: pane, sideBySide: false,
                                       padding: padding, zoom: zoom(for: image, pane: pane, backing: backing))
    }

    public func viewport(for image: ComparisonPixelSize, pane: CGSize, backing: CGFloat) -> ComparisonViewport {
        let offset = ComparisonResolution.clampedPan(pan, limits: limits(for: image, pane: pane, backing: backing))
        return ComparisonViewport(size: pane, padding: padding,
                                  zoom: zoom(for: image, pane: pane, backing: backing), offset: offset)
    }

    public mutating func move(to offset: CGSize, images: [ComparisonPixelSize], pane: CGSize, backing: CGFloat) {
        var maximum = CGSize.zero
        for image in images {
            let size = limits(for: image, pane: pane, backing: backing)
            maximum.width = max(maximum.width, size.width)
            maximum.height = max(maximum.height, size.height)
        }
        pan = ComparisonResolution.clampedPan(offset, limits: maximum)
    }

    /// Leading cell follows the selection. Never manufacture duplicate results
    /// to fill a grid. With two results the bottom row shows both originals.
    public static func cells(count: Int, selected: Int,
                             shareSource: (Int, Int) -> Bool = { _, _ in false }) -> [Cell] {
        guard selected >= 0, selected < count else { return [] }
        let results = (0..<min(4, count)).map { offset in
            let remaining = count - selected
            return Cell(index: offset < remaining ? selected + offset : offset - remaining, original: false)
        }
        var originals = [Cell]()
        for result in results where results.count + originals.count < 4 {
            if !originals.contains(where: { shareSource($0.index, result.index) }) {
                originals.append(Cell(index: result.index, original: true))
            }
        }
        return results + originals
    }

    public static func neighbor(_ index: Int, count: Int, next: Bool) -> Int? {
        guard count > 1, index >= 0, index < count else { return nil }
        if next { return index == count - 1 ? 0 : index + 1 }
        return index == 0 ? count - 1 : index - 1
    }

    public mutating func releaseKeys() { holdingOriginal = false }

    public mutating func key(code: UInt16, down: Bool, shift: Bool = false, modified: Bool = false,
                             repeated: Bool = false, canNavigate: Bool = true) -> KeyAction {
        if code == 49, !down, holdingOriginal {
            releaseKeys()
            return .consume
        }
        guard down, !modified else { return .pass }
        if code == 49, !shift {
            if !repeated { holdingOriginal = true }
            return .consume
        }
        if [123, 124, 125, 126].contains(code) {
            if shift {
                return .pan(CGSize(width: code == 123 ? -64 : code == 124 ? 64 : 0,
                                   height: code == 126 ? -64 : code == 125 ? 64 : 0))
            }
            if canNavigate { return code == 123 || code == 126 ? .previous : .next }
            if mode == .slider, code == 123 || code == 124 {
                split = min(1, max(0, split + (code == 123 ? -0.05 : 0.05)))
                return .consume
            }
        }
        if mode == .toggle, [36, 76].contains(code) {
            if !repeated { showsOriginal.toggle() }
            return .consume
        }
        return .pass
    }
}
