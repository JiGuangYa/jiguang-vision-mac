import Foundation

public struct ComparisonPixelSize: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

}

public struct ComparisonImageCrop {
    public let pixels: CGRect
    public let frame: CGRect
}

public struct ComparisonViewport: Equatable {
    public let size: CGSize
    public let padding: CGFloat
    public let zoom: CGFloat
    public let offset: CGSize

    public init(size: CGSize, padding: CGFloat, zoom: CGFloat, offset: CGSize) {
        self.size = size
        self.padding = padding
        self.zoom = zoom
        self.offset = offset
    }

    public func crop(imageSize: ComparisonPixelSize, rasterSize: ComparisonPixelSize) -> ComparisonImageCrop? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              padding.isFinite, zoom.isFinite, zoom > 0,
              offset.width.isFinite, offset.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              rasterSize.width > 0, rasterSize.height > 0 else { return nil }
        let fit = min(max(size.width - padding * 2, 1) / CGFloat(imageSize.width),
                      max(size.height - padding * 2, 1) / CGFloat(imageSize.height))
        let width = CGFloat(imageSize.width) * fit * zoom
        let height = CGFloat(imageSize.height) * fit * zoom
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let imageFrame = CGRect(x: (size.width - width) / 2 + offset.width,
                                y: (size.height - height) / 2 + offset.height,
                                width: width, height: height)
        let visible = imageFrame.intersection(CGRect(origin: .zero, size: size))
        guard !visible.isNull, !visible.isEmpty else { return nil }
        let scaleX = width / CGFloat(rasterSize.width)
        let scaleY = height / CGFloat(rasterSize.height)
        // Keep neighboring pixels for interpolation. Round outward in image
        // space, then map that exact crop back into the original image frame.
        let pixels = CGRect(x: (visible.minX - imageFrame.minX) / scaleX,
                            y: (visible.minY - imageFrame.minY) / scaleY,
                            width: visible.width / scaleX, height: visible.height / scaleY)
            .insetBy(dx: -4, dy: -4).integral
            .intersection(CGRect(x: 0, y: 0, width: rasterSize.width, height: rasterSize.height))
        return ComparisonImageCrop(pixels: pixels, frame: CGRect(
            x: imageFrame.minX + pixels.minX * scaleX,
            y: imageFrame.minY + pixels.minY * scaleY,
            width: pixels.width * scaleX, height: pixels.height * scaleY
        ))
    }
}

public enum ComparisonResolution {
    public static let maximumPixelDimension = 32_768
    private static let buckets = [
        128, 256, 512, 1_024, 2_048, 4_096, 8_192, 16_384, maximumPixelDimension
    ]

    public static func actualPixelZoom(
        imageSize: ComparisonPixelSize,
        canvasSize: CGSize,
        sideBySide: Bool,
        padding: CGFloat,
        backingScale: CGFloat,
        interfaceScale: CGFloat
    ) -> CGFloat {
        let paneWidth = sideBySide ? (canvasSize.width - 1) / 2 : canvasSize.width
        let width = max(paneWidth - padding * 2, 1)
        let height = max(canvasSize.height - padding * 2, 1)
        let fit = min(width / CGFloat(imageSize.width), height / CGFloat(imageSize.height))
        guard fit.isFinite, fit > 0, backingScale.isFinite, backingScale > 0,
              interfaceScale.isFinite, interfaceScale > 0 else { return 1 }
        return 1 / (fit * backingScale * interfaceScale)
    }

    /// Keep the fitted image's edges reachable without allowing it to be
    /// dragged out of view. Letterboxed axes remain centered until they fill
    /// the viewport, including in each half of a side-by-side comparison.
    public static func panLimits(
        imageSize: ComparisonPixelSize,
        canvasSize: CGSize,
        sideBySide: Bool,
        padding: CGFloat,
        zoom: CGFloat
    ) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              canvasSize.width.isFinite, canvasSize.height.isFinite,
              canvasSize.width > 0, canvasSize.height > 0,
              zoom.isFinite, zoom > 1 else { return .zero }
        let paneWidth = sideBySide ? (canvasSize.width - 1) / 2 : canvasSize.width
        let width = max(paneWidth - padding * 2, 1)
        let height = max(canvasSize.height - padding * 2, 1)
        let fit = min(width / CGFloat(imageSize.width), height / CGFloat(imageSize.height))
        return CGSize(
            width: max((CGFloat(imageSize.width) * fit * zoom - width) / 2, 0),
            height: max((CGFloat(imageSize.height) * fit * zoom - height) / 2, 0)
        )
    }

    public static func clampedPan(_ offset: CGSize, limits: CGSize) -> CGSize {
        CGSize(
            width: offset.width.isFinite ? min(max(offset.width, -limits.width), limits.width) : 0,
            height: offset.height.isFinite ? min(max(offset.height, -limits.height), limits.height) : 0
        )
    }

    public static func targetPixelDimension(
        viewSize: CGSize,
        backingScale: CGFloat,
        zoom: CGFloat,
        imageSize: ComparisonPixelSize? = nil
    ) -> Int {
        let width = viewSize.width.isFinite ? max(viewSize.width, 1) : 1
        let height = viewSize.height.isFinite ? max(viewSize.height, 1) : 1
        let longestSide: CGFloat
        if let imageSize, imageSize.width > 0, imageSize.height > 0 {
            let fit = min(width / CGFloat(imageSize.width), height / CGFloat(imageSize.height))
            longestSide = CGFloat(max(imageSize.width, imageSize.height)) * fit
        } else {
            longestSide = max(width, height)
        }
        let safeBackingScale = backingScale.isFinite ? max(backingScale, 1) : 1
        let safeZoom = zoom.isFinite ? max(zoom, 1) : 1
        let requested = min(
            ceil(longestSide * safeBackingScale * safeZoom),
            CGFloat(maximumPixelDimension)
        )
        return buckets.first(where: { CGFloat($0) >= requested }) ?? maximumPixelDimension
    }
}

