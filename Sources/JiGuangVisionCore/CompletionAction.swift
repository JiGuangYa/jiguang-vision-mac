import Foundation

/// What the app does once a batch has finished.
public enum CompletionAction: String, CaseIterable, Sendable {
    case none
    case sleep
    case quit

    public var title: String {
        switch self {
        case .none: "不执行动作"
        case .sleep: "让 Mac 睡眠"
        case .quit: "退出应用"
        }
    }
}

public enum CompletionActionPlanner {
    /// Time to change one's mind.
    public static let countdownSeconds = 60

    /// Quitting would hide the list of failed files; sleeping does not.
    public static func allows(_ action: CompletionAction, hasFailures: Bool) -> Bool {
        switch action {
        case .none: false
        case .sleep: true
        case .quit: !hasFailures
        }
    }
}
