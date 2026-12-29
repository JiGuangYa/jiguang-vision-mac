import AppKit
import SwiftUI

extension AppModel {
    private var comparisonCandidate: ImageResult? {
        if let browsingURL { return imageResults.last { $0.input == browsingURL } }
        return imageResults.first { $0.id == selectedImageResultID } ?? imageResults.last
    }

    var canOpenQueueComparison: Bool {
        mode.expectsImages && !isProcessing && !isGeneratingPreview && !isScanningFiles
            && !isEditingImageProtection && !hasPreviewComparison && selectedImageResult == nil
            && !showsProcessingHistory && !isInstallingGenerativeModels && !isWaitingForTermination
            && (comparisonCandidate != nil || canGeneratePreview)
    }

    func openQueueComparison() {
        guard canOpenQueueComparison else { return }
        if let result = comparisonCandidate {
            showsImageResults = true
            selectImageResult(result.id)
        } else {
            generatePreview()
        }
    }
}

/// An unmodified Space belongs to the main canvas or queue only. A global
/// SwiftUI keyboardShortcut would steal it from text editors and comparisons.
struct QueueWindowCommands: NSViewRepresentable {
    let model: AppModel
    let fullscreen: ComparisonFullscreenController
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> Bridge {
        let view = Bridge()
        view.model = model
        view.fullscreen = fullscreen
        let reopen = openWindow
        model.queueStatusItem.reopen = { reopen(id: "main") }
        return view
    }

    func updateNSView(_ view: Bridge, context: Context) {}
    static func dismantleNSView(_ view: Bridge, coordinator: ()) { view.detach() }

    final class Bridge: NSView {
        weak var model: AppModel?
        weak var fullscreen: ComparisonFullscreenController?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            model?.queueStatusItem.mainWindow = window
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, let model = self.model,
                      Self.acceptsSpace(event, in: window), self.fullscreen?.isComparingFullscreen != true,
                      model.canOpenQueueComparison else { return event }
                model.openQueueComparison()
                return nil
            }
        }

        static func acceptsSpace(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard event.keyCode == 49, !event.isARepeat, event.window === window, window.isKeyWindow,
                  event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty,
                  window.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
            let focus = window.firstResponder
            if let table = focus as? NSTableView { return table.editedRow == -1 }
            return !(focus is NSControl || focus is NSText || focus is NSTextInputClient)
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
