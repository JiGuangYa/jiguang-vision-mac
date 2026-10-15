import Foundation

/// One message for the app's alert, with an identity so the same text
/// shown twice in a row is still presented as a new alert.
struct QueuedAlert: Identifiable, Equatable {
    let id = UUID()
    let message: String
}

extension AppModel {
    /// The message on screen. Assigning queues it behind any message the
    /// user has not dismissed yet, so a later failure or notice no longer
    /// replaces an earlier one; an identical waiting message is not repeated.
    /// Assigning nil dismisses the message on screen.
    var alertMessage: String? {
        get { pendingAlerts.first?.message }
        set {
            guard let newValue else {
                if let current = pendingAlerts.first { dismissAlert(current.id) }
                return
            }
            guard !pendingAlerts.contains(where: { $0.message == newValue }) else { return }
            pendingAlerts.append(QueuedAlert(message: newValue))
        }
    }

    /// Dismisses the given alert if it is still the one on screen, so a
    /// button action and the presentation binding cannot dismiss two.
    func dismissAlert(_ id: QueuedAlert.ID) {
        guard pendingAlerts.first?.id == id else { return }
        pendingAlerts.removeFirst()
    }
}
