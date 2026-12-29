import AppKit
import Combine
import JiGuangVisionCore

@MainActor
final class QueueStatusItem: NSObject {
    private weak var model: AppModel?
    weak var mainWindow: NSWindow?
    var reopen: (() -> Void)?
    private(set) var item: NSStatusItem?
    private var observation: AnyCancellable?
    private let progress = NSMenuItem()
    private let estimate = NSMenuItem()
    private let control = NSMenuItem()

    func connect(to model: AppModel) {
        guard self.model !== model else { return }
        self.model = model
        let run = Publishers.CombineLatest3(model.$showsMenuBarProgress, model.$isProcessing, model.$isPaused)
        observation = Publishers.CombineLatest4(run, model.live.$progress, model.live.$timing, model.$isFinishingQueue)
            .map { state, progress, timing, finishing in
                QueueMenuStatus(enabled: state.0, processing: state.1, paused: state.2,
                                fraction: progress, remaining: timing?.remaining, finishing: finishing)
            }
            .removeDuplicates()
            .sink { [weak self] status in self?.apply(status) }
    }

    private func apply(_ status: QueueMenuStatus?) {
        guard let status else {
            if let item {
                item.menu?.removeAllItems()
                NSStatusBar.system.removeStatusItem(item)
                self.item = nil
            }
            return
        }
        if item == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            let menu = NSMenu(title: "处理任务")
            menu.autoenablesItems = false
            for label in [progress, estimate] {
                label.isEnabled = false
                menu.addItem(label)
            }
            menu.addItem(.separator())
            control.action = #selector(togglePause)
            control.target = self
            control.identifier = .init("queue.status.pause")
            menu.addItem(control)
            let open = menu.addItem(withTitle: "打开主窗口", action: #selector(openMainWindow), keyEquivalent: "")
            open.identifier = .init("queue.status.open")
            open.target = self
            menu.addItem(.separator())
            let hide = menu.addItem(withTitle: "关闭菜单栏进度", action: #selector(hideStatus), keyEquivalent: "")
            hide.identifier = .init("queue.status.hide")
            hide.target = self
            item.menu = menu
            self.item = item
        }
        progress.title = status.progress
        estimate.title = status.estimate
        control.title = status.control
        control.isEnabled = status.canPause
        let label = "JiGuang Vision，\(status.progress)，\(status.estimate)"
        item?.button?.title = status.title
        item?.button?.toolTip = label
        item?.button?.setAccessibilityLabel(label)
        item?.button?.setAccessibilityIdentifier("queue.status")
    }

    @objc private func togglePause() { model?.togglePause() }
    @objc private func hideStatus() { model?.showsMenuBarProgress = false }

    @objc func openMainWindow() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow {
            if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            reopen?()
        }
    }
}
