import CoreGraphics
import Foundation
import ImageIO
import JiGuangVisionCore
import zlib

/// The container rules, on files put together byte by byte. The end-to-end
/// behavior is checked by `scripts/animated-image-test.py`.
extension SelfTest {
    static func runAnimatedImageTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-animated-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try checkAnimationReading(into: &failures)
            try checkAnimationDelays(in: root, into: &failures)
            try checkCoverPicture(into: &failures)
            try checkAnimationSettings(into: &failures)
            try checkAreaDifference(into: &failures)
            try await checkJPEGXL(in: root, into: &failures)
        } catch {
            failures.append("动图自检异常：\(error)")
        }
    }

    private static func checkAnimationReading(into failures: inout [String]) throws {
        let gif = try AnimatedImage.read(gifFile(delays: [7, 0, 250], repeats: 3))
        check(gif?.format == .gif && gif?.delays.map(\.value) == [7, 0, 250] && gif?.plays == 4 && gif?.width == 5 && gif?.height == 3,
              "GIF 读出尺寸、原始延迟，重复 3 次即播放 4 次", into: &failures)
        check(try AnimatedImage.read(gifFile(delays: [7, 7], repeats: nil))?.plays == 1
              && AnimatedImage.read(gifFile(delays: [7, 7], repeats: 0))?.plays == 0,
              "GIF 没有循环字段时播放一次，0 为无限循环", into: &failures)
        check(try AnimatedImage.read(gifFile(delays: [7], repeats: 0)) == nil, "只有一帧的 GIF 按静态图处理", into: &failures)
        let whole = gifFile(delays: [7, 7], repeats: 0)
        check(try AnimatedImage.read(whole.dropLast())?.frameCount == 2 && AnimatedImage.read(whole + Data([0, 0, 9]))?.frameCount == 2,
              "GIF 缺少结尾字节或末尾有多余字节仍可读取", into: &failures)
        check(isTruncated(whole.dropLast(4)), "GIF 在图像数据中截断时报错", into: &failures)

        let apng = pngFile(delays: [(1, 24), (5, 0)], plays: 2)
        let animation = try AnimatedImage.read(apng)
        check(animation?.format == .apng && animation?.plays == 2 && animation?.hasCoverPicture == false
              && animation?.delays == [.init(1, per: 24), .init(5, per: 100)],
              "APNG 读出分数延迟，分母 0 按 100 计", into: &failures)
        check(try AnimatedImage.read(pngFile(delays: [], plays: nil, comment: "acTL fcTL")) == nil,
              "注释里出现动画块名称的静态 PNG 不会误判", into: &failures)
        check(isTruncated(apng.dropLast(20)), "APNG 截断时报错", into: &failures)

        let webp = webpFile(delays: [40, 70_000], plays: 5)
        let read = try AnimatedImage.read(webp)
        check(read?.format == .webp && read?.delays.map(\.value) == [40, 70_000] && read?.plays == 5 && read?.width == 300 && read?.height == 2,
              "WebP 读出三字节延迟、循环次数和画布尺寸", into: &failures)
        check(isTruncated(webp.dropLast(6)), "WebP 截断时报错", into: &failures)
        for file in [whole, apng, webp] {
            let name = file == whole ? "GIF" : file == apng ? "APNG" : "WebP"
            // No prefix may crash the reader or read as a longer animation.
            let counts = (0..<file.count).map { (try? AnimatedImage.read(file.prefix($0)))??.frameCount ?? 0 }
            check(counts.allSatisfy { $0 <= 2 }, "\(name) 在任意位置截断都不会崩溃", into: &failures)
        }
    }

    private static func checkAnimationDelays(in root: URL, into failures: inout [String]) throws {
        let gif = try AnimatedImage.read(gifFile(delays: [0, 1, 2, 65_535], repeats: 0))!
        check(gif.delays(for: .gif) == gif.delays, "格式不变时保留原始延迟数值", into: &failures)
        check(gif.delays(for: .webp).map(\.value) == [100, 100, 20, 655_350] && gif.delays(for: .apng).last == .init(65_535, per: 100),
              "GIF 转其他格式时，0 与 10 毫秒按播放器实际显示的 100 毫秒计，超长延迟不溢出", into: &failures)
        let fast = try AnimatedImage.read(pngFile(delays: [(1, 60), (1, 24)], plays: 0))!
        check(fast.delays(for: .gif).map(\.value) == [2, 4], "转成 GIF 时延迟不低于 20 毫秒，避免被播放器放慢", into: &failures)

        for (name, data, delays) in [
            ("GIF", gifFile(delays: [9, 9], repeats: 0), [AnimatedImage.Delay(300, per: 100), .init(4, per: 100)]),
            ("APNG", pngFile(delays: [(9, 9), (9, 9)], plays: 0), [.init(1, per: 60), .init(1001, per: 24_000)]),
            ("WebP", webpFile(delays: [9, 9], plays: 0), [.init(70_001, per: 1000), .init(33, per: 1000)]),
        ] {
            let url = root.appendingPathComponent("delays-\(name)")
            try data.write(to: url)
            try AnimatedImage.store(delays, plays: 100_000, in: url, clearsFrames: true)
            let written = try Data(contentsOf: url)
            check(try AnimatedImage.read(written)?.delays == delays && written.count == data.count, "\(name) 写回准确延迟，文件其余部分不移位", into: &failures)
            if name == "APNG" { check(try chunksHaveValidChecksums(written) && AnimatedImage.read(written)?.plays == 100_000, "APNG 写回延迟和超过 65535 的播放次数，校验码正确", into: &failures) }
            if name == "GIF" { check(written[41] == 2 << 2 | 1, "GIF 透明帧写成“显示后清除”，保留透明标志", into: &failures) }
        }
    }

    private static func checkCoverPicture(into failures: inout [String]) throws {
        let file = pngFile(delays: [(1, 10), (1, 10)], plays: 0, cover: true)
        let stripped = try AnimatedImage.withoutCoverPicture(file)
        let animation = try AnimatedImage.read(stripped)
        check(try AnimatedImage.read(file)?.hasCoverPicture == true && animation?.hasCoverPicture == false && animation?.frameCount == 2
              && chunksHaveValidChecksums(stripped),
              "带封面图的 APNG 去掉封面后仍是两帧，校验码正确", into: &failures)
        check(stripped.range(of: Data("first".utf8)) != nil && stripped.range(of: Data("cover".utf8)) == nil,
              "第一帧的数据取代封面图的数据", into: &failures)
        var refused = false
        do { _ = try AnimatedImage.withoutCoverPicture(pngFile(delays: [(1, 10), (1, 10)], plays: 0, cover: true, firstFrameWidth: 4)) } catch is ProcessorError { refused = true }
        check(refused, "封面图后第一帧不是整幅画面时明确报错", into: &failures)
    }

    private static func checkAnimationSettings(into failures: inout [String]) throws {
        let options = ProcessingOptions(animatedImageFormat: .webp)
        check(try JSONDecoder().decode(ProcessingOptions.self, from: JSONEncoder().encode(options)) == options
              && JSONDecoder().decode(ProcessingOptions.self, from: Data("{}".utf8)).animatedImageFormat == nil
              && JSONDecoder().decode(ProcessingOptions.self, from: Data("{\"animatedImageFormat\":\"future\"}".utf8)).animatedImageFormat == nil,
              "动图格式可持久化，旧设置和未知格式回到“与原图相同”", into: &failures)
        let input = URL(fileURLWithPath: "/tmp/a.gif")
        let selection = ImageProtectionSelection(input: input, sourceSHA256: String(repeating: "0", count: 64), rectangles: [ImageProtectionRectangle(x: 0, y: 0, width: 0.5, height: 0.5)])
        check(ProcessingOptions(imageAIStrength: 0.4).animatedImageIssue(for: input) == nil
              && [ProcessingOptions(imageEngine: .generative), ProcessingOptions(imageOutputSizing: .longEdge(100)),
                  ProcessingOptions(protectImageText: true), ProcessingOptions(imageProtectionSelections: [selection])]
                .allSatisfy { $0.animatedImageIssue(for: input)?.contains("动图") == true }
              && ProcessingOptions(imageProtectionSelections: [selection]).animatedImageIssue(for: URL(fileURLWithPath: "/tmp/b.gif")) == nil,
              "动图不支持的设置会说明原因，别的图片的保护框不影响它", into: &failures)
        check(ProcessingOptions(imageOutputFormat: .jpegXL).validationIssue(for: .imageUpscale, availableImageFormats: [.png])?.contains("macOS 14") == true,
              "系统读不了 JPEG XL 时拒绝该输出格式", into: &failures)
    }

    private static func checkAreaDifference(into failures: inout [String]) throws {
        func picture(_ draw: (CGContext) -> Void) -> CGImage {
            let context = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 512, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
            draw(context)
            return context.makeImage()!
        }
        let clear = picture { _ in }
        let trail = picture { $0.setFillColor(CGColor(srgbRed: 1, green: 0.5, blue: 0, alpha: 1)); $0.fill(CGRect(x: 32, y: 32, width: 16, height: 16)) }
        check(try MediaProcessor.largestAreaDifference(clear, clear, skipsHalfTransparent: false) == 0
              && MediaProcessor.largestAreaDifference(clear, trail, skipsHalfTransparent: true) > 100,
              "成品里残留的上一帧小块会被自检发现", into: &failures)
        func veil(_ red: Double) -> CGImage { picture { $0.setFillColor(CGColor(srgbRed: red, green: 0, blue: 0, alpha: 0.5)); $0.fill(CGRect(x: 0, y: 0, width: 128, height: 128)) } }
        check(try MediaProcessor.largestAreaDifference(veil(0), veil(1), skipsHalfTransparent: false) > 25
              && MediaProcessor.largestAreaDifference(veil(0), veil(1), skipsHalfTransparent: true) == 0,
              "半透明画面的颜色也参与自检，只有存不下半透明的 GIF 例外", into: &failures)
    }

    private static func checkJPEGXL(in root: URL, into failures: inout [String]) async throws {
        guard ImageOutputFormat.jpegXL.isAvailable, let ffmpeg = ToolLocator.discover().ffmpeg else {
            print("跳过：JPEG XL 需要 macOS 14 和 FFmpeg")
            return
        }
        // FFmpeg would take this folder name for a frame number.
        let folder = root.appendingPathComponent("100%03d", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for transparent in [false, true] {
            let png = folder.appendingPathComponent("\(transparent).png")
            try writeOutputFormatFixture(to: png, transparent: transparent)
            for quality in ImageOutputQuality.allCases {
                let encoded = try await MediaProcessor().encodeImageOutput(
                    png, in: folder, options: ProcessingOptions(imageOutputFormat: .jpegXL, imageOutputQuality: quality),
                    expectedWidth: 64, expectedHeight: 48, input: png, ffmpeg: ffmpeg, progress: { _ in }
                )
                check(encoded.url.pathExtension == "jxl" && encoded.sourceHasTransparentPixels == transparent
                      && !ImageQualityAuditor.hasNonSRGBColorProfile(at: encoded.url),
                      "JPEG XL / \(quality.rawValue) / \(transparent ? "透明" : "不透明") 通过完整解码、尺寸与透明度验收", into: &failures)
            }
        }
    }

    // MARK: - Files

    private static func isTruncated(_ data: Data) -> Bool {
        do { _ = try AnimatedImage.read(Data(data)); return false } catch { return error is AnimatedImage.Truncated }
    }

    private static func little(_ value: Int, _ count: Int) -> Data { Data((0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    private static func big(_ value: Int, _ count: Int) -> Data { Data(little(value, count).reversed()) }

    private static func gifFile(delays: [Int], repeats: Int?) -> Data {
        var data = Data("GIF89a".utf8) + little(5, 2) + little(3, 2) + Data([0x80, 0, 0]) + Data(repeating: 0, count: 6)
        if let repeats { data += Data([0x21, 0xFF, 11]) + Data("NETSCAPE2.0".utf8) + Data([3, 1]) + little(repeats, 2) + Data([0]) }
        for delay in delays {
            data += Data([0x21, 0xF9, 4, 1]) + little(delay, 2) + Data([0, 0])
            data += Data([0x2C, 0, 0, 0, 0]) + little(5, 2) + little(3, 2) + Data([0, 2, 2, 0x84, 0x51, 0])
        }
        return data + Data([0x3B])
    }

    private static func chunk(_ kind: String, _ body: Data) -> Data {
        let named = Data(kind.utf8) + body
        let sum = named.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt($0.count)) }
        return big(body.count, 4) + named + big(Int(sum), 4)
    }

    private static func pngFile(delays: [(Int, Int)], plays: Int?, cover: Bool = false, comment: String? = nil, firstFrameWidth: Int = 5) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + chunk("IHDR", big(5, 4) + big(3, 4) + Data([8, 2, 0, 0, 0]))
        if let comment { data += chunk("tEXt", Data("Comment\0\(comment)".utf8)) }
        if let plays { data += chunk("acTL", big(delays.count, 4) + big(plays, 4)) }
        if cover || delays.isEmpty { data += chunk("IDAT", Data("cover".utf8)) }
        var sequence = 0
        for (index, delay) in delays.enumerated() {
            let area = big(index == 0 ? firstFrameWidth : 5, 4) + big(3, 4) + Data(repeating: 0, count: 8)
            data += chunk("fcTL", big(sequence, 4) + area + big(delay.0, 2) + big(delay.1, 2) + Data([0, 0]))
            sequence += 1
            let picture = Data((index == 0 ? "first" : "later").utf8)
            if index == 0, !cover { data += chunk("IDAT", picture) } else { data += chunk("fdAT", big(sequence, 4) + picture); sequence += 1 }
        }
        return data + chunk("IEND", Data())
    }

    private static func chunksHaveValidChecksums(_ data: Data) -> Bool {
        let bytes = [UInt8](data)
        var at = 8
        while at + 12 <= bytes.count {
            let size = bytes[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard at + 12 + size <= bytes.count,
                  chunk(String(decoding: bytes[(at + 4)..<(at + 8)], as: UTF8.self), Data(bytes[(at + 8)..<(at + 8 + size)])) == Data(bytes[at..<(at + 12 + size)]) else { return false }
            at += 12 + size
        }
        return at == bytes.count
    }

    private static func webpFile(delays: [Int], plays: Int) -> Data {
        func part(_ kind: String, _ body: Data) -> Data { Data(kind.utf8) + little(body.count, 4) + body + Data(repeating: 0, count: body.count % 2) }
        var body = part("VP8X", Data([2, 0, 0, 0]) + little(299, 3) + little(1, 3)) + part("ANIM", little(0, 4) + little(plays, 2))
        for delay in delays { body += part("ANMF", Data(repeating: 0, count: 6) + little(299, 3) + little(1, 3) + little(delay, 3) + Data([0, 1, 2, 3])) }
        return Data("RIFF".utf8) + little(body.count + 4, 4) + Data("WEBP".utf8) + body
    }
}
