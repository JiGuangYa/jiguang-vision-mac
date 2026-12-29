import Combine
import Foundation
import JiGuangVisionCore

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

    @Published private(set) var timing: ProcessingTimeEstimate.Snapshot?
    private var clock: ProcessingTimeEstimate?
    private var timingTask: Task<Void, Never>?

    func beginTiming(estimatedSeconds: Double?) {
        endTiming()
        clock = ProcessingTimeEstimate(start: ProcessInfo.processInfo.systemUptime, estimatedSeconds: estimatedSeconds)
        refreshTiming()
        timingTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                self?.refreshTiming()
            }
        }
    }

    func setPaused(_ paused: Bool) {
        clock?.setPaused(paused, at: ProcessInfo.processInfo.systemUptime)
        refreshTiming()
    }

    func endTiming() {
        timingTask?.cancel()
        timingTask = nil
        clock = nil
        if timing != nil { timing = nil }
    }

    private func refreshTiming() {
        let sample = clock?.sample(progress: progress, at: ProcessInfo.processInfo.systemUptime)
        if timing != sample { timing = sample }
    }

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

    deinit {
        timingTask?.cancel()
        logPublicationTask?.cancel()
    }
}
