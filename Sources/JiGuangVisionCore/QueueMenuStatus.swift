import Foundation

/// Menu bar text never includes file names or the processor's raw detail.
public struct QueueMenuStatus: Equatable, Sendable {
    public let title: String
    public let progress: String
    public let estimate: String
    public let control: String
    public let paused: Bool
    public let canPause: Bool

    public init?(enabled: Bool, processing: Bool, paused: Bool, fraction: Double, remaining: TimeInterval?,
                 finishing: Bool = false) {
        guard enabled && processing else { return nil }
        let paused = paused && !finishing
        canPause = !finishing
        let percent = Int((fraction.isFinite ? min(1, max(0, fraction)) : 0) * 100)
        self.paused = paused
        title = paused ? "暂停 \(percent)%" : "\(percent)%"
        progress = (finishing ? "正在收尾" : paused ? "已暂停" : "处理中") + " · 总进度 \(percent)%"
        control = paused ? "继续任务" : "暂停任务"
        if finishing || percent == 100 {
            estimate = "正在收尾"
        } else if let remaining, remaining > 0, let seconds = Int(exactly: remaining.rounded(.up)) {
            let time = seconds >= 3600 ? "\(seconds / 3600) 小时 \(seconds / 60 % 60) 分"
                : seconds >= 60 ? "\(seconds / 60) 分 \(seconds % 60) 秒" : "\(seconds) 秒"
            estimate = "预计剩余 \(time)"
        } else {
            estimate = paused ? "继续后估算剩余时间" : "正在估算剩余时间…"
        }
    }
}
