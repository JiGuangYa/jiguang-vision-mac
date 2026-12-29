import Darwin
import Foundation
import JiGuangVisionCore
import os

/// Launch the production queue from the same priority in both modes. Reports
/// belong to a single request even when two queues use the same prediction actor.
struct EnergyPolicyFixture: Decodable, Sendable {
    let inputs: [URL]
    let mode: TaskMode
    let options: ProcessingOptions
    let saving: Bool
    let action: String?

    private struct Sample: Encodable, Sendable {
        let stage: String
        let units: Int
        let saving = QueueExecutionPolicy.current == .energySaving
        let priority = withUnsafeCurrentTask { $0?.priority.rawValue }
        let qos = qos_class_self().rawValue
        let time = ProcessInfo.processInfo.systemUptime
    }

    static func run(_ file: String) async throws {
        let requests = try JSONDecoder().decode([Self].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        guard !requests.isEmpty else { throw ProcessorError.noFrames }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for request in requests {
                // Structured children can retain the self-test driver's
                // default priority. Match the native queue acceptance entry.
                group.addTask {
                    try await Task.detached(priority: .userInitiated) { try await request.execute() }.value
                }
            }
            try await group.waitForAll()
        }
    }

    private func execute() async throws {
        guard let output = options.outputDirectory, !inputs.isEmpty else { throw ProcessorError.noFrames }
        let root = output.deletingLastPathComponent()
        var settings = options
        let segmented = action == "checkpoint" || action == "resume"
        settings.resumeVideoSegments = segmented
        let session = PendingProcessingSession(mode: mode, options: settings, remainingInputs: inputs)
        let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("pending.json"))
        try store.save(session)
        let queue = RunningQueue(session: session, store: store)
        // Exercise the normal segment planner and durable checkpoint with
        // eight real source frames per segment on a small test volume.
        let processor = segmented ? MediaProcessor(runner: ProcessRunner(), generativeProcessor: GenerativeImageProcessor(),
            faithfulInferenceConcurrencyOverride: nil, availableSpaceOverride: { _ in 1_000_000 }) : MediaProcessor()
        let policy: QueueExecutionPolicy = saving ? .energySaving : .standard
        let events = OSAllocatedUnfairLock(initialState: [Sample(stage: "caller", units: 1)])
        @Sendable func record(_ name: String, _ units: Int = 1) {
            events.withLock { $0.append(Sample(stage: name, units: units)) }
        }
        let started = OSAllocatedUnfairLock(initialState: false)
        let expectCancellation = action == "checkpoint" || action == "cancel"
        do {
            let preflight = try processor.preflightQueue(inputs: inputs, locks: session.presetLocks, mode: mode, options: settings)
            let result = try await QueueExecutionPolicy.$observe.withValue({ record($0.rawValue, $1) }) {
                try await processor.processQueue(queue, mode: mode, options: settings, policy: policy, preflight: preflight,
                    encoderFallbackHandler: { _ in record("fallback"); return true }
                ) { update in
                    if update.kind == .completedFile { record("completed") }
                    if action == "checkpoint", update.detail.hasPrefix("分段 2/"), update.detail.hasSuffix("临时帧已释放") {
                        record("checkpoint")
                        processor.cancel()
                    }
                    guard action == "pause" || action == "cancel", update.detail.contains("Core ML · 已处理") else { return }
                    if started.withLock({ previous in defer { previous = true }; return !previous }) {
                        _ = processor.pause()
                        record("paused")
                        // Deliberately independent of the paused executor.
                        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(120)) {
                            record(processor.isPaused ? "held" : "lostPause")
                            if action == "cancel" { processor.cancel() } else { processor.resume() }
                        }
                    } else if processor.isPaused { record("advanced") }
                }
            }
            guard !expectCancellation, result.isCompleteSuccess, result.completions.map(\.input) == inputs,
                  queue.openCount == 0, queue.session.remainingInputs.isEmpty else {
                throw ProcessorError.outputValidationFailed("队列未按预期完成 \(result.failures.map(\.message))")
            }
        } catch ProcessorError.cancelled where expectCancellation {
            record("cancelled")
        }
        guard queue.isSealed, QueueExecutionPolicy.current == .standard else {
            throw ProcessorError.outputValidationFailed("队列未封口或策略泄漏")
        }
        try store.clear()
        let data = try JSONEncoder().encode(events.withLock { $0 })
        try data.write(to: root.appendingPathComponent("events.json"))
    }
}
