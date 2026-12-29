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

    /// Keep menu actions and key-down handling on the same guarded paths.
    /// The main window can receive a Return equivalent before SwiftUI has
    /// refreshed the menu's enabled state following a selection change.
    func handleQueueCommand(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let key = event.charactersIgnoringModifiers?.lowercased()
        let isReturn = [36, 76].contains(event.keyCode)
        if modifiers == [.command, .shift], key == "r" || isReturn, canRetryFailed {
            if !event.isARepeat { retryFailed() }
            return true
        }
        guard modifiers == .command else { return false }
        if isReturn, canStart {
            if !event.isARepeat { start() }
        } else if key == "o", !isScanningFiles, !isTaskConfigurationFrozen {
            if !event.isARepeat { chooseFiles() }
        } else if key == ".", isProcessing {
            if !event.isARepeat { cancel() }
        } else {
            return false
        }
        return true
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

/// Observe the changing queue here, including when SwiftUI keeps the App
/// scene alive without rebuilding its command declarations.
struct QueueRunCommands: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button(model.startActionTitle) { model.start() }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!model.canStart)
        Button("仅重试失败项") { model.retryFailed() }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!model.canRetryFailed)
        if model.isProcessing {
            Button(model.isPaused ? "继续任务" : "暂停任务") { model.togglePause() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Button("取消任务") { model.cancel() }
                .keyboardShortcut(".", modifiers: .command)
        } else if model.isGeneratingPreview {
            Button("取消预览") { model.cancelPreview() }
                .keyboardShortcut(".", modifiers: .command)
        } else if model.isInstallingGenerativeModels {
            Button("取消模型安装") { model.cancelGenerativeModelInstall() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(model.isCancellingGenerativeModelInstall)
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
                      event.window === window, window.isKeyWindow, window.attachedSheet == nil,
                      NSApp.modalWindow == nil else { return event }
                if model.handleQueueCommand(event) { return nil }
                guard Self.acceptsSpace(event, in: window), self.fullscreen?.isComparingFullscreen != true,
                      model.canOpenQueueComparison else { return event }
                model.openQueueComparison()
                return nil
            }
        }

        static func acceptsSpace(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard event.keyCode == 49, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty else { return false }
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
