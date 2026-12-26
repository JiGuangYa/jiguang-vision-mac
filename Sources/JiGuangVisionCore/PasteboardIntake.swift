import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Values extracted from a pasteboard by the platform adapter. Keeping this
/// value type separate makes the content-to-action decision testable without
/// touching the process-wide pasteboard.
public struct PasteboardSnapshot: Sendable {
    public let fileURLs: [URL]
    public let imageData: Data?
    public let textPresent: Bool
    public let hasOtherContent: Bool

    public init(fileURLs: [URL] = [], imageData: Data? = nil, textPresent: Bool = false, hasOtherContent: Bool = false) {
        self.fileURLs = fileURLs
        self.imageData = imageData
        self.textPresent = textPresent
        self.hasOtherContent = hasOtherContent
    }

    /// Reads the parts that matter from a pasteboard. A picture often comes in
    /// several encodings: the one with the most pixels wins, then PNG.
    public init(reading pasteboard: NSPasteboard) {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        fileURLs = PasteboardIntake.fileURLsOnly(objects.map { $0 as URL })
        textPresent = pasteboard.string(forType: .string)?.isEmpty == false
        guard fileURLs.isEmpty else {
            imageData = nil
            hasOtherContent = false
            return
        }
        let imageTypes = (pasteboard.types ?? []).filter { UTType($0.rawValue)?.conforms(to: .image) == true }
        var best: (data: Data, pixels: Int)?
        for type in imageTypes.filter({ $0 == .png }) + imageTypes.filter({ $0 != .png }) {
            guard let data = pasteboard.data(forType: type),
                  let pixels = PasteboardIntake.largestImageFrame(data)?.pixels, pixels > best?.pixels ?? 0 else { continue }
            best = (data, pixels)
        }
        imageData = best?.data
            ?? (pasteboard.readObjects(forClasses: [NSImage.self])?.first as? NSImage)?.tiffRepresentation
        hasOtherContent = pasteboard.pasteboardItems?.isEmpty == false && imageData == nil && !textPresent
    }
}

/// Pure pasteboard classification used by the AppKit adapter and self-tests.
public enum PasteboardIntakeAction: Equatable, Sendable {
    case empty
    case files([URL])
    case image
    case text
    case unsupported
}

public enum PasteboardIntakeError: LocalizedError, Equatable {
    case unreadableImage
    case imageTooLarge(pixels: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableImage: "剪贴板里的图片无法读取。"
        case .imageTooLarge(let pixels):
            "图片有 \(pixels / 1_000_000) 百万像素，超过粘贴上限 \(PasteboardIntake.maximumPixels / 1_000_000) 百万。请先存成文件，再添加到队列。"
        }
    }
}

public enum PasteboardIntake {
    /// Pasted pictures are decoded in memory in one piece, at 4 to 8 bytes per
    /// pixel. Files take a path that bounds memory instead.
    public static let maximumPixels = 200_000_000

    /// The frame to decode, checked before any pixel is decoded.
    public static func frameToPaste(_ data: Data, maximumPixels: Int = maximumPixels) throws -> Int {
        guard let frame = largestImageFrame(data) else { throw PasteboardIntakeError.unreadableImage }
        guard frame.pixels <= maximumPixels else { throw PasteboardIntakeError.imageTooLarge(pixels: frame.pixels) }
        return frame.index
    }

    public static func fileURLsOnly(_ urls: [URL]) -> [URL] {
        urls.filter { $0.isFileURL }
    }

    public static func classify(_ snapshot: PasteboardSnapshot) -> PasteboardIntakeAction {
        let files = fileURLsOnly(snapshot.fileURLs)
        if !files.isEmpty { return .files(files) }
        if let imageData = snapshot.imageData, !imageData.isEmpty { return .image }
        if snapshot.textPresent { return .text }
        return snapshot.hasOtherContent ? .unsupported : .empty
    }

    /// Multi-page TIFFs may carry a low-resolution preview before the full
    /// image. Select by pixel count so paste never silently downsizes Retina or
    /// browser-provided image data.
    public static func largestImageFrame(_ data: Data) -> (index: Int, pixels: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }
        var bestIndex = 0
        var bestPixels = 0
        for index in 0..<count {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let pixels = width.multipliedReportingOverflow(by: height)
            if !pixels.overflow && pixels.partialValue > bestPixels {
                bestPixels = pixels.partialValue
                bestIndex = index
            }
        }
        return bestPixels > 0 ? (bestIndex, bestPixels) : nil
    }
}
