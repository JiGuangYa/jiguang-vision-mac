import Darwin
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

/// Streaming callbacks receive whole lines. Pipe reads return whatever the
/// child has written so far, which can end inside a progress line or a
/// multi-byte UTF-8 character; the incomplete tail waits for the next read.
final class StreamingLineBuffer: @unchecked Sendable {
    static let maximumPendingBytes = 65_536

    private var pending = Data()

    /// Returns the text through the last line terminator. A terminator-free
    /// run longer than the bound is released as-is so memory stays bounded.
    func append(_ data: Data) -> String? {
        pending.append(data)
        if let lastTerminator = pending.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
            let complete = Data(pending[...lastTerminator])
            pending = Data(pending[pending.index(after: lastTerminator)...])
            return String(decoding: complete, as: UTF8.self)
        }
        return pending.count > Self.maximumPendingBytes ? flush() : nil
    }

    func flush() -> String? {
        guard !pending.isEmpty else { return nil }
        defer { pending = Data() }
        return String(decoding: pending, as: UTF8.self)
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

private final class ProcessRunToken: @unchecked Sendable {
    private let completionLock = NSLock()
    private var didExit = false
    private var exitWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForExit() async {
        await withCheckedContinuation { continuation in
            completionLock.lock()
            if didExit {
                completionLock.unlock()
                continuation.resume()
            } else {
                exitWaiters.append(continuation)
                completionLock.unlock()
            }
        }
    }

    func signalExit() {
        completionLock.lock()
        guard !didExit else {
            completionLock.unlock()
            return
        }
        didExit = true
        let waiters = exitWaiters
        exitWaiters.removeAll(keepingCapacity: false)
        completionLock.unlock()
        waiters.forEach { $0.resume() }
    }
}

public final class ProcessRunner: @unchecked Sendable {
    public static let maximumDiagnosticOutputBytes = 1_048_576
    public static let defaultCancellationEscalationDelay: TimeInterval = 0.35

    /// Bounded captures begin with an omission notice when earlier bytes were
    /// discarded. Streaming callbacks still receive every chunk.
    public static func capturedOutputWasTruncated(_ output: String) -> Bool {
        output.hasPrefix(outputTruncationPrefix)
    }

    private let stateLock = NSLock()
    private let cancellationEscalationDelay: TimeInterval
    private var activeProcess: Process?
    private var activeProcessToken: ProcessRunToken?
    private var activeProcessWasCancelled = false
    private var activeProcessHasScheduledEscalation = false
    private var pauseRequested = false
    private var activeProcessIsPaused = false
    private var activeProcessGroupID: pid_t = 0
    private var pauseWatchdog: Process?
    private var pauseWatchdogWriter: FileHandle?

    public init(cancellationEscalationDelay: TimeInterval = ProcessRunner.defaultCancellationEscalationDelay) {
        self.cancellationEscalationDelay = cancellationEscalationDelay.isFinite
            ? max(0, cancellationEscalationDelay)
            : ProcessRunner.defaultCancellationEscalationDelay
    }

    /// Parallel media workers need independent process state while preserving
    /// the caller's cancellation escalation policy.
    public func makeIndependentRunner() -> ProcessRunner {
        ProcessRunner(cancellationEscalationDelay: cancellationEscalationDelay)
    }

    public func cancel() {
        guard let (process, token) = requestCancellation() else { return }
        terminateCancelledProcess(process, token: token)
    }

    /// Suspends the active process group. A group is used so ffmpeg/decoder
    /// children stop together with the tool that Process launched. The call is
    /// idempotent and returns false when there is no live child.
    @discardableResult
    public func pause() -> Bool {
        stateLock.lock()
        pauseRequested = true
        guard let process = activeProcess, activeProcessToken != nil, process.isRunning else {
            stateLock.unlock()
            return true
        }
        activeProcessIsPaused = signalActiveProcessLocked(SIGSTOP)
        if activeProcessIsPaused { startPauseWatchdogLocked() }
        stateLock.unlock()
        return activeProcessIsPaused
    }

    /// Resumes a process group previously paused by `pause`.
    @discardableResult
    public func resume() -> Bool {
        stateLock.lock()
        pauseRequested = false
        guard let process = activeProcess, process.isRunning else {
            activeProcessIsPaused = false
            stateLock.unlock()
            return false
        }
        let resumed = signalActiveProcessLocked(SIGCONT)
        activeProcessIsPaused = false
        stopPauseWatchdogLocked()
        stateLock.unlock()
        return resumed
    }

    public var isPaused: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return activeProcessIsPaused
    }

    /// Requests cancellation and keeps the caller alive through the bounded
    /// graceful-termination window. If SIGTERM is ignored, the existing
    /// escalation path sends SIGKILL; this method returns only after the exact
    /// run token's termination handler (or launch-failure path) confirms that
    /// the child is no longer active. Waiting is intentionally not shortened by
    /// cancellation of the calling task, because application shutdown must not
    /// leave the external tool orphaned.
    public func cancelAndWait() async {
        guard let (process, token) = requestCancellation() else { return }
        terminateCancelledProcess(process, token: token)
        await token.waitForExit()
    }

    /// Runs one child process. A nil limit preserves complete output for small
    /// structured responses; long-running media jobs pass the diagnostic limit
    /// so only the most relevant tail remains resident. With
    /// `separatesStandardError`, the returned text and `onOutput` carry stdout
    /// alone and stderr is kept only for failure diagnostics, so structured
    /// output such as ffprobe JSON is never interleaved with decoder warnings.
    @discardableResult
    public func run(
        executable: URL,
        arguments: [String],
        currentDirectory: URL? = nil,
        maximumCapturedOutputBytes: Int? = nil,
        separatesStandardError: Bool = false,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                let pipe = Pipe()
                let output = LockedOutput(maximumBytes: maximumCapturedOutputBytes)
                let errorPipe = separatesStandardError ? Pipe() : nil
                let errorOutput = LockedOutput(maximumBytes: Self.maximumDiagnosticOutputBytes)
                let gate = CompletionGate()
                let readLock = NSLock()
                let runToken = ProcessRunToken()
                let lineBuffer = StreamingLineBuffer()
                let consume: @Sendable (Data) -> Void = { data in
                    output.append(data)
                    if let onOutput, let text = lineBuffer.append(data) {
                        onOutput(text)
                    }
                }
                var streams: [(handle: FileHandle, consume: @Sendable (Data) -> Void)] = [
                    (handle: pipe.fileHandleForReading, consume: consume),
                ]
                if let errorPipe {
                    streams.append((handle: errorPipe.fileHandleForReading, consume: { data in errorOutput.append(data) }))
                }
                let pipeStreams = streams

                let effectiveArguments = QueueExecutionPolicy.current.configure(process, executable: executable, arguments: arguments)
                process.currentDirectoryURL = currentDirectory
                process.standardOutput = pipe
                process.standardError = errorPipe ?? pipe
                // Media tools are never interactive. Inheriting a controlling
                // terminal can stop a background child with SIGTTIN when it
                // probes stdin, leaving the GUI apparently frozen until kill.
                process.standardInput = FileHandle.nullDevice
                process.environment = processEnvironment()

                for stream in pipeStreams {
                    let consume = stream.consume
                    stream.handle.readabilityHandler = { handle in
                        readLock.lock()
                        defer { readLock.unlock() }
                        autoreleasepool {
                            // FileHandle.read(upToCount:) on a pipe waits until the
                            // whole count arrives or the child exits, which held
                            // progress lines back for entire stages.
                            guard let data = Self.readAvailableBytes(from: handle) else {
                                handle.readabilityHandler = nil
                                return
                            }
                            consume(data)
                        }
                    }
                }

                process.terminationHandler = { [weak self] finished in
                    pipeStreams.forEach { $0.handle.readabilityHandler = nil }
                    readLock.lock()
                    for stream in pipeStreams {
                        while true {
                            let consumed = autoreleasepool { () -> Bool in
                                guard let data = try? stream.handle.read(upToCount: 65_536),
                                      !data.isEmpty else { return false }
                                stream.consume(data)
                                return true
                            }
                            if !consumed { break }
                        }
                    }
                    if let onOutput, let tail = lineBuffer.flush() {
                        onOutput(tail)
                    }
                    readLock.unlock()
                    self?.stateLock.lock()
                    let isActiveRun = self?.activeProcess === finished
                        && self?.activeProcessToken === runToken
                    let wasCancelled = isActiveRun && (self?.activeProcessWasCancelled ?? false)
                    if isActiveRun {
                        self?.stopPauseWatchdogLocked()
                        self?.activeProcess = nil
                        self?.activeProcessToken = nil
                        self?.activeProcessWasCancelled = false
                        self?.activeProcessHasScheduledEscalation = false
                        self?.activeProcessIsPaused = false
                        self?.activeProcessGroupID = 0
                    }
                    self?.stateLock.unlock()
                    runToken.signalExit()

                    guard gate.claim() else { return }
                    if wasCancelled {
                        continuation.resume(throwing: ProcessorError.cancelled)
                    } else if finished.terminationStatus == 0 {
                        continuation.resume(returning: output.value)
                    } else {
                        let command = ([executable.path] + effectiveArguments).map(Self.shellQuoted).joined(separator: " ")
                        continuation.resume(throwing: ProcessorError.processFailed(
                            command: command,
                            code: finished.terminationStatus,
                            output: [output.value, errorOutput.value]
                                .filter { !$0.isEmpty }
                                .joined(separator: "\n")
                        ))
                    }
                }

                do {
                    stateLock.lock()
                    activeProcess = process
                    activeProcessToken = runToken
                    activeProcessWasCancelled = false
                    activeProcessHasScheduledEscalation = false
                    activeProcessIsPaused = pauseRequested
                    activeProcessGroupID = 0
                    stateLock.unlock()
                    try Task.checkCancellation()
                    try process.run()
                    stateLock.lock()
                    let identifier = process.processIdentifier
                    let group = Darwin.getpgid(identifier)
                    activeProcessGroupID = group == identifier ? group : 0
                    if pauseRequested {
                        activeProcessIsPaused = signalActiveProcessLocked(SIGSTOP)
                        if activeProcessIsPaused { startPauseWatchdogLocked() }
                    }
                    let cancellationRequested = activeProcess === process
                        && activeProcessToken === runToken
                        && activeProcessWasCancelled
                    stateLock.unlock()
                    if Task.isCancelled {
                        cancel()
                    } else if cancellationRequested {
                        terminateCancelledProcess(process, token: runToken)
                    }
                } catch {
                    stateLock.lock()
                    if activeProcess === process, activeProcessToken === runToken {
                        stopPauseWatchdogLocked()
                        activeProcess = nil
                        activeProcessToken = nil
                        activeProcessWasCancelled = false
                        activeProcessHasScheduledEscalation = false
                        activeProcessIsPaused = false
                        activeProcessGroupID = 0
                    }
                    stateLock.unlock()
                    pipeStreams.forEach { $0.handle.readabilityHandler = nil }
                    runToken.signalExit()
                    if gate.claim() { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { [weak self] in
            self?.cancel()
        })
    }

    private func requestCancellation() -> (Process, ProcessRunToken)? {
        stateLock.lock()
        guard let process = activeProcess,
              let token = activeProcessToken else {
            pauseRequested = false
            stateLock.unlock()
            return nil
        }
        activeProcessWasCancelled = true
        pauseRequested = false
        stateLock.unlock()
        return (process, token)
    }

    private func signalActiveProcessLocked(_ signal: Int32) -> Bool {
        guard let process = activeProcess, process.isRunning else { return false }
        let pid = process.processIdentifier
        guard pid > 0 else { return false }
        if activeProcessGroupID == pid {
            return Darwin.kill(-pid, signal) == 0
        }
        return Darwin.kill(pid, signal) == 0
    }

    private func startPauseWatchdogLocked() {
        guard pauseWatchdog == nil, activeProcessGroupID > 0 else { return }
        let pipe = Pipe()
        let watchdog = Process()
        watchdog.executableURL = URL(fileURLWithPath: "/bin/sh")
        watchdog.arguments = [
            "-c",
            "if IFS= read -r _; then exit 0; else kill -CONT -- \"-$1\" 2>/dev/null; kill -KILL -- \"-$1\" 2>/dev/null; fi",
            "jgv-pause-watchdog",
            String(activeProcessGroupID),
        ]
        watchdog.standardInput = pipe
        watchdog.standardOutput = FileHandle.nullDevice
        watchdog.standardError = FileHandle.nullDevice
        do {
            try watchdog.run()
            pauseWatchdog = watchdog
            // Ending the pause must not raise SIGPIPE if the watchdog is gone.
            _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            pauseWatchdogWriter = pipe.fileHandleForWriting
        } catch {
            pauseWatchdog = nil
            pauseWatchdogWriter = nil
        }
    }

    private func stopPauseWatchdogLocked() {
        if let writer = pauseWatchdogWriter {
            try? writer.write(contentsOf: Data("done\n".utf8))
            try? writer.close()
        }
        pauseWatchdogWriter = nil
        if let watchdog = pauseWatchdog, watchdog.isRunning { watchdog.terminate() }
        pauseWatchdog = nil
    }

    private func terminateCancelledProcess(_ process: Process, token: ProcessRunToken) {
        stateLock.lock()
        guard activeProcess === process,
              activeProcessToken === token,
              activeProcessWasCancelled,
              process.isRunning else {
            stateLock.unlock()
            return
        }

        let processIdentifier = process.processIdentifier
        // SIGTERM does not wake a stopped process. Continue first, then signal
        // the entire group so cancellation while paused cannot leave a child.
        if activeProcessIsPaused { _ = signalActiveProcessLocked(SIGCONT); activeProcessIsPaused = false }
        stopPauseWatchdogLocked()
        _ = signalActiveProcessLocked(SIGTERM)
        process.terminate()
        let shouldScheduleEscalation = processIdentifier > 0 && !activeProcessHasScheduledEscalation
        if shouldScheduleEscalation { activeProcessHasScheduledEscalation = true }
        stateLock.unlock()

        guard shouldScheduleEscalation else { return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + cancellationEscalationDelay
        ) { [weak self, weak process] in
            guard let self, let process else { return }
            self.forceTerminateIfStillActive(process, token: token, processIdentifier: processIdentifier)
        }
    }

    private func forceTerminateIfStillActive(
        _ process: Process,
        token: ProcessRunToken,
        processIdentifier: pid_t
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard activeProcess === process,
              activeProcessToken === token,
              activeProcessWasCancelled,
              process.isRunning,
              process.processIdentifier == processIdentifier else { return }
        _ = signalActiveProcessLocked(SIGKILL)
    }

    /// Returns the bytes already buffered in the pipe without waiting for more,
    /// or nil at end of file (or on an unrecoverable read error).
    private static func readAvailableBytes(from handle: FileHandle) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count > 0 { return Data(buffer[..<count]) }
            if count == 0 { return nil }
            switch errno {
            case EINTR: continue
            case EAGAIN: return Data()
            default: return nil
            }
        }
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
