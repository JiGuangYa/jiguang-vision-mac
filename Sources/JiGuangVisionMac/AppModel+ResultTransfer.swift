import AppKit
import Foundation

extension AppModel {
    /// The file addressed by the standard Copy action in the currently visible
    /// results surface. A stale selection from another task mode is ignored.
    var copyableSelectionURL: URL? {
        if mode.expectsImages && showsImageResults {
            return selectedImageResult?.output
        }
        guard let selectedCompletedOutput, completedOutputs.contains(selectedCompletedOutput) else { return nil }
        return selectedCompletedOutput
    }

    func copyFiles(_ urls: [URL]) {
        let missing = urls.filter { !FileManager.default.fileExists(atPath: $0.path) }
        guard missing.isEmpty else {
            alertMessage = "文件已被移走或删除，无法拷贝：\(missing.map(\.lastPathComponent).joined(separator: "、"))"
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls.map { $0 as NSURL })
        announceTransfer(urls.count == 1 ? "已拷贝文件 URL：\(urls[0].lastPathComponent)" : "已拷贝 \(urls.count) 个文件 URL")
    }

    func copyCurrentSelection() {
        guard let output = copyableSelectionURL else { return }
        copyFiles([output])
    }

    func itemProvider(for url: URL) -> NSItemProvider {
        guard FileManager.default.fileExists(atPath: url.path) else {
            alertMessage = "文件已被移走或删除：\(url.lastPathComponent)"
            return NSItemProvider()
        }
        return NSItemProvider(object: url as NSURL)
    }

    private func announceTransfer(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                              userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
