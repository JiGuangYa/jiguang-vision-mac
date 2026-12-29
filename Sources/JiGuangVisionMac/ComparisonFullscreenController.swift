import AppKit
import SwiftUI
import JiGuangVisionCore

/// Survives ResultComparisonView's result-id replacement. Keeping frequent
/// pan updates here avoids invalidating the entire workspace.
@MainActor
final class ComparisonReviewSession: ObservableObject {
    @Published var state = ComparisonReviewState()
    var refocus = false
}

/// Interposes fullscreen presentation and windowShouldClose while still
/// forwarding window delegate messages to SwiftUI's original delegate.
@MainActor
final class ComparisonFullscreenController: NSObject, ObservableObject, NSWindowDelegate {
    @Published private(set) var isComparingFullscreen = false
    @Published private(set) var isTransitioning = false
    let review = ComparisonReviewSession()
    weak var window: NSWindow?
    // NSObject forwarding is nonisolated; AppKit invokes it on the main
    // thread. The forwarding override asserts that before reading this slot.
    nonisolated(unsafe) private var originalDelegate: (any NSWindowDelegate)?
    private var keyMonitor: Any?
    private var enteredFullscreen = false
    var hasComparison: () -> Bool = { false }
    /// True while quitting would show a prompt or wait for cleanup.
    var requiresTerminationReview: () -> Bool = { false }

    func attach(to window: NSWindow?) {
        guard self.window !== window else { return }
        detach()
        guard let window else { return }
        self.window = window
        originalDelegate = window.delegate
        window.delegate = self
        for (name, selector) in [
            (NSWindow.didResignKeyNotification, #selector(releaseKeys)),
            (NSWindow.willEnterFullScreenNotification, #selector(willEnter)),
            (NSWindow.didEnterFullScreenNotification, #selector(didEnter)),
            (NSWindow.willExitFullScreenNotification, #selector(willExit)),
            (NSWindow.didExitFullScreenNotification, #selector(didExit)),
        ] {
            NotificationCenter.default.addObserver(self, selector: selector, name: name, object: window)
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            // The old key view can be gone before its successor is mounted
            // when navigating while holding Space. The window owns key-up.
            if event.type == .keyUp, event.keyCode == 49, self.review.state.holdingOriginal {
                self.review.state.releaseKeys()
                return nil
            }
            guard self.isComparingFullscreen, event.type == .keyDown, window.isKeyWindow,
                  window.attachedSheet == nil, !(window.firstResponder is NSTextView),
                  event.keyCode == 53,
                  event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return event }
            self.toggle()
            return nil
        }
    }

    func detach() {
        releaseKeys()
        NotificationCenter.default.removeObserver(self)
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let window, window.delegate === self { window.delegate = originalDelegate }
        originalDelegate = nil
        window = nil
        isComparingFullscreen = false
        isTransitioning = false
        enteredFullscreen = false
    }

    func toggle() {
        guard let window, !isTransitioning else { return }
        if isComparingFullscreen {
            releaseKeys()
            if enteredFullscreen, window.styleMask.contains(.fullScreen) {
                isTransitioning = true
                window.toggleFullScreen(nil)
            } else {
                isComparingFullscreen = false
            }
        } else {
            guard hasComparison() else { return }
            isComparingFullscreen = true
            enteredFullscreen = !window.styleMask.contains(.fullScreen)
            if enteredFullscreen {
                isTransitioning = true
                // Let SwiftUI collapse the inspector before AppKit captures
                // the layout used for its native fullscreen transition.
                DispatchQueue.main.async { [weak self, weak window] in
                    guard let self, self.isComparingFullscreen else { return }
                    window?.toggleFullScreen(nil)
                }
            }
        }
    }

    @objc private func releaseKeys() {
        if review.state.holdingOriginal { review.state.releaseKeys() }
        review.refocus = false
    }
    @objc private func willEnter(_ notification: Notification) {
        isTransitioning = true
        if hasComparison() { isComparingFullscreen = true; enteredFullscreen = true }
    }
    @objc private func didEnter(_ notification: Notification) {
        isTransitioning = false
        if isComparingFullscreen && !hasComparison() { toggle() }
    }
    @objc private func willExit(_ notification: Notification) { releaseKeys(); isTransitioning = true }
    @objc private func didExit(_ notification: Notification) {
        isTransitioning = false
        isComparingFullscreen = false
        enteredFullscreen = false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if originalDelegate?.windowShouldClose?(sender) == false { return false }
        guard requiresTerminationReview() else { return true }
        // Closing the only Window quits the app before the quit prompts can run.
        DispatchQueue.main.async { NSApp.terminate(nil) }
        return false
    }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        let options = originalDelegate?.window?(window, willUseFullScreenPresentationOptions: proposedOptions) ?? proposedOptions
        return options.union(.autoHideToolbar)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        releaseKeys()
        isTransitioning = false
        isComparingFullscreen = false
        enteredFullscreen = false
        originalDelegate?.windowDidFailToEnterFullScreen?(window)
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        isTransitioning = false
        originalDelegate?.windowDidFailToExitFullScreen?(window)
    }

    override func responds(to selector: Selector!) -> Bool {
        if super.responds(to: selector) { return true }
        return MainActor.assumeIsolated { originalDelegate?.responds(to: selector) ?? false }
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        MainActor.assumeIsolated { }
        return originalDelegate
    }
}

struct ComparisonFullscreenWindowReader: NSViewRepresentable {
    let controller: ComparisonFullscreenController
    func makeNSView(context: Context) -> WindowView { WindowView(controller: controller) }
    func updateNSView(_ view: WindowView, context: Context) { }
    static func dismantleNSView(_ view: WindowView, coordinator: ()) { view.controller.detach() }

    final class WindowView: NSView {
        let controller: ComparisonFullscreenController
        init(controller: ComparisonFullscreenController) {
            self.controller = controller
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.controller.attach(to: self.window)
            }
        }
    }
}
