import AppKit
import JiGuangVisionCore
import UserNotifications

enum CompletionNotificationPreference {
    static let key = "notifiesOnCompletion"
    static let defaultValue = true
}

@MainActor
final class CompletionNotifier {
    private var isRunning = false
    private var showsResultBadge = false
    private var authorizationTask: Task<Void, Never>?
    private var batchID = UUID()

    private var canNotify: Bool {
        ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"] == nil
            && Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
    }
    private var isEnabled: Bool {
        UserDefaults.standard.object(forKey: CompletionNotificationPreference.key) as? Bool
            ?? CompletionNotificationPreference.defaultValue
    }

    func batchStarted() {
        batchID = UUID()
        isRunning = true
        showsResultBadge = false
        setBadge(nil, event: "started")
        guard canNotify, isEnabled, authorizationTask == nil else { return }
        authorizationTask = Task {
            defer { authorizationTask = nil }
            let center = UNUserNotificationCenter.current()
            guard await center.notificationSettings().authorizationStatus == .notDetermined,
                  isEnabled else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
    }

    func updateBadge(remaining: Int) {
        guard isRunning else { return }
        setBadge(CompletionBadge.text(remaining: remaining), event: "progress")
    }

    func batchFinished(_ outcome: CompletionBadge.Outcome, counts: CompletionBadge,
                       preservingSessionForTermination: Bool) {
        // Saving a continuation again is not a second completion event.
        guard isRunning else { return }
        isRunning = false
        showsResultBadge = !preservingSessionForTermination && !NSApp.isActive
        setBadge(showsResultBadge ? outcome.badge : nil,
                 event: preservingSessionForTermination ? "preserved" : "finished")
        guard showsResultBadge else { return }
        NSApp.requestUserAttention(.informationalRequest)
        guard canNotify, isEnabled else { return }
        let identifier = batchID
        Task {
            await authorizationTask?.value
            guard canNotify, isEnabled, batchID == identifier, showsResultBadge, !NSApp.isActive else { return }
            let content = UNMutableNotificationContent()
            content.title = outcome.title
            content.body = counts.notificationBody(outcome: outcome)
            content.sound = .default
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: identifier.uuidString, content: content, trigger: nil)
            )
        }
    }

    func applicationBecameActive() {
        guard !isRunning else { return }
        showsResultBadge = false
        setBadge(nil, event: "active")
    }

    private func setBadge(_ text: String?, event: String) {
        NSApp.dockTile.badgeLabel = text
        // The isolated UI test reads the actual Dock value, never a simulated
        // foreground state. No file names or processing details are recorded.
        guard let root = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_TEST_ROOT"], !root.isEmpty else { return }
        let url = URL(fileURLWithPath: root).appendingPathComponent("completion-badge.log")
        let line = "\(event):\(NSApp.dockTile.badgeLabel ?? "none")\n"
        if !FileManager.default.fileExists(atPath: url.path) { try? Data().write(to: url) }
        guard let file = try? FileHandle(forWritingTo: url) else { return }
        defer { try? file.close() }
        _ = try? file.seekToEnd()
        try? file.write(contentsOf: Data(line.utf8))
    }
}
