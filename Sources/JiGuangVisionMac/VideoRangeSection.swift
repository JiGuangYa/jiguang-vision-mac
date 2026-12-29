import JiGuangVisionCore
import SwiftUI

extension AppModel {
    /// The 128-source settings history may evict an old source, but editing
    /// one queue row must never turn another marked row into a whole movie.
    func videoRangeEditIssue(_ ranges: [VideoRange], for input: URL) -> String? {
        if let issue = VideoRangeSelection.issue(ranges, duration: browsingVideoDuration ?? .infinity) { return issue }
        guard !ranges.isEmpty, ranges.first?.isWholeVideo != true, options.videoRanges(for: input).isEmpty,
              options.videoRangeSelections.count >= ProcessingOptions.maximumVideoRangeSelections else { return nil }
        let queued = Set(selectedFiles.map(\.standardizedFileURL))
        return options.videoRangeSelections.allSatisfy { queued.contains($0.input.standardizedFileURL) }
            ? "队列中已有 128 个视频带有标记，请先清除一个视频的范围。" : nil
    }

    @discardableResult
    func commitVideoRanges(_ ranges: [VideoRange], for input: URL) -> Bool {
        guard !mode.expectsImages, !isProcessing, !isTaskConfigurationFrozen, browsingURL == input,
              selectedFiles.contains(input), videoRangeEditIssue(ranges, for: input) == nil else { return false }
        var updated = options
        if updated.videoRangeSelections.count >= ProcessingOptions.maximumVideoRangeSelections,
           updated.videoRanges(for: input).isEmpty, !ranges.isEmpty, ranges.first?.isWholeVideo != true {
            let queued = Set(selectedFiles.map(\.standardizedFileURL))
            if let stale = updated.videoRangeSelections.firstIndex(where: { !queued.contains($0.input.standardizedFileURL) }) {
                updated.videoRangeSelections.remove(at: stale)
            }
        }
        updated.setVideoRanges(ranges, for: input)
        pendingVideoRangeEdit = nil
        invalidVideoRangeInput = nil
        options = updated
        return true
    }
}

