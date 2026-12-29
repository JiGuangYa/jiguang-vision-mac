import CoreGraphics
import Foundation
import ImageIO

extension CameraRAW {
    // Mark only the exact work images in this invocation. Neither a PNG file
    // name nor a wide profile identifies a camera input. The runner takes a
    // snapshot before crossing into detached I/O tasks.
    @TaskLocal static var modelInputs: Set<String> = []

    static func isPrepared(_ url: URL) -> Bool {
        !modelInputs.isEmpty && modelInputs.contains(url.standardizedFileURL.path)
    }

    static func withModelInput<T>(_ url: URL, fromCamera: Bool,
                                  perform: () async throws -> T) async rethrows -> T {
        guard fromCamera else { return try await perform() }
        return try await $modelInputs.withValue([url.standardizedFileURL.path]) { try await perform() }
    }

    /// Vision's focus region and the existing preview are bottom-left based.
    /// Draw the same region into a P3 canvas without an 8-bit NSBitmapImageRep.
    static func writeCrop(_ image: CGImage, sourceRect: CGRect, side: Int, to output: URL) throws {
        guard let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 16, bytesPerRow: 0,
                                     space: workingSpace,
                                     bitmapInfo: CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ImageQualityAuditError.cannotCreateSample
        }
        canvas.interpolationQuality = .high
        canvas.scaleBy(x: CGFloat(side) / sourceRect.width, y: CGFloat(side) / sourceRect.height)
        canvas.translateBy(x: -sourceRect.minX, y: -sourceRect.minY)
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let cropped = canvas.makeImage() else { throw ImageQualityAuditError.cannotCreateSample }
        try ImageOutputEncoder.write(cropped, to: output, format: .png, quality: .high, capture: nil, preserveLocation: false)
    }

    /// Keep the full RGB16 samples until Core ML tile preparation. Never tag
    /// the interchange image with camera metadata.
    static func writePNG(
        from source: URL, to destination: URL, colorSpace: CGColorSpace?,
        expectedSource: Revision? = nil,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws {
        try autoreleasepool {
            let manager = FileManager.default
            guard !manager.fileExists(atPath: destination.path) else {
                throw ProcessorError.invalidMedia("相机 RAW 工作图路径已被占用，请更换输出目录后重试。")
            }
            if let expectedSource, try Revision(source) != expectedSource { throw Failure.changed }
            let frame = try render(at: source, colorSpace: colorSpace, checkCancellation: checkCancellation)
            try checkCancellation()
            // Only complete, validated inputs may become visible to a
            // directory prediction. Never open an existing source for write.
            let temp = destination.deletingLastPathComponent().appendingPathComponent(".jgv-raw-\(UUID()).png")
            defer { try? manager.removeItem(at: temp) }
            do {
                try CameraRAWWorkPNG.write(frame.image, to: temp, check: checkCancellation)
            } catch let error as ProcessorError { throw error }
            catch is CancellationError { throw CancellationError() }
            catch {
                throw ProcessorError.outputValidationFailed("无法写入相机 RAW 工作图，请检查输出目录的空间和写入权限。")
            }
            try checkCancellation()
            guard let properties = ImageMetadata.sourceProperties(at: temp),
                  properties[kCGImagePropertyDepth] as? Int == 16,
                  properties[kCGImagePropertyPixelWidth] as? Int == frame.width,
                  properties[kCGImagePropertyPixelHeight] as? Int == frame.height else {
                throw ProcessorError.outputValidationFailed("相机 RAW 工作图丢失位深或尺寸，请检查磁盘空间后重试。")
            }
            if let expectedSource, try Revision(source) != expectedSource { throw Failure.changed }
            try checkCancellation()
            try manager.moveItem(at: temp, to: destination)
        }
    }
}

extension MediaProcessor {
    func prepareCameraRAW(from source: URL, to destination: URL, features: ImageMetadata.Input,
                          fraction: Double, progress: ProgressHandler) throws {
        let space = features.workingColorSpace
        let name = space.name == CGColorSpace.sRGB ? "sRGB" : "Display P3"
        progress(ProgressUpdate(fraction: fraction, stage: "相机 RAW 显影",
                                detail: "16 位 \(name) · \(features.url.lastPathComponent)", input: features.url))
        try CameraRAW.writePNG(from: source, to: destination, colorSpace: space,
                               expectedSource: features.cameraRevision, checkCancellation: checkCancellation)
    }
}
