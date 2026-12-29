import Darwin
import Foundation

/// One recorder per run, even after an interrupted session is resumed with
/// the same recovery identifier. No file access on the progress callback.
public final class BatchReviewRecorder: @unchecked Sendable {
    public let id = UUID()
    public let startedAt = Date()
    private let start = ProcessInfo.processInfo.systemUptime
    private let lock = NSLock()
    private var events: [ProgressUpdate] = []
    private var sealed = false

    public init() {}

    public func record(_ update: ProgressUpdate) {
        guard update.input != nil, update.kind == .completedFile || update.kind == .failedFile else { return }
        lock.withLock {
            if !sealed { events.append(update) }
        }
    }

    /// A completed report is authoritative. On early return use committed
    /// pairs, failed events and the queue's *final* remaining set (including
    /// additions and excluding removed items), never inference by filename.
    public func finish(report: BatchProcessingReport?, session: PendingProcessingSession,
                       interrupted: Bool = false) -> BatchReviewSnapshot {
        let recorded = lock.withLock {
            sealed = true
            let snapshot = report == nil ? events : []
            events.removeAll()
            return snapshot
        }
        return BatchReviewSnapshot(id: id, startedAt: startedAt,
            elapsed: max(0, ProcessInfo.processInfo.systemUptime - start), mode: session.mode,
            report: report, interrupted: interrupted, events: recorded, session: session)
    }
}

public struct BatchReviewSnapshot: Sendable {
    public let id: UUID
    let startedAt: Date
    let elapsed: Double
    let mode: TaskMode
    let report: BatchProcessingReport?
    let interrupted: Bool
    let events: [ProgressUpdate]
    let session: PendingProcessingSession

    /// Run on a utility task. Stats are optional, a moved file is not zero bytes.
    public func build() throws -> BatchReviewReport {
        var rows: [BatchReviewReport.Row] = []
        // The running queue owns one row per source, but an edited timeline
        // publishes one output per window. Duplicate notifications for the
        // same window must still collapse into one terminal event.
        var seen = [String: Set<Int>]()
        func bytes(_ url: URL) -> Int64? {
            var info = stat()
            guard url.isFileURL, stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return max(0, info.st_size)
        }
        func append(_ input: URL, output: URL? = nil, failure: String? = nil,
                    position: VideoRangePosition? = nil) throws {
            try Task.checkCancellation()
            let path = input.standardizedFileURL.path
            let ranges = mode.expectsImages ? [] : session.options.videoRanges(for: input)
            let single = ranges.count == 1 ? VideoRangePosition(range: ranges[0], index: 0, count: 1) : nil
            let clip = position ?? single ?? (output == nil ? session.nextVideoRange(for: input) : nil)
            guard seen[path, default: []].insert(clip?.index ?? 0).inserted else { return }
            rows.append(.init(id: rows.count, status: output != nil ? .success : failure != nil ? .failure : .unfinished,
                              input: path, output: output?.standardizedFileURL.path,
                              videoRange: clip,
                              inputBytes: bytes(input), outputBytes: output.flatMap(bytes),
                              reason: failure.map(DiagnosticPrivacy.safeFailureSummary), detail: failure))
        }
        if let report {
            for completion in report.completions {
                try append(completion.input, output: completion.output, position: completion.videoRange)
            }
            for failed in report.failures { try append(failed.input, failure: failed.message) }
        } else {
            for event in events where event.kind == .completedFile {
                guard let input = event.input, event.detail.hasPrefix("/") else { continue }
                try append(input, output: URL(fileURLWithPath: event.detail), position: event.videoRange)
            }
            for event in events where event.kind == .failedFile {
                guard let input = event.input else { continue }
                // Progress adds the file name for the live log. It is already
                // a column here and may contain words used to classify errors.
                let prefix = input.lastPathComponent + "："
                let detail = event.detail.hasPrefix(prefix) ? String(event.detail.dropFirst(prefix.count)) : event.detail
                try append(input, failure: detail, position: event.videoRange)
            }
            for pending in session.remainingInputs { try append(pending) }
        }
        try Task.checkCancellation()
        let succeeded = rows.filter { $0.status == .success }.count
        let failed = rows.filter { $0.status == .failure }.count
        let outcome: BatchReviewReport.Outcome
        if report == nil { outcome = interrupted ? .interrupted : .cancelled }
        else if rows.isEmpty { outcome = .empty }
        else if failed == 0 { outcome = .completed }
        else { outcome = succeeded > 0 ? .partial : .failed }
        return BatchReviewReport(id: id, startedAt: startedAt, mode: mode, outcome: outcome,
                                 elapsedSeconds: elapsed, rows: rows, succeeded: succeeded, failed: failed)
    }
}

public struct BatchReviewReport: Identifiable, Encodable, Sendable {
    public enum Outcome: String, Encodable, Sendable {
        case completed = "已完成", partial = "部分失败", failed = "全部失败"
        case cancelled = "已取消", interrupted = "已中断", empty = "空批次"
    }
    public enum Status: String, CaseIterable, Encodable, Sendable {
        case success = "成功", failure = "失败", unfinished = "未完成"
    }
    public enum Format: String, Sendable { case csv, json }
    public struct Row: Identifiable, Encodable, Sendable {
        public let id: Int
        public let status: Status
        public let input: String
        public let output: String?
        public let videoRange: VideoRangePosition?
        public let inputBytes: Int64?
        public let outputBytes: Int64?
        public let reason: String?
        public let detail: String?
    }
    public struct Group: Encodable, Sendable, Identifiable {
        public let reason: String
        public let count: Int
        public var id: String { reason }
    }

