import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runBatchReviewTests(into failures: inout [String]) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-review-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let input = root.appendingPathComponent("输入/同名,\"甲\"\n.png")
            let other = root.appendingPathComponent("另一组").appendingPathComponent(input.lastPathComponent)
            let output = root.appendingPathComponent("输出.png")
            let pending = root.appendingPathComponent("等待.png")
            for url in [input, other] {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([0, 1, 2]).write(to: url)
            }
            try Data([1, 2, 3, 4]).write(to: output)
            let session = PendingProcessingSession(mode: .imageUpscale, options: ProcessingOptions(),
                                                   remainingInputs: [other, pending])
            let completed = ProgressUpdate(fraction: 1, stage: "", detail: output.path, kind: .completedFile, input: input)
            let message = " =1+1,\"无法解码\"\r\n第二行"
            let failed = ProgressUpdate(fraction: 1, stage: "", detail: message, kind: .failedFile, input: other)
            let recorder = BatchReviewRecorder()
            DispatchQueue.concurrentPerform(iterations: 10) { _ in
                recorder.record(completed)
                recorder.record(failed)
            }
            let captured = recorder.finish(report: nil, session: session)
            recorder.record(ProgressUpdate(fraction: 1, stage: "", detail: output.path, kind: .completedFile, input: pending))
            let review = try captured.build()
            check(review.outcome == .cancelled && review.succeeded == 1 && review.failed == 1
                  && review.unfinished == 1 && review.rows.count == 3 && review.groups.count == 1,
                  "中断保留配对，去重并发事件，未完成单列且迟到事件隔离", into: &failures)
            check(review.inputBytes == 6 && review.outputBytes == 4 && review.unknownInputSizes == 1
                  && review.unknownOutputSizes == 0 && review.elapsedSeconds >= 0,
                  "统计真实文件大小，无法访问单列，失败项无输出", into: &failures)
            let movie = root.appendingPathComponent("两个区间.mp4")
            let clips = [VideoRange(start: 0, end: 1), VideoRange(start: 2, end: 4)]
            try Data([1, 2, 3]).write(to: movie)
            let second = root.appendingPathComponent("第二段.mp4")
            try Data([1, 2]).write(to: second)
            var settings = ProcessingOptions()
            settings.setVideoRanges(clips, for: movie)
            var movieSession = PendingProcessingSession(mode: .videoUpscale, options: settings, remainingInputs: [movie])
            let positions = clips.enumerated().map { VideoRangePosition(range: $1, index: $0, count: 2) }
            let delivered = [output, second].enumerated().map {
                BatchProcessingCompletion(input: movie, output: $1, videoRange: positions[$0])
            }
            movieSession.markCompleted(input: movie, output: output)
            let partial = try BatchReviewRecorder().finish(report: .init(completions: [delivered[0]],
                failures: [.init(input: movie, message: "第二段失败")]), session: movieSession).build()
            check(partial.outcome == .partial && partial.rows.map(\.videoRange) == positions &&
                  partial.succeeded == 1 && partial.failed == 1, "首段已发布，后段失败不得覆盖同一来源的成品", into: &failures)
            let stopped = BatchReviewRecorder()
            stopped.record(.init(fraction: 0.5, stage: "", detail: output.path, kind: .completedFile,
                                 input: movie, videoRange: positions[0]))
            let paused = try stopped.finish(report: nil, session: movieSession).build()
            check(paused.succeeded == 1 && paused.unfinished == 1 && paused.rows.last?.videoRange == positions[1],
                  "视频取消按区间区分已发布与未完成", into: &failures)
            movieSession.markCompleted(input: movie, output: second)
            let all = try BatchReviewRecorder().finish(report: .init(completions: delivered, failures: []),
                                                       session: movieSession).build()
            let retry = all.rerunPlan(selected: [0, 1], queue: .init(files: [movie]), mode: .videoUpscale)
            let clipCSV = String(decoding: try all.data(.csv), as: UTF8.self)
            check(all.succeeded == 2 && all.inputBytes == 3 && all.outputBytes == 6 && retry?.inputs == [movie] &&
                  all.selectedVideoRanges([1])[movie] == [clips[1]] && all.selectedVideoRanges([0, 1])[movie] == clips &&
                  clipCSV.contains(clips[1].displayString()), "区间逐件导出，同一原片仅统计和入队一次，可单选重跑", into: &failures)
            let untouched = PendingProcessingSession(mode: .imageUpscale, options: ProcessingOptions(),
                remainingInputs: [input, other], completedOutputs: [output])
            let noEvents = try BatchReviewRecorder().finish(report: nil, session: untouched).build()
            check(noEvents.outcome == .cancelled && noEvents.unfinished == 2 && noEvents.succeeded == 0 &&
                  noEvents.failed == 0 && noEvents.outputBytes == 0 && noEvents.rows.allSatisfy { $0.output == nil },
                  "启动即取消时无终态事件，旧批次同名输出不算成功", into: &failures)
            let labelled = root.appendingPathComponent("临时空间不足.png")
            let onlyFailure = BatchReviewRecorder()
            let formula = "\u{feff}\t\r\n=1+1"
            onlyFailure.record(.init(fraction: 1, stage: "", detail: "\(labelled.lastPathComponent)：\(formula)",
                                     kind: .failedFile, input: labelled))
            let interrupted = try onlyFailure.finish(report: nil, session: session, interrupted: true).build()
            let guardedCSV = String(decoding: try interrupted.data(.csv), as: UTF8.self)
            check(interrupted.outcome == .interrupted && interrupted.groups.first?.reason == DiagnosticPrivacy.safeFailureSummary(formula)
                  && interrupted.rows.first?.detail == formula && guardedCSV.contains("\"'\(formula)\""),
                  "进度文件名不参与失败分组，隐藏前缀不能绕过表格公式转义", into: &failures)
            check(review.filtered(.failure).map(\.input) == [other.path] && review.filtered(.success).map(\.output) == [output.path]
                  && review.filtered(nil).count == 3 && review.filtered(.unfinished).map(\.input) == [pending.path],
                  "按完整路径区分同名文件，并按实际状态筛选", into: &failures)
            let csv = String(decoding: try review.data(.csv), as: UTF8.self)
            check(csv.contains("同名,\"\"甲\"\"\n.png") && csv.contains("\"' =1+1,\"\"无法解码\"\"\r\n第二行\""),
                  "CSV 转义逗号、引号和换行，并防止表格公式注入", into: &failures)
            let alias = root.appendingPathComponent("别名.csv")
            try FileManager.default.linkItem(at: input, to: alias)
            do {
                try review.export(.csv, to: alias)
                failures.append("清单覆盖了输入文件的硬链接")
            } catch ProcessorError.invalidOptions {
                let original = try Data(contentsOf: alias)
                check(original == Data([0, 1, 2]), "导出前核对文件标识，保护同一文件的别名", into: &failures)
            }
            let json = try JSONSerialization.jsonObject(with: review.data(.json)) as? [String: Any]
            let rows = json?["rows"] as? [[String: Any]]
            check(rows?[1]["detail"] as? String == message && json?["inputBytes"] as? Int == 6,
                  "JSON 保留换行、原始详情与汇总", into: &failures)
            let queue = MediaQueueState(files: [pending, other, input], folderDiscoveredInputPaths: [pending.path])
            let plan = review.rerunPlan(selected: [0], queue: queue, mode: .imageUpscale)
            check(plan?.inputs == [input] && plan?.remainingQueue(after: []).files == [pending, other]
                  && plan?.remainingQueue(after: []).folderDiscoveredInputPaths == [pending.path]
                  && review.rerunPlan(selected: [2], queue: queue, mode: .imageUpscale) == nil
                  && review.rerunPlan(selected: [0], queue: queue, mode: .videoUpscale) == nil
                  && review.rerunPlan(selected: [], queue: queue, mode: .imageUpscale) == nil,
                  "重跑仅选中项，不吞其他队列项，拒绝空选、跨模式和未完成项", into: &failures)
            let empty = try BatchReviewRecorder().finish(report: .init(completions: [], failures: []), session: session).build()
            let emptyCSV = String(decoding: try empty.data(.csv), as: UTF8.self)
            check(empty.outcome == .empty && empty.rows.isEmpty && emptyCSV.split(whereSeparator: \.isNewline).count == 1,
                  "空批次可导出仅表头清单，不复用上次行", into: &failures)
            let final = BatchReviewRecorder()
            final.record(completed)
            let authoritative = BatchProcessingReport(completions: [.init(input: input, output: output)],
                failures: [.init(input: other, message: "无法解码"), .init(input: pending, message: "临时空间不足")])
            let real = try final.finish(report: authoritative, session: session).build()
            check(real.groups.count == 2 && real.rows.count == 3 && real.outcome == .partial && real.id != review.id,
                  "最终报告收敛中间事件，按失败原因分组并隔离代次", into: &failures)
        } catch { failures.append("质检清单验证失败：\(error)") }
    }
}
