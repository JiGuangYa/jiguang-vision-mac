import Foundation

/// Scoped to a run. Previews, unrelated processors, and later batches keep
/// their own policy. Detached workers can capture this value before spawning.
public enum QueueExecutionPolicy: Sendable {
    case standard
    case energySaving

    @TaskLocal public static var current: Self = .standard

    public var priority: TaskPriority { self == .energySaving ? .utility : .userInitiated }
    var ioQoS: DispatchQoS { self == .energySaving ? .utility : .userInitiated }
    var allowsOverlap: Bool { self == .standard }
    public func concurrency(_ normalLimit: Int) -> Int {
        self == .energySaving ? 1 : max(1, normalLimit)
    }

    /// Optional per-run observations at the point work is actually submitted
    /// or completed. No paths, progress messages or media leave the job.
    package enum Stage: String, Sendable {
        case detached, prediction, decode, encode, audit, compress, verify, blend
        case probeWave, sceneWave, auditWave, launch, read, write, retireAnchor, convert, asyncWrite
    }
    package typealias Observer = @Sendable (Stage, Int) -> Void
    @TaskLocal package static var observe: Observer?

    /// Detached image workers must not inherit an executor (in particular
    /// the main actor). Carry only the media policy and its optional probe.
    package static func detached<T: Sendable>(
        priority: TaskPriority = .userInitiated, operation: @escaping @Sendable () async throws -> T
    ) -> Task<T, Error> {
        let policy = current, observer = observe
        return Task.detached(priority: policy == .energySaving ? .utility : priority) {
            try await $current.withValue(policy) {
                try await $observe.withValue(observer) {
                    observer?(.detached, 1)
                    return try await operation()
                }
            }
        }
    }

    /// The queue admits one image at a time on all systems. On newer macOS,
    /// structured children (including frame analysis tasks) additionally
    /// share a serial utility executor. Asynchronous I/O can still suspend.
    package func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        guard self == .energySaving else { return try await Self.$current.withValue(self) { try await operation() } }
        // Awaiting a lower-priority task's value from the UI escalates it.
        // A utility waiter forwards the result without that priority donation.
        // Cancellation still joins the worker before the queue is sealed.
        let worker = Task(priority: .utility) {
            try await Self.$current.withValue(self) {
                try Task.checkCancellation()
                if #available(macOS 15.4, *) {
                    let executor = DispatchQueue(label: "JiGuang.Queue.EnergySaving", qos: .utility)
                    return try await withTaskExecutorPreference(executor, operation: operation)
                }
                return try await operation()
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task.detached(priority: .utility) {
                    continuation.resume(with: await worker.result)
                }
            }
        } onCancel: {
            worker.cancel()
        }
    }
}
