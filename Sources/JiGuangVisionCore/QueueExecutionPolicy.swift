import Foundation

/// Scoped to a run. Previews, unrelated processors, and later batches keep
/// their own policy. Detached workers can capture this value before spawning.
public enum QueueExecutionPolicy: Sendable {
    case standard
    case energySaving

    @TaskLocal public static var current: Self = .standard

    public var priority: TaskPriority { self == .energySaving ? .utility : .userInitiated }
    public func concurrency(_ normalLimit: Int) -> Int {
        self == .energySaving ? 1 : max(1, normalLimit)
    }

    /// The queue admits one image at a time on all systems. On newer macOS,
    /// structured children (including frame analysis tasks) additionally
    /// share a serial utility executor. Asynchronous I/O can still suspend.
    package func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async rethrows -> T {
        try await Self.$current.withValue(self) {
            if self == .energySaving, #available(macOS 15.4, *) {
                let executor = DispatchQueue(label: "JiGuang.Queue.EnergySaving", qos: .utility)
                return try await withTaskExecutorPreference(executor, operation: operation)
            }
            return try await operation()
        }
    }
}
