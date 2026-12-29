import Foundation
import ImageIO
import UniformTypeIdentifiers

private actor RequestGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

@main
struct WorkspaceMediaTests {
    /// Bar i of picture n is white when bit i of n is set. The only key frame
    /// is the first one, and in the second file the pictures start 0.7 s after
    /// the sound.
    static func checkMoments(root: URL, loader: WorkspaceMediaLoader, extensions: [String]) async throws {
        for fileExtension in extensions {
            for late in [false, true] {
                let video = root.appendingPathComponent("moments-\(late).\(fileExtension)")
                let ffmpeg = Process()
                ffmpeg.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                ffmpeg.arguments = ["ffmpeg", "-v", "error"] + (late ? ["-itsoffset", "0.7"] : [])
                    + ["-f", "lavfi", "-i", "color=black:s=96x64:r=24:d=2,format=gray,geq=lum='if(mod(floor(N/pow(2,floor(X/16))),2),255,0)',format=yuv420p"]
                    + ["-f", "lavfi", "-i", "sine=d=3", "-map", "0", "-map", "1", "-c:v", "libx264", "-g", "500", "-crf", "5", "-c:a", "aac", video.path]
                try ffmpeg.run(); ffmpeg.waitUntilExit()
                precondition(ffmpeg.terminationStatus == 0)
                let first = try await loader.load(video)
                precondition(abs(first.firstPicture - (late ? 0.7 : 0)) < 0.06, "\(video.lastPathComponent)：首帧时刻 \(first.firstPicture)")
                precondition(abs((first.duration ?? 0) - (fileExtension == "mkv" ? (late ? 2.3 : 3) : 2)) < 0.12, "\(video.lastPathComponent)：时长 \(first.duration ?? -1)")
                precondition(number(of: first.image) == 0, "\(video.lastPathComponent)：预览应是第一帧，实际第 \(number(of: first.image)) 帧")
                for wanted in [1, 13, 30, 46] {
                    // A moment inside the picture's time on screen.
                    let moment = try await loader.still(video, of: first, at: (Double(wanted) + (fileExtension == "mkv" ? -0.4 : 0.4)) / 24)
                    let shown = number(of: moment.image)
                    precondition(shown == wanted, "\(video.lastPathComponent)：应显示第 \(wanted) 帧，实际第 \(shown) 帧")
                    precondition(abs(moment.time - Double(wanted) / 24) < 0.002, "\(video.lastPathComponent)：第 \(wanted) 帧的时刻是 \(moment.time)")
                }
            }
        }
    }

