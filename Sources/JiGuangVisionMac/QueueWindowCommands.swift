import AppKit
import SwiftUI

extension AppModel {
    // AppKit may route a key equivalent straight to the application menu,
    // bypassing the local monitor. Do not commit a half-edited value or
    // start work behind another window or a sheet.
    func performQueueMenuCommand(_ action: () -> Void) {
        // SwiftUI can dispatch the menu action on the next run-loop turn,
        // when NSApp.currentEvent is already nil or unrelated to the key.
        guard let window = queueStatusItem.mainWindow, window.isKeyWindow,
              window.attachedSheet == nil, NSApp.modalWindow == nil,
              !QueueWindowCommands.Bridge.isEditingText(in: window) else { return }
        action()
    }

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
        guard let window = event.window, window === queueStatusItem.mainWindow,
              window.isKeyWindow, window.attachedSheet == nil, NSApp.modalWindow == nil,
              !QueueWindowCommands.Bridge.isEditingText(in: window) else { return false }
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
        Button(model.startActionTitle) { model.performQueueMenuCommand(model.start) }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!model.canStart)
        Button("仅重试失败项") { model.performQueueMenuCommand(model.retryFailed) }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!model.canRetryFailed)
        if model.isProcessing {
            Button(model.isPaused ? "继续任务" : "暂停任务") { model.performQueueMenuCommand(model.togglePause) }
                .keyboardShortcut("p", modifiers: [.command, .option])
                .disabled(model.isFinishingQueue)
            Button("取消任务") { model.performQueueMenuCommand(model.cancel) }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(model.isFinishingQueue)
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
        private weak var attachedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard let window else { return }
            attachedWindow = window
            model?.queueStatusItem.mainWindow = window
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, let model = self.model,
                      event.window === window, window.isKeyWindow, window.attachedSheet == nil,
                      NSApp.modalWindow == nil else { return event }
                guard self.fullscreen?.isComparingFullscreen != true else { return event }
                if model.handleQueueCommand(event) { return nil }
                guard Self.acceptsSpace(event, in: window),
                      model.canOpenQueueComparison else { return event }
                model.openQueueComparison()
                return nil
            }
        }

        static func isEditingText(in window: NSWindow) -> Bool {
            let focus = window.firstResponder
            if let table = focus as? NSTableView { return table.editedRow != -1 }
            return focus is NSText || focus is NSTextInputClient
        }

        static func acceptsSpace(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard event.keyCode == 49, !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option, .shift, .function]).isEmpty,
                  !isEditingText(in: window) else { return false }
            let focus = window.firstResponder
            return focus is NSTableView || !(focus is NSControl)
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            if model?.queueStatusItem.mainWindow === attachedWindow { model?.queueStatusItem.mainWindow = nil }
            attachedWindow = nil
        }
    }
}