    public let id: UUID
    public let startedAt: Date
    public let mode: TaskMode
    public let outcome: Outcome
    public let elapsedSeconds: Double
    public let succeeded: Int
    public let failed: Int
    public let unfinished: Int
    public let inputBytes: Int64
    public let outputBytes: Int64
    public let unknownInputSizes: Int
    public let unknownOutputSizes: Int
    public let groups: [Group]
    public let rows: [Row]

    fileprivate init(id: UUID, startedAt: Date, mode: TaskMode, outcome: Outcome, elapsedSeconds: Double,
                     rows: [Row], succeeded: Int, failed: Int) {
        self.id = id
        self.startedAt = startedAt
        self.mode = mode
        self.outcome = outcome
        self.elapsedSeconds = elapsedSeconds
        self.succeeded = succeeded
        self.failed = failed
        self.unfinished = rows.count - succeeded - failed
        self.rows = rows
        var totals = (input: Int64(0), output: Int64(0), unknownInputs: 0, unknownOutputs: 0)
        var reasons = [String: Int]()
        var countedInputs = Set<String>()
        for row in rows {
            if countedInputs.insert(row.input).inserted {
                if let bytes = row.inputBytes { totals.input += min(bytes, Int64.max - totals.input) }
                else { totals.unknownInputs += 1 }
            }
            if let bytes = row.outputBytes { totals.output += min(bytes, Int64.max - totals.output) }
            else if row.output != nil { totals.unknownOutputs += 1 }
            if let reason = row.reason { reasons[reason, default: 0] += 1 }
        }
        inputBytes = totals.input
        outputBytes = totals.output
        unknownInputSizes = totals.unknownInputs
        unknownOutputSizes = totals.unknownOutputs
        groups = reasons.map { Group(reason: $0.key, count: $0.value) }.sorted {
            $0.count == $1.count ? $0.reason < $1.reason : $0.count > $1.count
        }
    }

    public func filtered(_ status: Status?) -> [Row] {
        guard let status else { return rows }
        return rows.filter { $0.status == status }
    }

    public func inputs(selected ids: Set<Int>, mode: TaskMode) -> [URL] {
        guard mode == self.mode else { return [] }
        return rows.compactMap { row in
            guard ids.contains(row.id), row.status != .unfinished else { return nil }
            let url = URL(fileURLWithPath: row.input)
            return SupportedMedia.accepts(url, for: mode) ? url : nil
        }
    }

    /// The existing subset execution plan owns preservation of unselected
    /// queue entries. These selectors never enter the app's failure list.
    public func rerunPlan(selected ids: Set<Int>, queue: MediaQueueState, mode: TaskMode) -> FailedRetryPlan? {
        let selected = inputs(selected: ids, mode: mode)
        guard !selected.isEmpty, selected.count == ids.count else { return nil }
        let selectors = selected.map { BatchProcessingFailure(input: $0, message: "已选中重新处理") }
        guard let plan = FailedRetryPlan(queue: queue, failures: selectors, mode: mode),
              plan.inputs.count == Set(selected).count else { return nil }
        return plan
    }

    /// Keep clip identity while applying new processing settings. Do not
    /// change the user's timeline, including when several clips share a file.
    public func selectedVideoRanges(_ ids: Set<Int>) -> [URL: [VideoRange]] {
        var result: [URL: [VideoRange]] = [:]
        for row in rows where ids.contains(row.id) && row.status != .unfinished {
            guard let clip = row.videoRange else { continue }
            result[URL(fileURLWithPath: row.input).standardizedFileURL, default: []].append(clip.range)
        }
        return result
    }

    public func data(_ format: Format) throws -> Data {
        try Task.checkCancellation()
        switch format {
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(self)
        case .csv:
            var data = Data("批次状态,开始时间,任务,总耗时秒,总输入字节,总输出字节,状态,输入路径,输出路径,输入字节,输出字节,失败分组,失败详情,视频区间\r\n".utf8)
            let prefix = [outcome.rawValue, startedAt.ISO8601Format(), mode.title, String(elapsedSeconds),
                          String(inputBytes), String(outputBytes)]
            for row in rows {
                try Task.checkCancellation()
                let fields = prefix + [row.status.rawValue, row.input, row.output ?? "",
                    row.inputBytes.map(String.init) ?? "", row.outputBytes.map(String.init) ?? "",
                    row.reason ?? "", row.detail ?? "", row.videoRange?.range.displayString() ?? ""]
                data.append(contentsOf: (fields.map(Self.quoted).joined(separator: ",") + "\r\n").utf8)
            }
            return data
        }
    }

    private static func quoted(_ field: String) -> String {
        // Quoting alone doesn't prevent formula execution in spreadsheet apps.
        let first = field.unicodeScalars.first {
            !($0.properties.isWhitespace || CharacterSet.controlCharacters.contains($0) || $0 == "\u{feff}")
        }
        let dangerous = first.map { "=+-@＝＋－＠".unicodeScalars.contains($0) } ?? false
        let safe = (dangerous ? "'" : "") + field
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    public func export(_ format: Format, to url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == format.rawValue else {
            throw ProcessorError.invalidOptions("请选择与清单格式对应的文件名")
        }
        let destination = url.standardizedFileURL.resolvingSymlinksInPath().path
        let path = url.standardizedFileURL.path
        var target = stat()
        let exists = stat(path, &target) == 0
        for row in rows {
            try Task.checkCancellation()
            for original in [row.input, row.output].compactMap({ $0 }) {
                var source = stat()
                if original == path || original == destination ||
                    (exists && stat(original, &source) == 0 && source.st_ino == target.st_ino && source.st_dev == target.st_dev) {
                    throw ProcessorError.invalidOptions("清单不能覆盖原图、视频或处理结果")
                }
            }
        }
        let bytes = try data(format)
        try Task.checkCancellation()
        try bytes.write(to: url, options: .atomic)
    }
}
