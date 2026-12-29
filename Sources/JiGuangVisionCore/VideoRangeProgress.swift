import Foundation

/// One source stays one queue row even when it publishes several files.
public struct VideoRangePosition: Codable, Equatable, Sendable {
    public let range: VideoRange
    public let index: Int
    public let count: Int
    public var isLast: Bool { index + 1 == count }
    public var title: String { "区间 \(index + 1)/\(count)" }

    package init(range: VideoRange, index: Int, count: Int) {
        self.range = range
        self.index = index
        self.count = count
    }
}

/// A point reached only after fsync and the segment checkpoint write.
public struct VideoSegmentProgress: Equatable, Sendable {
    public let completed: Int
    public let total: Int
    public var current: Int? { completed < total ? completed + 1 : nil }

    package init(completed: Int, total: Int) {
        self.completed = completed
        self.total = total
    }

    public var summary: String {
        let prefix = "已完成 \(completed)/\(total) 段"
        guard let current else { return prefix + "，只需封装和验收" }
        return prefix + "，可从第 \(current) 段继续"
    }

    public var activeSummary: String {
        guard let current else { return "已完成 \(completed)/\(total) 段，正在封装和验收" }
        let next = current < total ? "下一段为第 \(current + 1) 段" : "接下来封装和验收"
        return "已完成 \(completed)/\(total) 段，正在处理第 \(current) 段，\(next)"
    }
}

public struct PublishedVideoRange: Codable, Equatable, Sendable {
    public let input: URL
    public let output: URL
    public let position: VideoRangePosition
    let job: String?
}

extension PendingProcessingSession {
    public func publishedRanges(for input: URL) -> [PublishedVideoRange] {
        publishedVideoRanges.filter { $0.input.standardizedFileURL == input.standardizedFileURL }
    }

    public func nextVideoRange(for input: URL) -> VideoRangePosition? {
        guard !mode.expectsImages else { return nil }
        let ranges = options.videoRanges(for: input)
        guard ranges.count > 1 else { return nil }
        let index = publishedRanges(for: input).count
        guard index < ranges.count else { return nil }
        return VideoRangePosition(range: ranges[index], index: index, count: ranges.count)
    }
}
