import CoreGraphics
import Foundation
import ImageIO

/// The scaler and output encoder share one unpublished result. FFmpeg still
/// performs Lanczos on sRGB. For a PNG requiring tags, its packed 8-bit RGB(A)
/// rows are mapped directly into ImageIO instead of doing a PNG round trip.
/// The existing disk preflight charges four bytes per pixel for this stage.
struct FaithfulImageResize: Sendable {
    let source: URL
    let output: URL
    let width: Int
    let height: Int
    let features: ImageMetadata.Input
    let useLanczos: Bool
    let finalizePNG: Bool
    let bitsPerComponent: Int
    let preserveLocation: Bool
    let hasAlpha: Bool

    init(source: URL, output: URL, width: Int, height: Int, features: ImageMetadata.Input,
         options: ProcessingOptions, useLanczos: Bool, finalizePNG: Bool) {
        self.source = source
        self.output = output
        self.width = width
        self.height = height
        self.features = features
        self.useLanczos = useLanczos
        self.finalizePNG = finalizePNG
        bitsPerComponent = options.imageOutputFormat == .tiff ? 16 : 8
        preserveLocation = options.preserveLocation
        hasAlpha = useLanczos && finalizePNG
            && ImageMetadata.sourceProperties(at: source)?[kCGImagePropertyHasAlpha] as? Bool == true
    }

    private var rawURL: URL { output.appendingPathExtension("raw") }

    static func arguments(for jobs: [Self]) -> [String] {
        var arguments = ["-hide_banner", "-loglevel", "warning", "-y"]
        for job in jobs { arguments += ["-i", job.source.path] }
        for (index, job) in jobs.enumerated() {
            arguments += ["-map", "\(index):v:0", "-frames:v", "1",
                          "-vf", "scale=\(job.width):\(job.height):flags=lanczos"]
            if job.finalizePNG {
                arguments += ["-pix_fmt", job.hasAlpha ? "rgba" : "rgb24", "-f", "rawvideo", job.rawURL.path]
            } else {
                arguments += ["-update", "1", job.output.path]
            }
        }
        return arguments
    }

    func finish() async throws {
        guard !useLanczos || finalizePNG else { return }
        try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                defer { if useLanczos { try? FileManager.default.removeItem(at: rawURL) } }
                let resized = try useLanczos ? mappedRGB() : ImageMetadata.resizedImage(
                    from: source, width: width, height: height,
                    colorSpace: features.workingColorSpace, bitsPerComponent: bitsPerComponent
                )
                try ImageOutputEncoder.write(resized, to: output, format: .png, quality: .standard,
                                             capture: finalizePNG ? features.capture : nil,
                                             preserveLocation: preserveLocation)
            }
        }.value
    }

    private func mappedRGB() throws -> CGImage {
        let channels = hasAlpha ? 4 : 3
        let data = try Data(contentsOf: rawURL, options: .mappedIfSafe)
        guard data.count == width * height * channels,
              let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: channels * 8,
                bytesPerRow: width * channels, space: features.workingColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: (hasAlpha ? CGImageAlphaInfo.last : .none).rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
              ) else { throw ProcessorError.outputValidationFailed("缩放后的图片像素不完整") }
        return image
    }
}
