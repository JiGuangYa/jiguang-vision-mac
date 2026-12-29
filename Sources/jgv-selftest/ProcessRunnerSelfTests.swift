import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runProcessRunnerTests(into failures: inout [String]) async {
        let boundedOutput = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: [String(repeating: "z", count: 4_096)],
            maximumCapturedOutputBytes: 128
        )
        check(
            boundedOutput.map(ProcessRunner.capturedOutputWasTruncated) == true
                && boundedOutput?.hasSuffix(String(repeating: "z", count: 128)) == true,
            "外部进程诊断输出有界并保留末尾",
            into: &failures
        )
        let detachedStandardInput = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "if IFS= read -r _; then exit 9; else printf closed; fi"]
        )
        check(
            detachedStandardInput == "closed",
            "外部媒体工具使用关闭的标准输入且不会被控制终端挂起",
            into: &failures
        )
        let cancellationStarted = Date()
        let cancellationTask = Task {
            try await ProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"]
            )
        }
        cancellationTask.cancel()
        let cancellationWasImmediate: Bool
        do {
            _ = try await cancellationTask.value
            cancellationWasImmediate = false
        } catch {
            cancellationWasImmediate = Date().timeIntervalSince(cancellationStarted) < 2
        }
        check(cancellationWasImmediate, "启动窗口取消不会继续运行子进程", into: &failures)

        let prePauseReady = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-pre-pause-\(UUID())")
        let prePauseRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let prePauseRequested = prePauseRunner.pause()
        let prePauseTask = Task {
            try await prePauseRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf '%d' \"$$\" > \"$1\"; exec /bin/sleep 30", "jgv-selftest", prePauseReady.path]
            )
        }
        _ = await waitForFile(at: prePauseReady, timeout: 2)
        try? await Task.sleep(for: .milliseconds(80))
        let prePauseHeld = prePauseRunner.isPaused
        _ = prePauseRunner.resume()
        let prePauseResumed = await waitForFile(at: prePauseReady, timeout: 2)
        await prePauseRunner.cancelAndWait()
        _ = try? await prePauseTask.value
        check(
            prePauseRequested && prePauseHeld && prePauseResumed,
            "检查点竞态：启动前请求暂停会在新进程启动后立即 SIGSTOP",
            into: &failures
        )

        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("jgv-process-runner-\(UUID())", isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            failures.append("创建进程自检目录：\(error.localizedDescription)")
            return
        }
        defer {
            do { try manager.removeItem(at: directory) }
            catch { failures.append("清理进程自检目录：\(error.localizedDescription)") }
        }

        let stubbornReady = directory.appendingPathComponent("jgv-stubborn-ready-\(UUID())")
        let shutdownPIDFile = directory.appendingPathComponent("jgv-shutdown-pid-\(UUID())")
        let firstProcessReady = directory.appendingPathComponent("jgv-reuse-ready-\(UUID())")
        let liveOutputRelease = directory.appendingPathComponent("jgv-live-output-\(UUID())")
        let markers = [stubbornReady, shutdownPIDFile, firstProcessReady, liveOutputRelease]
        check(directory.deletingLastPathComponent() == manager.temporaryDirectory
              && markers.allSatisfy { $0.deletingLastPathComponent() == directory },
              "进程自检的四类标记文件都在临时目录的子目录内", into: &failures)

        let stubbornRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let stubbornTask = Task {
            try await stubbornRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "trap '' TERM; printf ready > \"$1\"; exec /bin/sleep 30",
                    "jgv-selftest",
                    stubbornReady.path,
                ]
            )
        }
        let stubbornProcessStarted = await waitForFile(at: stubbornReady, timeout: 2)
        let stubbornCancellationStarted = Date()
        stubbornRunner.cancel()
        let stubbornProcessWasCancelled: Bool
        do {
            _ = try await stubbornTask.value
            stubbornProcessWasCancelled = false
        } catch ProcessorError.cancelled {
            stubbornProcessWasCancelled = true
        } catch {
            stubbornProcessWasCancelled = false
        }
        check(
            stubbornProcessStarted
                && stubbornProcessWasCancelled
                && Date().timeIntervalSince(stubbornCancellationStarted) < 1.5,
            "忽略温和信号的外部进程会在宽限期后强制取消",
            into: &failures
        )

        let shutdownRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let shutdownTask = Task {
            try await shutdownRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "trap '' TERM; printf '%d' \"$$\" > \"$1\"; exec /bin/sleep 30",
                    "jgv-selftest",
                    shutdownPIDFile.path,
                ]
            )
        }
        let shutdownProcessStarted = await waitForFile(at: shutdownPIDFile, timeout: 2)
        let shutdownPID = (try? String(contentsOf: shutdownPIDFile, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let shutdownStarted = Date()
        await shutdownRunner.cancelAndWait()
        let shutdownProcessIsGone: Bool
        if let shutdownPID, shutdownPID > 1 {
            errno = 0
            shutdownProcessIsGone = Darwin.kill(shutdownPID, 0) == -1 && errno == ESRCH
        } else {
            shutdownProcessIsGone = false
        }
        let shutdownTaskWasCancelled: Bool
        do {
            _ = try await shutdownTask.value
            shutdownTaskWasCancelled = false
        } catch ProcessorError.cancelled {
            shutdownTaskWasCancelled = true
        } catch {
            shutdownTaskWasCancelled = false
        }
        check(
            shutdownProcessStarted
                && shutdownProcessIsGone
                && shutdownTaskWasCancelled
                && Date().timeIntervalSince(shutdownStarted) < 1.5,
            "可等待取消在返回前确认忽略 SIGTERM 的子进程已经退出",
            into: &failures
        )

        let reuseRunner = ProcessRunner(cancellationEscalationDelay: 0.15)
        let firstProcessTask = Task {
            try await reuseRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: [
                    "-c",
                    "printf ready > \"$1\"; exec /bin/sleep 30",
                    "jgv-selftest",
                    firstProcessReady.path,
                ]
            )
        }
        let firstProcessStarted = await waitForFile(at: firstProcessReady, timeout: 2)
        reuseRunner.cancel()
        let firstProcessWasCancelled: Bool
        do {
            _ = try await firstProcessTask.value
            firstProcessWasCancelled = false
        } catch ProcessorError.cancelled {
            firstProcessWasCancelled = true
        } catch {
            firstProcessWasCancelled = false
        }
        let nextProcessCompleted = (try? await reuseRunner.run(
            executable: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["0.3"]
        )) != nil
        check(
            firstProcessStarted && firstProcessWasCancelled && nextProcessCompleted,
            "上一进程的延迟强制终止不会误伤下一任务",
            into: &failures
        )

        // The child waits for the parent to react to its first line. If output
        // were held until a 64 KiB read completed, the reply could never come.
        let liveOutput = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "printf 'first\\n'; i=0; while [ ! -e \"$1\" ] && [ $i -lt 100 ]; do sleep 0.05; i=$((i+1)); done; "
                    + "if [ -e \"$1\" ]; then printf 'released\\n'; else printf 'timeout\\n'; fi",
                "jgv-selftest",
                liveOutputRelease.path,
            ],
            onOutput: { text in
                if text.contains("first") {
                    FileManager.default.createFile(atPath: liveOutputRelease.path, contents: Data())
                }
            }
        )
        check(
            liveOutput?.contains("released") == true,
            "外部进程输出逐行实时送达，不会等满 64 KiB 或进程退出",
            into: &failures
        )

        let splitOutput = OutputChunkRecorder()
        _ = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: [
                "-c",
                "printf '50.0'; sleep 0.2; printf '0%%\\n\\344\\270'; sleep 0.2; printf '\\255\\ntail'",
            ],
            onOutput: { splitOutput.append($0) }
        )
        let splitChunks = splitOutput.chunks
        check(
            splitChunks.joined() == "50.00%\n中\ntail"
                && splitChunks.dropLast().allSatisfy { $0.hasSuffix("\n") }
                && splitChunks.last == "tail"
                && !splitChunks.joined().contains("\u{FFFD}"),
            "分次写出的进度行与 UTF-8 字符按完整行送达，末尾无换行文本也会送达",
            into: &failures
        )

        let pausePIDFile = directory.appendingPathComponent("jgv-pause-pid-\(UUID())")
        let pauseRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let pauseTask = Task {
            try await pauseRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf '%d' \"$$\" > \"$1\"; exec /bin/sleep 30", "jgv-selftest", pausePIDFile.path]
            )
        }
        let pauseStarted = await waitForFile(at: pausePIDFile, timeout: 2)
        let pausePID = (try? String(contentsOf: pausePIDFile, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let pauseRequested = pauseRunner.pause()
        let pauseState = await stoppedState(pausePID)
        let resumed = pauseRunner.resume()
        await pauseRunner.cancelAndWait()
        _ = try? await pauseTask.value
        check(
            pauseStarted && pauseRequested && resumed && pauseState.contains("T"),
            "外部进程暂停后呈 T 状态，继续后可结束且不留子进程",
            into: &failures
        )

        let pausedCancelPIDFile = directory.appendingPathComponent("jgv-paused-cancel-pid-\(UUID())")
        let pausedCancelRunner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let pausedCancelTask = Task {
            try await pausedCancelRunner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf '%d' \"$$\" > \"$1\"; exec /bin/sleep 30", "jgv-selftest", pausedCancelPIDFile.path]
            )
        }
        let pausedCancelStarted = await waitForFile(at: pausedCancelPIDFile, timeout: 2)
        let pausedCancelPID = (try? String(contentsOf: pausedCancelPIDFile, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let pausedCancelRequested = pausedCancelRunner.pause()
        let pausedCancelState = await stoppedState(pausedCancelPID)
        await pausedCancelRunner.cancelAndWait()
        _ = try? await pausedCancelTask.value
        let pausedCancelGone = pausedCancelPID.map { pid in
            errno = 0
            return Darwin.kill(pid, 0) == -1 && errno == ESRCH
        } ?? false
        print("JGV_PAUSE_CANCEL_PS state=\(pausedCancelState.trimmingCharacters(in: .whitespacesAndNewlines)) gone=\(pausedCancelGone)")
        check(
            pausedCancelStarted && pausedCancelRequested && pausedCancelState.contains("T") && pausedCancelGone,
            "暂停状态取消先唤醒再终止，正常退出路径无孤儿",
            into: &failures
        )

        // ffprobe prints decoder warnings for lightly damaged media that it
        // still decodes; they must not land inside the JSON it returns.
        let separatedOutput = try? await ProcessRunner().run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '{\"streams\":['; printf 'error while decoding MB\\n' >&2; printf ']}\\n'"],
            separatesStandardError: true
        )
        var separatedFailureOutput: String?
        do {
            _ = try await ProcessRunner().run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf 'partial'; printf 'Invalid data found\\n' >&2; exit 3"],
                separatesStandardError: true
            )
        } catch ProcessorError.processFailed(_, _, let output) {
            separatedFailureOutput = output
        } catch {}
        check(
            separatedOutput == "{\"streams\":[]}\n"
                && separatedFailureOutput?.contains("partial") == true
                && separatedFailureOutput?.contains("Invalid data found") == true,
            "结构化输出与 stderr 分离，失败诊断仍保留 stderr",
            into: &failures
        )
    }

    private static func waitForFile(at url: URL, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: url.path) { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Sending SIGSTOP succeeds before the kernel has necessarily exposed
    /// the stopped state to ps, particularly under concurrent build load.
    private static func stoppedState(_ pid: pid_t?) async -> String {
        guard let pid else { return "" }
        let deadline = ContinuousClock.now + .seconds(1)
        var state = processState(pid)
        while !state.contains("T"), !state.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            state = processState(pid)
        }
        return state
    }

    private static func processState(_ pid: pid_t) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "stat=", "-p", "\(pid)"]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        } catch { return "" }
    }

    static func runPauseParentDeathChild(marker: URL) async {
        let runner = ProcessRunner(cancellationEscalationDelay: 0.1)
        let ready = marker.appendingPathExtension("ready")
        let task = Task {
            try await runner.run(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "printf '%d' \"$$\" > \"$1\"; exec /bin/sleep 30", "jgv-selftest", ready.path]
            )
        }
        guard await waitForFile(at: ready, timeout: 2),
              let pid = (try? String(contentsOf: ready, encoding: .utf8)).flatMap({ pid_t($0) }) else {
            exit(2)
        }
        _ = runner.pause()
        try? Data("\(pid)".utf8).write(to: marker, options: .atomic)
        try? await Task.sleep(for: .seconds(30))
        _ = try? await task.value
    }

    static func runPauseParentDeathSelfTest(into failures: inout [String]) async {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-parent-death-\(UUID())")
        defer {
            try? FileManager.default.removeItem(at: marker)
            try? FileManager.default.removeItem(at: marker.appendingPathExtension("ready"))
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--pause-parent-child", marker.path]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do { try child.run() } catch {
            failures.append("父进程 SIGKILL 夹具启动：\(error.localizedDescription)")
            return
        }
        guard await waitForFile(at: marker, timeout: 3),
              let toolPID = (try? String(contentsOf: marker, encoding: .utf8)).flatMap({ pid_t($0) }) else {
            if child.isRunning { _ = Darwin.kill(child.processIdentifier, SIGKILL) }
            failures.append("父进程 SIGKILL 夹具未写入子进程 PID")
            return
        }
        let childPID = child.processIdentifier
        _ = Darwin.kill(childPID, SIGKILL)
        child.waitUntilExit()
        try? await Task.sleep(for: .milliseconds(800))
        errno = 0
        let gone = Darwin.kill(toolPID, 0) == -1 && errno == ESRCH
        check(gone, "父进程 SIGKILL 后看护收尾暂停子进程且无孤儿", into: &failures)
    }
}

private final class OutputChunkRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ chunk: String) {
        lock.lock()
        storage.append(chunk)
        lock.unlock()
    }

    var chunks: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