/// Start and end of the part of the browsed video that will be processed.
struct VideoRangeSection: View, Equatable {
    let model: AppModel
    let input: URL?
    let ranges: [VideoRange]
    let duration: Double?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.input == rhs.input && lhs.ranges == rhs.ranges && lhs.duration == rhs.duration
    }

    private enum Field { case start, end }
    /// Typed text and the file it belongs to: clicking another file ends the
    /// editing only after that file has become the browsed one.
    private struct Draft: Equatable {
        var input: URL?
        var start = ""
        var end = ""
    }

    @State private var selected = 0
    @State private var draft = Draft()
    @State private var issue: String?
    @FocusState private var focus: Field?

    private var current: [VideoRange] { model.browsingURL.map(model.options.videoRanges(for:)) ?? [] }
    private var stored: VideoRange? { current.indices.contains(selected) ? current[selected] : nil }

    var body: some View {
        Section("处理范围") {
            if ranges.count > 1 {
                Picker("编辑区间", selection: Binding(
                    get: { min(selected, max(0, ranges.count - 1)) },
                    set: { selected = $0; showStored() }
                )) {
                    ForEach(ranges.indices, id: \.self) { index in
                        Text("\(index + 1) · \(ranges[index].displayString())").tag(index)
                    }
                }
                .accessibilityLabel("选择要编辑的视频区间")
                .accessibilityIdentifier("settings.videoRange.selection")
            }
            LabeledContent("起点") {
                field("视频开头", text: $draft.start, field: .start, identifier: "settings.videoRange.start")
            }
            .onAppear(perform: showStored)
            .onChange(of: input) { _ in selected = 0; showStored() }
            .onChange(of: ranges) { _ in showStored() }
            .onChange(of: focus) { field in if field == nil { commit() } }
            .onDisappear {
                if model.invalidVideoRangeInput == input { model.invalidVideoRangeInput = nil }
                if model.pendingVideoRangeEdit?.input == input { model.pendingVideoRangeEdit = nil }
            }
            LabeledContent("终点") {
                field("视频结尾", text: $draft.end, field: .end, identifier: "settings.videoRange.end")
            }
            HStack {
                Button("当前画面设为起点") { startHere() }
                    .accessibilityIdentifier("settings.videoRange.startHere")
                Button("设为终点") { endHere() }
                    .accessibilityLabel("当前画面设为终点")
                    .accessibilityIdentifier("settings.videoRange.endHere")
                Spacer(minLength: 0)
                Button("整段") { save([], selecting: 0) }
                    .disabled(stored == nil && issue == nil)
                    .help("清除起点和终点，处理整个视频")
                    .accessibilityIdentifier("settings.videoRange.clear")
            }
            .controlSize(.small)
            HStack {
                Button("添加区间") { appendRange() }
                    .disabled(ranges.count >= VideoRangeSelection.maximumCount)
                    .keyboardShortcut("n", modifiers: [.command, .option])
                    .help("在最后一个区间之后添加，默认从当前画面开始")
                    .accessibilityIdentifier("settings.videoRange.add")
                Button("删除所选") { apply(nil) }
                    .disabled(stored == nil)
                    .accessibilityLabel("删除当前视频区间")
                    .accessibilityIdentifier("settings.videoRange.delete")
            }
            .controlSize(.small)
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.videoRange.issue")
            } else {
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("settings.videoRange.summary")
            }
        }
        .disabled(input == nil)
    }

    private func field(_ prompt: String, text: Binding<String>, field: Field, identifier: String) -> some View {
        TextField(prompt, text: Binding(get: { text.wrappedValue }, set: { value in
            text.wrappedValue = value
            // A keyboard start does not necessarily end text editing. Keep
            // the validated draft without reformatting the field on each key.
            commit(previewOnly: true)
        }), prompt: Text(prompt))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .font(.body.monospacedDigit())
            .focused($focus, equals: field)
            .onSubmit { commit() }
            .help("写秒数或 时:分:秒，例如 12.5 或 1:02:03；留空表示\(prompt)")
            .accessibilityLabel(field == .start ? "区间起点" : "区间终点")
            .accessibilityIdentifier(identifier)
    }

    private var summary: String {
        guard model.browsingURL != nil else { return "选中一个视频后可以只处理其中一段。" }
        let whole = duration.map { "全长 \(VideoRange.display($0))" }
        guard let stored else { return ["处理整个视频", whole].compactMap { $0 }.joined(separator: "，") }
        if current.count > 1 {
            return "依次输出 \(current.count) 个独立成品，声音、字幕和章节按区间裁剪。"
                + current.enumerated().map { "\n\($0.offset + 1) · \($0.element.displayString())" }.joined()
        }
        let end = min(stored.end ?? .infinity, duration ?? .infinity)
        let length = end.isFinite ? "共 \(VideoRange.display(max(0, end - stored.start)))" : nil
        return (["只处理 \(stored.displayString())", length, whole].compactMap { $0 }.joined(separator: "，"))
            + "。每个视频分别设置，声音、字幕和章节一起裁剪。"
    }

    private func showStored() {
        selected = min(selected, max(0, current.count - 1))
        issue = nil
        model.invalidVideoRangeInput = nil
        model.pendingVideoRangeEdit = nil
        draft = Draft(
            input: model.browsingURL,
            start: stored.map { $0.start == 0 ? "" : VideoRange.display($0.start) } ?? "",
            end: stored?.end.map(VideoRange.display) ?? ""
        )
    }

    /// Reads the fields once editing ends. Unchanged text keeps the exact
    /// stored times, which can be finer than the milliseconds shown.
    private func commit(previewOnly: Bool = false) {
        guard let input = draft.input, input == model.browsingURL else { return }
        let shown = (stored.map { $0.start == 0 ? "" : VideoRange.display($0.start) } ?? "", stored?.end.map(VideoRange.display) ?? "")
        guard (draft.start, draft.end) != shown else { showStored(); return }
        func seconds(_ text: String, _ name: String) throws -> Double? {
            text.allSatisfy(\.isWhitespace) ? nil : try VideoRange.parse(text, field: name)
        }
        do {
            let start = draft.start == shown.0 ? stored?.start : try seconds(draft.start, "起点")
            let end = draft.end == shown.1 ? stored?.end : try seconds(draft.end, "终点")
            apply(VideoRange(start: start ?? 0, end: end), previewOnly: previewOnly)
        } catch {
            model.pendingVideoRangeEdit = nil
            model.invalidVideoRangeInput = input
            issue = error.localizedDescription
        }
    }

    private func startHere() {
        let time = model.browsingVideoTime
        apply(VideoRange(start: time, end: stored?.end.flatMap { $0 > time ? $0 : nil }))
    }

    private func endHere() {
        apply(VideoRange(start: stored?.start ?? 0, end: model.browsingVideoTime))
    }

    private func appendRange() {
        let all = current
        guard all.isEmpty || all.last?.end != nil else {
            issue = "请先给最后一个区间设定终点，再添加下一个区间。"
            return
        }
        let start = max(model.browsingVideoTime, all.last?.end ?? 0)
        guard start < (duration ?? .infinity) else {
            issue = "已经到达片尾，请缩短前一区间或移动到更早的画面。"
            return
        }
        let end = min(duration ?? .infinity, start + 5)
        save(all + [VideoRange(start: start, end: end)], selecting: all.count)
    }

    private func apply(_ range: VideoRange?, previewOnly: Bool = false) {
        var all = current
        if let range {
            if all.indices.contains(selected) { all[selected] = range }
            else { all.append(range) }
        } else if all.indices.contains(selected) { all.remove(at: selected) }
        save(all, selecting: selected, previewOnly: previewOnly)
    }

    private func save(_ all: [VideoRange], selecting index: Int, previewOnly: Bool = false) {
        guard let input = model.browsingURL, input == self.input, !model.isProcessing, !model.isTaskConfigurationFrozen else { return }
        if let reason = model.videoRangeEditIssue(all, for: input) {
            issue = reason
            model.pendingVideoRangeEdit = nil
            model.invalidVideoRangeInput = input
            return
        }
        if previewOnly {
            issue = nil
            if model.invalidVideoRangeInput != nil { model.invalidVideoRangeInput = nil }
            model.pendingVideoRangeEdit = (input, current, all)
            return
        }
        guard model.commitVideoRanges(all, for: input) else { return }
        selected = index
        showStored()
    }
}
