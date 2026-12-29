import CoreGraphics
import Foundation
import UniformTypeIdentifiers

extension PhotoAdjustments {
    /// Share the actual filter and fusion limits with the inspector and
    /// inference estimate. A tiny crop still has to decode its full source.
    package func sizeIssue(width: Int, height: Int, plan: ImageTargetPlan) -> String? {
        guard isActive else { return nil }
        guard !plan.outputLimitExceeded, plan.finalWidth > 0, plan.finalHeight > 0 else {
            return "图片太小或目标超限，请调整裁切比例或尺寸。"
        }
        if (preDenoise != .off && (plan.sourceCrop?.width ?? width) > ImageTargetPlan.maximumDimension)
            || (hasFinishing && plan.finalWidth > ImageTargetPlan.maximumDimension) {
            return "照片调整的画面宽度不能超过 32768 像素，请缩小尺寸。"
        }
        do {
            try PhotoFidelityProcessor.validateSize(width: width, height: height)
            try PhotoFidelityProcessor.validateSize(width: plan.finalWidth, height: plan.finalHeight)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func plan(width: Int, height: Int, options: ProcessingOptions) -> ImageTargetPlan {
        let full = ImageTargetPlan.plan(sourceWidth: width, sourceHeight: height,
                                        sizing: options.imageOutputSizing, scale: options.scale, crop: crop)
        guard let preview, !full.outputLimitExceeded else { return full }
        return ImageTargetPlan(sourceCrop: preview.source, requestedScale: full.requestedScale,
                               finalWidth: preview.output.width, finalHeight: preview.output.height,
                               exceedsModel: full.exceedsModel,
                               normalizedSourceRegion: preview.source.normalized(width: width, height: height),
                               outputLimitExceeded: false)
    }

    func plan(for image: CGImage, options: ProcessingOptions) throws -> ImageTargetPlan {
        let plan = plan(width: image.width, height: image.height, options: options)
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
    package func prepare(snapshot: URL, output: URL, features: ImageMetadata.Input, options: ProcessingOptions,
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
        if features.isCameraRAW {
            // Camera negatives are opaque. The filter uses an RGBA16 canvas
            // for its neighbourhood weights, but the model reader requires
            // RGB16 without an alpha channel. Reuse the same pixel provider.
            guard let provider = result.dataProvider,
                  let opaque = CGImage(width: result.width, height: result.height, bitsPerComponent: 16,
                                       bitsPerPixel: 64, bytesPerRow: result.bytesPerRow, space: features.workingColorSpace,
                                       bitmapInfo: [.byteOrder16Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)],
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw ProcessorError.invalidMedia("无法生成相机原片的高精度工作图，请缩小画面后重试。") }
            try CameraRAWWorkPNG.write(opaque, to: output, check: checkCancellation)
        } else {
            try ImageOutputEncoder.write(result, to: output, format: .png, quality: .standard, capture: nil, preserveLocation: false)
        }
        try checkCancellation()
    }
}
