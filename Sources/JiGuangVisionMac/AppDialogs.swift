import AppKit
import UniformTypeIdentifiers

/// A modal question with its buttons in order; the first is the default.
struct AppDialog {
    enum Style {
        case informational
        case warning
        case critical
    }

    var style: Style
    var message: String
    var detail: String
    var buttons: [String]
    /// The button that also answers to Escape, when it is not titled Cancel.
    var escapeButton: Int?
}

/// An open panel for files, folders or both.
struct AppOpenPanel {
    var title: String
    var message: String?
    var prompt: String
    var allowsMultipleSelection = false
    var canChooseFiles = true
    var canChooseDirectories = false
    var canCreateDirectories = false
    var allowedContentTypes: [UTType] = []
}

struct AppSavePanel {
    var title: String
    var prompt: String
    var allowedContentTypes: [UTType]
    var suggestedName: String
}

/// The modal UI the model asks for, so its decisions do not depend on AppKit
/// windows directly.
@MainActor
protocol AppDialogPresenting {
    /// The index of the button the user pressed.
    func choose(_ dialog: AppDialog) -> Int
    /// The chosen items, or none when the panel was cancelled.
    func chooseItems(_ panel: AppOpenPanel) -> [URL]
    func chooseText(_ dialog: AppDialog, initialValue: String) -> String?
    func chooseSaveLocation(_ panel: AppSavePanel) -> URL?
}

@MainActor
struct AppKitDialogs: AppDialogPresenting {
    func choose(_ dialog: AppDialog) -> Int {
        let alert = NSAlert()
        switch dialog.style {
        case .informational: alert.alertStyle = .informational
        case .warning: alert.alertStyle = .warning
        case .critical: alert.alertStyle = .critical
        }
        alert.messageText = dialog.message
        alert.informativeText = dialog.detail
        for title in dialog.buttons { alert.addButton(withTitle: title) }
        if let escape = dialog.escapeButton, alert.buttons.indices.contains(escape) {
            alert.buttons[escape].keyEquivalent = "\u{1b}"
        }
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    func chooseItems(_ request: AppOpenPanel) -> [URL] {
        let panel = NSOpenPanel()
        panel.title = request.title
        if let message = request.message { panel.message = message }
        panel.prompt = request.prompt
        panel.allowsMultipleSelection = request.allowsMultipleSelection
        panel.canChooseFiles = request.canChooseFiles
        panel.canChooseDirectories = request.canChooseDirectories
        panel.canCreateDirectories = request.canCreateDirectories
        if !request.allowedContentTypes.isEmpty { panel.allowedContentTypes = request.allowedContentTypes }
        return panel.runModal() == .OK ? panel.urls : []
    }

    func chooseText(_ dialog: AppDialog, initialValue: String) -> String? {
        let alert = NSAlert()
        switch dialog.style {
        case .informational: alert.alertStyle = .informational
        case .warning: alert.alertStyle = .warning
        case .critical: alert.alertStyle = .critical
        }
        alert.messageText = dialog.message
        alert.informativeText = dialog.detail
        let field = NSTextField(string: initialValue)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        for title in dialog.buttons { alert.addButton(withTitle: title) }
        if let escape = dialog.escapeButton, alert.buttons.indices.contains(escape) {
            alert.buttons[escape].keyEquivalent = "\u{1b}"
        }
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue == 0
            ? field.stringValue : nil
    }

    func chooseSaveLocation(_ request: AppSavePanel) -> URL? {
        let panel = NSSavePanel()
        panel.title = request.title
        panel.prompt = request.prompt
        panel.allowedContentTypes = request.allowedContentTypes
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = request.suggestedName
        return panel.runModal() == .OK ? panel.url : nil
    }
}
