import AppKit
import SwiftUI

/// Neutral image backing shared by the workspace, thumbnails and comparisons.
/// Checkerboard cells are display-only and never become part of an output file.
struct PreviewImageSurface: View {
    private let image: Image
    private let hasAlpha: Bool

    init(image: CGImage) {
        self.image = Image(decorative: image, scale: 1)
        hasAlpha = Self.hasAlpha(image)
    }

    init(image: NSImage) {
        self.image = Image(nsImage: image)
        if let bitmap = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            hasAlpha = Self.hasAlpha(bitmap)
        } else {
            hasAlpha = image.representations.contains { ($0 as? NSBitmapImageRep)?.hasAlpha == true }
        }
    }

    static func hasAlpha(_ image: CGImage) -> Bool {
        ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    }

    var body: some View {
        image.resizable().interpolation(.high).scaledToFit()
            .background { if hasAlpha { PreviewTransparencyGrid() } }
    }
}

struct PreviewTransparencyGrid: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.88)))
            let cell: CGFloat = 12
            var darkCells = Path()
            for row in 0...Int(size.height / cell) {
                for column in 0...Int(size.width / cell) where (row + column).isMultiple(of: 2) {
                    darkCells.addRect(CGRect(x: CGFloat(column) * cell, y: CGFloat(row) * cell, width: cell, height: cell))
                }
            }
            context.fill(darkCells, with: .color(Color(white: 0.72)))
        }.accessibilityHidden(true)
    }
}

/// The image-only layer is separate from controls so its actual rendered
/// pixels can be checked without mocking native buttons or the glass handle.
struct PreviewComparisonImageLayers: View {
    let leftImage: NSImage
    let rightImage: NSImage
    let size: CGSize
    let splitPosition: Double

    var body: some View {
        let width = max(1, size.width)
        let splitWidth = width * min(1, max(0, splitPosition))
        // Keep both images in the same full-canvas coordinate space, but
        // composite only disjoint regions. An alpha image must never reveal
        // the other result beneath it or become darker through double blending.
        HStack(spacing: 0) {
            PreviewImageSurface(image: leftImage)
                .frame(width: width, height: size.height)
                .frame(width: splitWidth, alignment: .leading)
                .clipped()
            PreviewImageSurface(image: rightImage)
                .frame(width: width, height: size.height)
                .frame(width: width - splitWidth, alignment: .trailing)
                .clipped()
        }
        .frame(width: width, height: size.height)
        .background(Color(nsColor: .underPageBackgroundColor))
    }
}
