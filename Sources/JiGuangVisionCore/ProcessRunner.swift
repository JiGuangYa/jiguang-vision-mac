import Foundation

private let outputTruncationPrefix = "[已省略此前 "

final class LockedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int?
    private var storage = Data()
    private var omittedByteCount = 0

    init(maximumBytes: Int?) {
        self.maximumBytes = maximumBytes.map { max(0, $0) }
    }

    func append(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }

        guard let maximumBytes else {
            storage.append(data)
            return
        }
        guard maximumBytes > 0 else {
            omittedByteCount += data.count
            return
        }

        let trimThreshold = maximumBytes <= Int.max / 2 ? maximumBytes * 2 : Int.max
        if data.count >= trimThreshold {
            omittedByteCount += storage.count + data.count - maximumBytes
            storage = Data(data.suffix(maximumBytes))
            return
        }
        storage.append(data)
        if storage.count > trimThreshold {
            let bytesToRemove = storage.count - maximumBytes
            storage = Data(storage.suffix(maximumBytes))
            omittedByteCount += bytesToRemove
        }
    }

    var value: String {
        lock.lock()
        defer { lock.unlock() }

        var captured = storage
        var omitted = omittedByteCount
        if let maximumBytes, captured.count > maximumBytes {
            let bytesToRemove = captured.count - maximumBytes
            captured = Data(captured.suffix(maximumBytes))
            omitted += bytesToRemove
        }
        let text = String(decoding: captured, as: UTF8.self)
        guard omitted > 0 else { return text }
        return "\(outputTruncationPrefix)\(omitted) 字节进程输出]\n" + text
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
    public static let maximumDiagnosticOutputBytes = 1_048_576

    /// Bounded captures begin with an omission notice when earlier bytes were
    /// discarded. Streaming callbacks still receive every chunk.
    public static func capturedOutputWasTruncated(_ output: String) -> Bool {
        output.hasPrefix(outputTruncationPrefix)
    }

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

    /// Runs one child process. A nil limit preserves complete output for small
    /// structured responses; long-running media jobs pass the diagnostic limit
    /// so only the most relevant tail remains resident.
    @discardableResult
    public func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        maximumCapturedOutputBytes: Int? = nil,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                let pipe = Pipe()
                let output = LockedOutput(maximumBytes: maximumCapturedOutputBytes)
                let gate = CompletionGate()
                let readLock = NSLock()
                let consume: @Sendable (Data) -> Void = { data in
                    output.append(data)
                    if let onOutput {
                        onOutput(String(decoding: data, as: UTF8.self))
                    }
                }

                process.executableURL = executable
                process.arguments = arguments
                process.currentDirectoryURL = currentDirectory
                process.standardOutput = pipe
                process.standardError = pipe
                process.environment = processEnvironment()

                pipe.fileHandleForReading.readabilityHandler = { handle in
                    readLock.lock()
                    defer { readLock.unlock() }
                    autoreleasepool {
                        guard let data = try? handle.read(upToCount: 65_536),
                              !data.isEmpty else { return }
                        consume(data)
                    }
                }

                process.terminationHandler = { [weak self] finished in
                    pipe.fileHandleForReading.readabilityHandler = nil
                    readLock.lock()
                    while true {
                        let consumed = autoreleasepool { () -> Bool in
                            guard let data = try? pipe.fileHandleForReading.read(upToCount: 65_536),
                                  !data.isEmpty else { return false }
                            consume(data)
                            return true
                        }
                        if !consumed { break }
                    }
                    readLock.unlock()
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
                    try Task.checkCancellation()
                    try process.run()
                    if Task.isCancelled { cancel() }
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
