import Foundation

/// Counts only this attempt, excluding outputs retained from an earlier run.
public struct CompletionBadge: Sendable {
    public enum Outcome: Sendable, CaseIterable {
        case succeeded, failed, cancelled, interrupted

        public var badge: String { self == .succeeded ? "✓" : "!" }
        public var title: String {
            switch self {
            case .succeeded: "JiGuang Vision 处理完成"
            case .failed: "部分文件失败"
            case .interrupted: "JiGuang Vision 处理已中断"
            case .cancelled: "任务已取消"
            }
        }
    }

    public private(set) var total: Int
    public private(set) var completed = 0
    public private(set) var failed = 0

    public init(total: Int) { self.total = max(0, total) }
    public var remaining: Int { max(0, max(0, total - completed) - failed) }
    public static func text(remaining: Int) -> String? { remaining > 0 ? String(remaining) : nil }

    public mutating func receive(_ update: ProgressUpdate) {
        guard remaining > 0 else { return }
        switch update.kind {
        case .completedFile: completed += 1
        case .failedFile: failed += 1
        case .stage, .log, .workingDirectory: break
        }
    }

    /// The queue of a running batch was edited.
    public mutating func changeTotal(by count: Int) {
        total = max(0, total + count)
    }

    /// Raw stages and error details can contain input names and paths. Only
    /// fixed terminal phrases and counts are allowed across this boundary.
    public func notificationBody(outcome: Outcome) -> String {
        let stage: String
        switch outcome {
        case .succeeded: stage = "全部完成"
        case .failed: stage = "批量处理完成，部分文件失败"
        case .cancelled: stage = "任务已取消"
        case .interrupted: stage = "处理已暂停"
        }
        return "\(stage)。本批成功 \(completed) 个，失败 \(failed) 个，剩余 \(remaining) 个。"
    }
}
