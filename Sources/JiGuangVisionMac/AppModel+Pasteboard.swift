import AppKit
import Foundation
import ImageIO
import JiGuangVisionCore
import UniformTypeIdentifiers
import CryptoKit

extension AppModel {
    /// Handles a paste command while leaving NSTextField/NSTextView's native
    /// text paste untouched. Tests can pass a named NSPasteboard here.
    @discardableResult
    func pasteFromPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        guard !isProcessing, allowTaskConfigurationEditing() else { return true }

        let snapshot = PasteboardSnapshot(reading: pasteboard)
        switch PasteboardIntake.classify(snapshot) {
        case .files(let urls):
            openExternalURLs(urls)
        case .image:
            if let data = snapshot.imageData { pasteImageData(data) }
        case .text:
            alertMessage = "剪贴板内容是文本，无法加入素材队列。"
        case .empty:
            alertMessage = "剪贴板为空。请复制图片或文件后再粘贴。"
        case .unsupported:
            alertMessage = "剪贴板内容不是图片或文件，无法加入素材队列。"
        }
        return true
    }

    private func pasteImageData(_ sourceData: Data) {
        let digest = SHA256.hash(data: sourceData).map { String(format: "%02x", $0) }.joined()
        if let existing = pastedImageFiles[digest], FileManager.default.fileExists(atPath: existing.path) {
            if selectedFiles.contains(existing.standardizedFileURL) {
                alertMessage = "这张图片已在当前队列中，未重复加入。"
            } else {
                openExternalURLs([existing])
            }
            return
        }
        pastedImageFiles[digest] = nil
        do {
            let png = try pngDataPreservingPixels(sourceData)
            let directory = try pasteDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let name = "粘贴-\(formatter.string(from: Date()))-\(digest.prefix(8)).png"
            let url = directory.appendingPathComponent(name)
            try png.write(to: url, options: .atomic)
            pastedImageFiles[digest] = url
            openExternalURLs([url])
        } catch {
            pastedImageFiles[digest] = nil
            alertMessage = "无法保存剪贴板图片：\(error.localizedDescription)"
        }
    }

    private func pasteDirectory() throws -> URL {
        if let smokeRoot = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"], !smokeRoot.isEmpty {
            return URL(fileURLWithPath: smokeRoot, isDirectory: true)
                .appendingPathComponent("Pictures/JiGuang Vision", isDirectory: true)
        }
        guard let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileNoSuchFile)
        }
        return pictures.appendingPathComponent("JiGuang Vision", isDirectory: true)
    }

    private func pngDataPreservingPixels(_ data: Data) throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard let bestIndex = PasteboardIntake.largestImageFrame(data)?.index else {
            throw CocoaError(.fileReadCorruptFile)
        }
        guard let image = CGImageSourceCreateImageAtIndex(source, bestIndex, nil) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let destinationData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(destinationData, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, bestIndex, nil) as? [CFString: Any]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary?)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return destinationData as Data
    }
}
