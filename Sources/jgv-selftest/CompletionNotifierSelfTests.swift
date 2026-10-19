import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runCompletionNotifierTests(into failures: inout [String]) {
        var counts = CompletionBadge(total: 3)
        check(counts.remaining == 3 && CompletionBadge.text(remaining: counts.remaining) == "3",
              "Dock 初始显示本批总数", into: &failures)
        let privateName = "private-holiday.mov"
        let privatePath = "/Users/private/Movies/\(privateName)"
        for frame in 1...120 {
            counts.receive(ProgressUpdate(fraction: Double(frame) / 120, stage: "视频超分",
                                          detail: "\(privatePath) 第 \(frame) 帧"))
        }
        counts.receive(ProgressUpdate(fraction: 1, stage: "日志", detail: privatePath, kind: .log))
        counts.receive(ProgressUpdate(fraction: 1, stage: "暂存", detail: privatePath, kind: .workingDirectory))
        check(counts.remaining == 3 && counts.completed == 0 && counts.failed == 0,
              "帧级进度、日志与暂存事件不改变 Dock 文件计数", into: &failures)
        counts.receive(ProgressUpdate(fraction: 1, stage: "完成", detail: privatePath, kind: .completedFile))
        counts.receive(ProgressUpdate(fraction: 1, stage: "失败", detail: privatePath, kind: .failedFile))
        check(counts.remaining == 1 && counts.completed == 1 && counts.failed == 1,
              "Dock 剩余数扣除已完成与已失败文件", into: &failures)
        for outcome in CompletionBadge.Outcome.allCases {
            check(outcome.badge == (outcome == .succeeded ? "✓" : "!"),
                  "\(outcome) 结果角标正确", into: &failures)
            let body = counts.notificationBody(outcome: outcome)
            check(!body.contains(privateName) && !body.contains(privatePath)
                    && body.contains("本批成功 1 个，失败 1 个，剩余 1 个"),
                  "\(outcome) 通知只包含固定阶段和数量，不泄漏进度详情", into: &failures)
        }
        check(CompletionBadge.Outcome.succeeded.title == "JiGuang Vision 处理完成"
                && CompletionBadge.Outcome.failed.title == "部分文件失败"
                && CompletionBadge.Outcome.interrupted.title == "JiGuang Vision 处理已中断"
                && CompletionBadge.Outcome.cancelled.title == "任务已取消",
              "终态通知标题按成功、失败、中断与取消区分", into: &failures)
        counts.receive(ProgressUpdate(fraction: 1, stage: "完成", kind: .completedFile))
        check(counts.remaining == 0 && CompletionBadge.text(remaining: 0) == nil,
              "剩余零项时清除数字角标", into: &failures)
        counts.receive(ProgressUpdate(fraction: 1, stage: "完成", kind: .completedFile))
        check(counts.remaining == 0 && counts.completed == 2 && counts.failed == 1,
              "多余终态事件不会产生负数或超出批次总数", into: &failures)
        let resumed = CompletionBadge(total: 2)
        check(resumed.completed == 0 && resumed.failed == 0 && resumed.remaining == 2,
              "重试或续跑新计数不带入历史输出", into: &failures)
        check(CompletionBadge(total: -1).remaining == 0 && CompletionBadge.text(remaining: -1) == nil,
              "空批次与负数不显示角标", into: &failures)
    }
}
