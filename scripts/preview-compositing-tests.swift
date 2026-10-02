import AppKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

// Compile alongside PreviewImageSurface.swift to test the real image layer.
// ImageRenderer validates bitmap composition, not native window chrome.
@main
struct PreviewCompositingTests {
    struct Failure: Error { let message: String }

    @MainActor
    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("Preview compositing tests failed: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    static func run() throws {
        guard CommandLine.arguments.count == 2 else { throw Failure(message: "Expected fresh output directory") }
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        guard !FileManager.default.fileExists(atPath: output.path) else { throw Failure(message: "Output directory must be fresh") }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let size = CGSize(width: 288, height: 192)
        var failures: [String] = []

        func fixture(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat,
                     width: Int = 288, height: Int = 192, patterned: Bool = false) -> NSImage {
            let fixtureSize = CGSize(width: width, height: height)
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: alpha))
            context.fill(CGRect(origin: .zero, size: fixtureSize))
            if patterned {
                context.setBlendMode(.copy)
                for index in 0..<8 {
                    context.setFillColor(CGColor(red: CGFloat(index) / 7, green: 0.6, blue: 1 - CGFloat(index) / 7,
                                                 alpha: CGFloat(index + 1) / 8))
                    context.fill(CGRect(x: index * width / 8, y: height / 4, width: width / 8, height: height / 2))
                }
            }
            return NSImage(cgImage: context.makeImage()!, size: fixtureSize)
        }
        func render<V: View>(_ view: V, scheme: ColorScheme) throws -> CGImage {
            let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height).environment(\.colorScheme, scheme))
            renderer.proposedSize = ProposedViewSize(size)
            renderer.scale = 1
            guard let image = renderer.cgImage else { throw Failure(message: "ImageRenderer failed") }
            return image
        }
        func pixels(_ image: CGImage) -> [UInt8] {
            let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                    bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self), count: image.width * image.height * 4))
        }
        func save(_ image: CGImage, _ name: String) throws {
            let url = output.appendingPathComponent(name + ".png")
            guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                throw Failure(message: "Cannot create PNG")
            }
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination) else { throw Failure(message: "Cannot save PNG") }
        }
        func check(_ condition: Bool, _ message: String) {
            print("\(condition ? "PASS" : "FAIL"): \(message)")
            if !condition { failures.append(message) }
        }

        let halfRed = fixture(red: 1, green: 0, blue: 0, alpha: 0.5)
        let blue = fixture(red: 0, green: 0.2, blue: 1, alpha: 1)
        let clear = fixture(red: 0, green: 0, blue: 0, alpha: 0)
        let pattern = fixture(red: 1, green: 0.5, blue: 0, alpha: 0.2, patterned: true)
        let portrait = fixture(red: 0, green: 1, blue: 0, alpha: 0.3, width: 96, height: 192, patterned: true)
        let landscape = fixture(red: 0.2, green: 0.5, blue: 0.8, alpha: 0.7, width: 288, height: 96, patterned: true)
        let pairs = [("same-alpha", halfRed, halfRed), ("different-alpha", halfRed, blue),
                     ("clear-left", clear, blue), ("clear-both", clear, clear),
                     ("patterned", pattern, landscape), ("letterbox", portrait, landscape), ("opaque", blue, blue)]
        for scheme in [ColorScheme.light, .dark] {
          for (name, left, right) in pairs {
            let leftReference = try render(PreviewImageSurface(image: left).frame(width: size.width, height: size.height)
                .background(Color(nsColor: .underPageBackgroundColor)), scheme: scheme)
            let rightReference = try render(PreviewImageSurface(image: right).frame(width: size.width, height: size.height)
                .background(Color(nsColor: .underPageBackgroundColor)), scheme: scheme)
            let leftPixels = pixels(leftReference), rightPixels = pixels(rightReference)
            for split in [0.0, 0.37, 0.5, 1.0] {
                let actual = try render(PreviewComparisonImageLayers(leftImage: left, rightImage: right,
                                                                    size: size, splitPosition: split), scheme: scheme)
                try save(actual, "\(scheme)-\(name)-\(Int(split * 100))")
                let actualPixels = pixels(actual)
                var maxError = 0
                let boundary = Int(size.width * split)
                for y in stride(from: 8, to: 184, by: 7) {
                    for x in stride(from: 8, to: 280, by: 7) where abs(x - boundary) > 2 {
                        let reference = x < boundary ? leftPixels : rightPixels
                        let offset = (y * 288 + x) * 4
                        for channel in 0..<4 {
                            maxError = max(maxError, abs(Int(actualPixels[offset + channel]) - Int(reference[offset + channel])))
                        }
                    }
                }
                check(maxError <= 2, "\(scheme) \(name) split \(split): each side matches its independent image, max channel error \(maxError)")
                if name == "same-alpha", split == 0.5 {
                    let leftOffset = (96 * 288 + 72) * 4, rightOffset = (96 * 288 + 216) * 4
                    let leftRGB = Array(actualPixels[leftOffset..<(leftOffset + 3)])
                    let rightRGB = Array(actualPixels[rightOffset..<(rightOffset + 3)])
                    check(zip(leftRGB, rightRGB).allSatisfy { abs(Int($0) - Int($1)) <= 2 },
                          "\(scheme) identical half-transparent images must look identical: left \(leftRGB), right \(rightRGB)")
                }
            }
          }
          let cgImage = pattern.cgImage(forProposedRect: nil, context: nil, hints: nil)!
          let cgPixels = pixels(try render(PreviewImageSurface(image: cgImage), scheme: scheme))
          let nsPixels = pixels(try render(PreviewImageSurface(image: pattern), scheme: scheme))
          check(zip(cgPixels, nsPixels).allSatisfy { abs(Int($0) - Int($1)) <= 2 },
                "\(scheme) workspace CGImage and comparison NSImage share the same alpha backing")
        }
        guard failures.isEmpty else { throw Failure(message: "\(failures.count) compositing checks failed") }
        print("Preview compositing tests passed")
    }
}
