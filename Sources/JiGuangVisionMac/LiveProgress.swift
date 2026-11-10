import Combine

@MainActor
final class LiveProgress: ObservableObject {
    @Published var progress = 0.0
    @Published var stage = "等待开始"
    @Published var stageDetail = ""
    var logLines: [String] = [] {
        didSet { scheduleLogPublication() }
    }
    @Published private(set) var displayedLogLines: [String] = []
    @Published var previewStage = ""

    private var lastLogPublication: ContinuousClock.Instant?
    private var logPublicationTask: Task<Void, Never>?

    private func scheduleLogPublication() {
        let now = ContinuousClock.now
        guard !logLines.isEmpty, let lastLogPublication,
              now < lastLogPublication.advanced(by: .milliseconds(250)) else {
            publishLogLines()
            return
        }
        guard logPublicationTask == nil else { return }
        let deadline = lastLogPublication.advanced(by: .milliseconds(250))
        logPublicationTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(until: deadline, tolerance: .zero, clock: .continuous) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.publishLogLines()
        }
    }

    private func publishLogLines() {
        logPublicationTask?.cancel()
        logPublicationTask = nil
        lastLogPublication = .now
        displayedLogLines = logLines
    }

    deinit { logPublicationTask?.cancel() }
}
