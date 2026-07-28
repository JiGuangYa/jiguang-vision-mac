import Foundation

final class LockedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""

    func append(_ text: String) {
        lock.lock()
        storage.append(text)
        lock.unlock()
    }

    var value: String {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

final class CompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

public final class ProcessRunner: @unchecked Sendable {
    private let stateLock = NSLock()
    private var activeProcess: Process?
    private var activeProcessWasCancelled = false

    public init() {}

    public func cancel() {
        stateLock.lock()
        let process = activeProcess
        if process != nil { activeProcessWasCancelled = true }
        stateLock.unlock()
        if let process, process.isRunning {
            process.terminate()
        }
    }

    @discardableResult
    public func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        onOutput: @escaping @Sendable (String) -> Void = { _ in }
    ) async throws -> String {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                let pipe = Pipe()
                let output = LockedOutput()
                let gate = CompletionGate()

                process.executableURL = executable
                process.arguments = arguments
                process.currentDirectoryURL = currentDirectory
                process.standardOutput = pipe
                process.standardError = pipe
                process.environment = processEnvironment()

                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    guard !data.isEmpty else { return }
                    let text = String(decoding: data, as: UTF8.self)
                    output.append(text)
                    onOutput(text)
                }

                process.terminationHandler = { [weak self] finished in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    let remaining = pipe.fileHandleForReading.readDataToEndOfFile()
                    if !remaining.isEmpty {
                        let text = String(decoding: remaining, as: UTF8.self)
                        output.append(text)
                        onOutput(text)
                    }
                    self?.stateLock.lock()
                    let wasCancelled = self?.activeProcessWasCancelled ?? false
                    if self?.activeProcess === finished { self?.activeProcess = nil }
                    self?.activeProcessWasCancelled = false
                    self?.stateLock.unlock()

                    guard gate.claim() else { return }
                    if wasCancelled {
                        continuation.resume(throwing: ProcessorError.cancelled)
                    } else if finished.terminationStatus == 0 {
                        continuation.resume(returning: output.value)
                    } else {
                        let command = ([executable.path] + arguments).map(Self.shellQuoted).joined(separator: " ")
                        continuation.resume(throwing: ProcessorError.processFailed(
                            command: command,
                            code: finished.terminationStatus,
                            output: output.value
                        ))
                    }
                }

                do {
                    stateLock.lock()
                    activeProcess = process
                    activeProcessWasCancelled = false
                    stateLock.unlock()
                    try process.run()
                } catch {
                    stateLock.lock()
                    if activeProcess === process { activeProcess = nil }
                    stateLock.unlock()
                    pipe.fileHandleForReading.readabilityHandler = nil
                    if gate.claim() { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { [weak self] in
            self?.cancel()
        })
    }

    private func processEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let additions = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]
        let existing = environment["PATH"] ?? ""
        environment["PATH"] = (additions + [existing]).joined(separator: ":")
        environment["LC_ALL"] = "en_US.UTF-8"
        return environment
    }

    private static func shellQuoted(_ value: String) -> String {
        if value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil && !value.contains("'") { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
