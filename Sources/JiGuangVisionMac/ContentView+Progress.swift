import JiGuangVisionCore
import SwiftUI

private struct ProcessingTimeLabel: View {
    let timing: ProcessingTimeEstimate.Snapshot

    private func duration(_ seconds: Double) -> String {
        guard let total = Int(exactly: seconds.rounded(.down)) else { return "—" }
        if total >= 3600 { return String(format: "%lld:%02lld:%02lld", total / 3600, total / 60 % 60, total % 60) }
        return String(format: "%02lld:%02lld", total / 60, total % 60)
    }

    var body: some View {
        let elapsed = "已用 \(duration(timing.elapsed))"
        let detail = timing.remaining.map { "\(elapsed) · 预计剩余约 \(duration($0))" } ?? elapsed
        ViewThatFits(in: .horizontal) {
            Text(detail).fixedSize()
            if let remaining = timing.remaining {
                Text("剩余约 \(duration(remaining))")
            } else {
                Text(elapsed)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail)
        .help(detail)
    }
}

struct ProcessingProgressHeader: View {
    @ObservedObject var live: LiveProgress
    let hasFailures: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(live.stage)
                        .font(.headline)
                        .accessibilityIdentifier("processing.stage")
                    Text(live.stageDetail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityIdentifier("processing.stageDetail")
                    if let timing = live.timing {
                        ProcessingTimeLabel(timing: timing)
                            .accessibilityIdentifier("processing.time")
                    }
                }
                Spacer()
                Text(live.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.title3.monospacedDigit().weight(.semibold))
            }
            ProgressView(value: live.progress)
                .tint(!hasFailures ? VisionDesign.accent : .orange)
                .accessibilityLabel("任务进度")
                .accessibilityValue(Text(String(format: "%.0f%%", live.progress * 100)))
                .accessibilityIdentifier("processing.progress")
        }
    }
}

struct ProcessingActionStatus: View {
    @ObservedObject var live: LiveProgress
    let hasFailures: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(live.stage)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityIdentifier("processing.actionStage")
                Text(live.progress, format: .percent.precision(.fractionLength(0)))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: live.progress)
                .frame(minWidth: 180, maxWidth: 300)
                .tint(!hasFailures ? VisionDesign.accent : .orange)
                .accessibilityLabel("\(live.stage)的当前进度")
                .accessibilityValue(Text(String(format: "%.0f%%", live.progress * 100)))
                .accessibilityHint(live.stageDetail)
                .accessibilityIdentifier("processing.actionProgress")
            if let timing = live.timing {
                ProcessingTimeLabel(timing: timing)
                    .frame(maxWidth: 300, alignment: .leading)
                    .accessibilityIdentifier("processing.actionTime")
            }
        }
    }
}

struct LiveProcessingLog: View {
    @ObservedObject var live: LiveProgress

    var body: some View {
        ProcessingLogView(lines: live.displayedLogLines)
            .equatable()
    }
}

/// Re-renders only when log lines change, not on every progress tick, and
/// keeps the newest line in view as tool output arrives.
private struct ProcessingLogView: View, Equatable {
    private static let bottomAnchor = "processing.log.bottom"

    let lines: [String]

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 0) {
                    Text(lines.joined(separator: "\n"))
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear
                        .frame(height: 1)
                        .id(Self.bottomAnchor)
                }
            }
            .onAppear { proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
            .onChange(of: lines) { _ in proxy.scrollTo(Self.bottomAnchor, anchor: .bottom) }
        }
    }
}

struct PreviewActionStatus: View {
    @ObservedObject var live: LiveProgress

    var body: some View {
        Label(live.previewStage, systemImage: "square.split.2x1")
            .foregroundStyle(VisionDesign.accent)
    }
}

struct PreviewStageText: View {
    @ObservedObject var live: LiveProgress

    var body: some View {
        Text(live.previewStage)
    }
}

struct CompletedOutputsList: View, Equatable {
    let completedOutputs: [URL]
    let selectedCompletedOutput: URL?
    let owner: AppModel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.completedOutputs == rhs.completedOutputs && lhs.selectedCompletedOutput == rhs.selectedCompletedOutput && lhs.owner === rhs.owner
    }

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(completedOutputs, id: \.self) { output in
                VStack(spacing: 0) {
                    HStack(spacing: 9) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(output.lastPathComponent).lineLimit(1)
                            Text(output.deletingLastPathComponent().path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("显示") { owner.revealOutput(output) }
                            .font(.caption)
                            .accessibilityLabel("在访达中显示 \(output.lastPathComponent)")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(selectedCompletedOutput == output ? Color.accentColor.opacity(0.16) : .clear)
                    .accessibilityAddTraits(selectedCompletedOutput == output ? .isSelected : [])
                    .contentShape(Rectangle())
                    .onTapGesture { owner.selectedCompletedOutput = output }
                    .contextMenu { Button("拷贝") { owner.copyFiles([output]) }; Button("在访达中显示") { owner.revealOutput(output) } }
                    .onDrag { owner.itemProvider(for: output) }
                    if output != completedOutputs.last { Divider().padding(.leading, 40) }
                }
            }
        }
        .background(Color.green.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
        .padding(.top, 6)
    }
}

struct FailedItemsList: View, Equatable {
    let failedItems: [BatchProcessingFailure]
    let owner: AppModel

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.failedItems == rhs.failedItems && lhs.owner === rhs.owner
    }

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(Array(failedItems.enumerated()), id: \.element.input) { index, failure in
                VStack(spacing: 0) {
                    HStack(alignment: .top, spacing: 9) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(.orange)
                            .frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(failure.input.lastPathComponent)
                                .font(.caption.weight(.semibold))
                                .accessibilityIdentifier("processing.failure.\(index).filename")
                            Text(DiagnosticPrivacy.safeFailureSummary(failure.message))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("processing.failure.\(index).message")
                            DisclosureGroup("完整技术详情（可能含路径）") {
                                Text(failure.message)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                                    .accessibilityIdentifier("processing.failure.\(index).technicalDetails")
                            }
                            .font(.caption2)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    if failure.input != failedItems.last?.input { Divider().padding(.leading, 40) }
                }
            }
        }
        .background(Color.orange.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
        .padding(.top, 6)
    }
}
