import JiGuangVisionCore
import SwiftUI

/// Start and end of the part of the browsed video that will be processed.
struct VideoRangeSection: View, Equatable {
    let model: AppModel
    let input: URL?
    let range: VideoRange?
    let duration: Double?

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.input == rhs.input && lhs.range == rhs.range && lhs.duration == rhs.duration
    }

    private enum Field { case start, end }
    /// Typed text and the file it belongs to: clicking another file ends the
    /// editing only after that file has become the browsed one.
    private struct Draft: Equatable {
        var input: URL?
        var start = ""
        var end = ""
    }

    @State private var draft = Draft()
    @State private var issue: String?
    @FocusState private var focus: Field?

    private var stored: VideoRange? { model.browsingURL.flatMap(model.options.videoRange(for:)) }

    var body: some View {
        Section("处理范围") {
            LabeledContent("起点") {
                field("视频开头", text: $draft.start, field: .start, identifier: "settings.videoRange.start")
            }
            .onAppear(perform: showStored)
            .onChange(of: input) { _ in showStored() }
            .onChange(of: range) { _ in showStored() }
            .onChange(of: focus) { _ in commit() }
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
                Button("整段") { apply(nil) }
                    .disabled(stored == nil)
                    .help("清除起点和终点，处理整个视频")
                    .accessibilityIdentifier("settings.videoRange.clear")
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
        TextField(prompt, text: text, prompt: Text(prompt))
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .font(.body.monospacedDigit())
            .focused($focus, equals: field)
            .onSubmit(commit)
            .help("写秒数或 时:分:秒，例如 12.5 或 1:02:03；留空表示\(prompt)")
            .accessibilityIdentifier(identifier)
    }

    private var summary: String {
        guard model.browsingURL != nil else { return "选中一个视频后可以只处理其中一段。" }
        let whole = duration.map { "全长 \(VideoRange.display($0))" }
        guard let stored else { return ["处理整个视频", whole].compactMap { $0 }.joined(separator: "，") }
        let end = min(stored.end ?? .infinity, duration ?? .infinity)
        let length = end.isFinite ? "共 \(VideoRange.display(max(0, end - stored.start)))" : nil
        return (["只处理 \(stored.displayString())", length, whole].compactMap { $0 }.joined(separator: "，"))
            + "。每个视频分别设置，声音、字幕和章节一起裁剪。"
    }

    private func showStored() {
        issue = nil
        draft = Draft(
            input: model.browsingURL,
            start: stored.map { $0.start == 0 ? "" : VideoRange.display($0.start) } ?? "",
            end: stored?.end.map(VideoRange.display) ?? ""
        )
    }

    /// Reads the fields once editing ends. Unchanged text keeps the exact
    /// stored times, which can be finer than the milliseconds shown.
    private func commit() {
        guard let input = draft.input, input == model.browsingURL else { return }
        let shown = (stored.map { $0.start == 0 ? "" : VideoRange.display($0.start) } ?? "", stored?.end.map(VideoRange.display) ?? "")
        guard (draft.start, draft.end) != shown else { issue = nil; return }
        func seconds(_ text: String, _ name: String) throws -> Double? {
            text.allSatisfy(\.isWhitespace) ? nil : try VideoRange.parse(text, field: name)
        }
        do {
            apply(VideoRange(start: try seconds(draft.start, "起点") ?? 0, end: try seconds(draft.end, "终点")))
        } catch {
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

    private func apply(_ range: VideoRange?) {
        guard let input = model.browsingURL else { return }
        if let range, !range.isWholeVideo, let reason = range.issue(forDuration: model.browsingVideoDuration ?? .infinity) {
            issue = reason
            return
        }
        model.options.setVideoRange(range, for: input)
        showStored()
    }
}
