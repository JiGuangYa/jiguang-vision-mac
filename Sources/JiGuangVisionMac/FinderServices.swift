import AppKit
import JiGuangVisionCore

/// Services invokes this provider without activating a document-open event.
/// The delegate queues requests until SwiftUI has connected its AppModel.
final class JiGuangServiceProvider: NSObject {
    private let receive: ([URL]) -> Void

    init(receive: @escaping ([URL]) -> Void) { self.receive = receive }

    @objc func processService(
        _ pasteboard: NSPasteboard,
        userData: String,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [NSURL] ?? []
        let urls = PasteboardIntake.fileURLsOnly(objects.map { $0 as URL })
        guard !urls.isEmpty else {
            error.pointee = "没有收到可处理的文件" as NSString
            return
        }
        receive(urls)
    }
}