    static func number(of image: CGImage) -> Int {
        var pixels = [UInt8](repeating: 0, count: 6 * 4)
        let context = CGContext(data: &pixels, width: 6, height: 1, bitsPerComponent: 8, bytesPerRow: 24,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: 6, height: 1))
        return (0..<6).reduce(0) { $0 + (pixels[$1 * 4] > 127 ? 1 << $1 : 0) }
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-media-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func fixture(_ name: String, width: Int, height: Int, orientation: Int = 1, red: CGFloat = 0.2) throws -> URL {
            let url = root.appendingPathComponent(name)
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(red: red, green: 0.4, blue: 0.7, alpha: 0.5))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(destination, context.makeImage()!, [kCGImagePropertyOrientation: orientation] as CFDictionary)
            precondition(CGImageDestinationFinalize(destination))
            return url
        }
        let loader = WorkspaceMediaLoader()
        let large = try fixture("large.tiff", width: 4200, height: 2400)
        let decoded = try await loader.load(large)
        precondition(max(decoded.image.width, decoded.image.height) <= 2048)
        precondition(decoded.pixelWidth == 4200 && decoded.pixelHeight == 2400 && decoded.hasAlpha)
        let thumbnail = try await loader.load(large, maximumPixel: 256)
        precondition(max(thumbnail.image.width, thumbnail.image.height) <= 256)
        precondition(loader.cachedMedia(for: large)?.image === decoded.image)
        precondition(loader.cachedMedia(for: large, maximumPixel: 256)?.image === thumbnail.image)
        precondition(loader.cachedMedia(for: large, maximumPixel: 512) == nil)
        let rotated = try fixture("rotated.tiff", width: 120, height: 80, orientation: 6)
        let rotation = try await loader.load(rotated)
        precondition(rotation.pixelWidth == 80 && rotation.pixelHeight == 120)
        precondition(rotation.image.width < rotation.image.height)
        let broken = root.appendingPathComponent("broken.png")
        try Data("broken".utf8).write(to: broken)
        do { _ = try await loader.load(broken); fatalError("Corrupt file accepted") } catch { }
        let repaired = try fixture("repair.tiff", width: 64, height: 48)
        try FileManager.default.removeItem(at: broken)
        try FileManager.default.copyItem(at: repaired, to: broken)
        let retry = try await loader.load(broken, retry: true)
        precondition(retry.pixelWidth == 64)

        // Queue URLs are retained by SwiftUI. Their resource-value cache is
        // not authoritative after an editor or sync client changes the file.
        let mutable = try fixture("mutable.tiff", width: 160, height: 120)
        let initial = try await loader.load(mutable)
        precondition(initial.pixelWidth == 160)
        let changed = try fixture("changed.tiff", width: 320, height: 120)
        try Data(contentsOf: changed).write(to: mutable)
        let refreshed = try await loader.load(mutable)
        precondition(refreshed.pixelWidth == 320, "A retained URL must see an in-place source edit")
        let updatedThumbnail = try await loader.load(mutable, maximumPixel: 256)
        precondition(updatedThumbnail.pixelWidth == 320 && updatedThumbnail.image.width == 256)

        // Equal byte counts and preserved modification dates are common for
        // metadata edits and atomic sync replacements. They are not identity.
        let attributes = try FileManager.default.attributesOfItem(atPath: mutable.path)
        let timestamp = attributes[.modificationDate] as! Date
        let replacement = try fixture("replacement.tiff", width: 120, height: 320)
        let replacementAttributes = try FileManager.default.attributesOfItem(atPath: replacement.path)
        precondition(replacementAttributes[.size] as! Int == attributes[.size] as! Int)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: replacement.path)
        _ = try FileManager.default.replaceItemAt(mutable, withItemAt: replacement, options: .usingNewMetadataOnly)
        precondition(loader.cachedMedia(for: mutable) == nil)
        precondition(loader.cachedMedia(for: mutable, maximumPixel: 256) == nil)
        let replaced = try await loader.load(mutable)
        precondition(replaced.pixelWidth == 120 && replaced.pixelHeight == 320, "Atomic replacement must invalidate both preview sizes")
        let replacementThumbnail = try await loader.load(mutable, maximumPixel: 256)
        precondition(replacementThumbnail.pixelWidth == 120 && replacementThumbnail.image.height == 256)
        try Data(contentsOf: changed).write(to: mutable)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: mutable.path)
        let preservedDateEdit = try await loader.load(mutable)
        precondition(preservedDateEdit.pixelWidth == 320, "Same-size in-place edits with a restored modification date must not return old pixels")
        let changedPixels = try fixture("changed-pixels.tiff", width: 320, height: 120, red: 0.9)
        let inode = try FileManager.default.attributesOfItem(atPath: mutable.path)[.systemFileNumber] as! NSNumber
        try Data(contentsOf: changedPixels).write(to: mutable)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: mutable.path)
        let editedAttributes = try FileManager.default.attributesOfItem(atPath: mutable.path)
        precondition(editedAttributes[.systemFileNumber] as! NSNumber == inode, "Fixture must be a genuine in-place edit")
        precondition(editedAttributes[.size] as! Int == attributes[.size] as! Int)
        let refreshedPixels = try await loader.load(mutable)
        precondition(refreshedPixels.pixelWidth == preservedDateEdit.pixelWidth)
        precondition(refreshedPixels.image.dataProvider!.data! as Data != preservedDateEdit.image.dataProvider!.data! as Data,
                     "Same-size edits must update actual pixels, not only metadata")
        for _ in 0..<100 where loader.diagnostics.activeDecodes > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        let decodeCount = loader.diagnostics.completedDecodes
        _ = try await loader.load(mutable)
        precondition(loader.diagnostics.completedDecodes == decodeCount, "Unchanged sources should still use the cache")
        try FileManager.default.removeItem(at: mutable)
        do { _ = try await loader.load(mutable); fatalError("A missing source returned cached pixels") } catch { }
        let cancellation = Task { try await loader.load(large, retry: true) }
        cancellation.cancel()
        do { _ = try await cancellation.value; fatalError("Cancelled load returned image") } catch is CancellationError { }
        // Several full-size decoded images must evict older entries, not grow without a bound.
        for index in 0..<10 {
            let copy = root.appendingPathComponent("copy-\(index).tiff")
            try FileManager.default.copyItem(at: large, to: copy)
            _ = try await loader.load(copy)
            precondition(loader.cachedByteCount <= 96 * 1024 * 1024)
        }
        let video = root.appendingPathComponent("video.mp4")
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        ffmpeg.arguments = ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=128x72:d=0.2", "-c:v", "libx264", "-pix_fmt", "yuv420p", video.path]
        try ffmpeg.run(); ffmpeg.waitUntilExit()
        precondition(ffmpeg.terminationStatus == 0)
        let frame = try await loader.load(video)
        precondition(frame.isVideo && frame.pixelWidth == 128 && frame.pixelHeight == 72)
        try await checkMoments(root: root, loader: loader, extensions: ["mp4"])
        // Matroska needs the FFmpeg fallback; the real picture size is kept.
        let matroska = root.appendingPathComponent("video.mkv")
        let muxer = Process(); muxer.executableURL = ffmpeg.executableURL
        muxer.arguments = ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=c=blue:s=640x360:d=0.2", "-c:v", "libx264", "-pix_fmt", "yuv420p", matroska.path]
        try muxer.run(); muxer.waitUntilExit()
        do { _ = try await loader.load(matroska); fatalError("Matroska opened without FFmpeg") } catch { }
        WorkspaceMediaLoader.locateFFmpeg = {
            ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].map { URL(fileURLWithPath: $0) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        let matroskaFrame = try await loader.load(matroska, maximumPixel: 256, retry: true)
        precondition(matroskaFrame.isVideo && matroskaFrame.pixelWidth == 640 && matroskaFrame.pixelHeight == 360)
        precondition(matroskaFrame.image.width == 256)
        try await checkMoments(root: root, loader: loader, extensions: ["mkv", "ts"])
        let changedVideo = root.appendingPathComponent("changed-video.mp4")
        let encoder = Process(); encoder.executableURL = ffmpeg.executableURL
        encoder.arguments = ["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=c=red:s=96x128:d=0.2", "-c:v", "libx264", "-pix_fmt", "yuv420p", changedVideo.path]
        try encoder.run(); encoder.waitUntilExit(); precondition(encoder.terminationStatus == 0)
        try Data(contentsOf: changedVideo).write(to: video)
        let refreshedVideo = try await loader.load(video)
        precondition(refreshedVideo.pixelWidth == 96 && refreshedVideo.pixelHeight == 128, "Retained video URLs must also see current frames")

        // Cancel while a real ImageIO decode holds a worker, not only before
        // entering load(). The result and cache must both reject those pixels.
        let activeLoader = WorkspaceMediaLoader()
        let activeRequest = Task { try await activeLoader.load(large) }
        for _ in 0..<2_000 where activeLoader.diagnostics.activeDecodes == 0 && activeLoader.diagnostics.completedDecodes == 0 {
            try await Task.sleep(nanoseconds: 100_000)
        }
        precondition(activeLoader.diagnostics.activeDecodes == 1, "Fixture must exercise an in-flight decode")
        activeRequest.cancel()
        do { _ = try await activeRequest.value; fatalError("Active cancelled decode returned pixels") } catch is CancellationError { }
        precondition(activeLoader.cachedByteCount == 0)

        // Change only test-file metadata while ImageIO is decoding. This is
        // race-safe for the fixture bytes and must reject a changed generation.
        let mutatingLoader = WorkspaceMediaLoader()
        let mutatingRequest = Task { try await mutatingLoader.load(large) }
        for _ in 0..<2_000 where mutatingLoader.diagnostics.activeDecodes == 0 && mutatingLoader.diagnostics.completedDecodes == 0 {
            try await Task.sleep(nanoseconds: 100_000)
        }
        precondition(mutatingLoader.diagnostics.activeDecodes == 1)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000)], ofItemAtPath: large.path)
        do { _ = try await mutatingRequest.value; fatalError("Changing source was published") }
        catch WorkspaceMediaError.sourceChanged { }
        precondition(mutatingLoader.cachedByteCount == 0, "A changing source must not enter the cache")

        // Mixed, cache-bypassing requests exercise physical worker bounds and cancellation.
        let gate = RequestGate()
        let requests = (0..<48).map { index in
            Task {
                await gate.wait()
                return try await loader.load(index.isMultiple(of: 3) ? video : large, retry: true)
            }
        }
        for index in requests.indices where index.isMultiple(of: 2) { requests[index].cancel() }
        await gate.open()
        var cancelled = 0
        for request in requests {
            do { _ = try await request.value }
            catch is CancellationError { cancelled += 1 }
        }
        precondition(cancelled == 24, "Cancelled requests must not publish media")
        // Continuation resumption can precede the worker's final bookkeeping by one turn.
        for _ in 0..<100 where loader.diagnostics.activeDecodes > 0 { try await Task.sleep(nanoseconds: 1_000_000) }
        precondition(loader.diagnostics.activeDecodes == 0)
        let workerLimit = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        precondition(loader.diagnostics.peakDecodes == workerLimit)
        precondition(loader.cachedByteCount <= 96 * 1024 * 1024)

        // Simulate only the service's response; never induce pressure in the user's system.
        loader.setCacheConstrained(true)
        precondition(loader.cachedMedia(for: large) == nil)
        precondition(loader.cachedByteCount == 0)
        _ = try await loader.load(large)
        precondition(loader.cachedByteCount == 0, "A constrained cache must not refill")
        loader.setCacheConstrained(false)
        _ = try await loader.load(large)
        precondition(loader.cachedByteCount > 0)
        print("Workspace media tests passed: downsampling, alpha, EXIF, corrupt/retry, source edits and replacement at both sizes, pixel identity, unchanged cache hit, deleted source, video replacement, active cancellation and source mutation, 48 mixed requests, 24 pre-cancellations, peak workers \(loader.diagnostics.peakDecodes), cache pressure/recovery.")
    }
}
