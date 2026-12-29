import CoreGraphics
import Foundation
import UniformTypeIdentifiers

extension PhotoAdjustments {
    func plan(for image: CGImage, options: ProcessingOptions) throws -> ImageTargetPlan {
        let plan = ImageTargetPlan.plan(sourceWidth: image.width, sourceHeight: image.height,
                                        sizing: options.imageOutputSizing, scale: options.scale, crop: crop)
        guard !plan.outputLimitExceeded else { throw ProcessorError.invalidMedia("图片太小或目标超限，请调整裁切比例或尺寸。") }
        return plan
    }

    func cropped(_ source: CGImage, to crop: PixelRect?) throws -> CGImage {
        guard let crop else { return source }
        guard let cropped = source.cropping(to: crop.rect), cropped.width == crop.width, cropped.height == crop.height else {
            throw ProcessorError.invalidMedia("无法按指定画幅裁切原图，请调整比例。")
        }
        return cropped
    }

    /// Work on the frozen original in its upright working space. The 16-bit
    /// staging image is retained for interpolation. Only the network's own
    /// byte RGB input/output boundary is quantized.
    func prepare(snapshot: URL, output: URL, features: ImageMetadata.Input, options: ProcessingOptions,
                 expected: ImageTargetPlan, checkCancellation: () throws -> Void) throws {
        try checkCancellation()
        let result = try autoreleasepool {
            let original = try PhotoFidelityProcessor.orientedImage(at: snapshot)
            guard original.width == features.orientedSize.width, original.height == features.orientedSize.height,
                  try plan(for: original, options: options) == expected else {
                throw ProcessorError.invalidMedia("原图尺寸或裁切范围已改变，请重新载入素材。")
            }
            let image = try cropped(original, to: expected.sourceCrop)
            let width = image.width, height = image.height
            let space = features.workingColorSpace
            let format = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 16,
                                         bytesPerRow: width * 8, space: space, bitmapInfo: format),
                  let data = canvas.data else { throw ProcessorError.invalidMedia("无法分配照片预处理画布，请缩小图片。") }
            canvas.setBlendMode(.copy)
            canvas.interpolationQuality = .none
            try PhotoFidelityProcessor.drawSource(image, into: canvas, space: space, checkCancellation: checkCancellation)
            // Only a JPEG's stored orientation defines its encoded 8×8 grid.
            // A lossless file may contain a previously exported, blocked
            // photo, but rotating its storage must not move the visible grid.
            let jpeg = UTType(filenameExtension: snapshot.pathExtension)?.conforms(to: .jpeg) == true
            let grid = PhotoFilters.BlockGrid(crop: expected.sourceCrop, width: original.width, height: original.height,
                                              orientation: jpeg ? features.orientation : 1)
            try PhotoFilters.clean(data.assumingMemoryBound(to: UInt16.self), width: width, height: height,
                                   level: preDenoise, grid: grid, checkCancellation: checkCancellation)
            guard let image = canvas.makeImage() else { throw ProcessorError.invalidMedia("无法生成照片预处理结果") }
            return image
        }
        try checkCancellation()
        try ImageOutputEncoder.write(result, to: output, format: .png, quality: .standard, capture: nil, preserveLocation: false)
        try checkCancellation()
    }
}
