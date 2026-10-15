import Darwin
import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runDurabilityTests(into failures: inout [String]) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-durability-selftest-\(UUID().uuidString)", isDirectory: true)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        runAtomicWriteTests(root: root, into: &failures)
        runRecoveryOrderingTests(root: root, into: &failures)
        runLockAndRenameTests(root: root, into: &failures)
        runDiagnosticReportPermissionTests(root: root, into: &failures)
        runInstallerSyncLevelTests(root: root, into: &failures)
    }

    nonisolated private static func isTemporarySync(_ event: DurableFileSystem.Event, prefix: String, level: DurableFileSystem.SyncLevel) -> Bool {
        guard case .synchronize(let path, let eventLevel) = event else { return false }
        return URL(fileURLWithPath: path).lastPathComponent.hasPrefix(prefix) && eventLevel == level
    }

    private static func runAtomicWriteTests(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let directory = root.appendingPathComponent("atomic", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("record.json")
        try? Data("old".utf8).write(to: target)

        let observer = DurableFileSystem.Observer()
        let wrote = DurableFileSystem.$observer.withValue(observer) {
            (try? DurableFileSystem.writeAtomically(Data("new".utf8), to: target, permissions: 0o640)) != nil
        }
        let events = observer.events
        var orderedCorrectly = false
        if events.count == 3,
           isTemporarySync(events[0], prefix: ".jgv-atomic-", level: .barrier),
           case .rename(let from, let to, let flags) = events[1],
           URL(fileURLWithPath: from).lastPathComponent.hasPrefix(".jgv-atomic-"),
           to == target.path, flags == 0,
           events[2] == .synchronize(path: directory.path, level: .full) {
            orderedCorrectly = true
        }
        let mode = ((try? manager.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(
            wrote && orderedCorrectly
                && (try? Data(contentsOf: target)) == Data("new".utf8)
                && mode & 0o777 == 0o640,
            "原子写入先同步临时文件、再 rename、再以 F_FULLFSYNC 同步父目录",
            into: &failures
        )

        let failingSync = DurableFileSystem.Observer { event in
            isTemporarySync(event, prefix: ".jgv-atomic-", level: .barrier) ? EIO : nil
        }
        let failedWrite = DurableFileSystem.$observer.withValue(failingSync) {
            (try? DurableFileSystem.writeAtomically(Data("partial".utf8), to: target)) == nil
        }
        let renamedAnyway = failingSync.events.contains {
            if case .rename = $0 { return true }
            return false
        }
        let residue = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? [])
            .contains { $0.hasPrefix(".jgv-atomic-") }
        check(
            failedWrite && !renamedAnyway && !residue
                && (try? Data(contentsOf: target)) == Data("new".utf8),
            "临时文件同步失败时不 rename，原记录保持不变且无残留",
            into: &failures
        )

        // rename(2) replaces a link at the destination; it never writes through it.
        let victim = directory.appendingPathComponent("victim.txt")
        let linked = directory.appendingPathComponent("linked.json")
        try? Data("victim".utf8).write(to: victim)
        try? manager.createSymbolicLink(at: linked, withDestinationURL: victim)
        try? DurableFileSystem.writeAtomically(Data("replaced".utf8), to: linked)
        var linkedStatus = stat()
        check(
            lstat(linked.path, &linkedStatus) == 0
                && linkedStatus.st_mode & S_IFMT == S_IFREG
                && (try? Data(contentsOf: victim)) == Data("victim".utf8),
            "原子写入替换目标位置的符号链接而不写穿到链接目标",
            into: &failures
        )

        let fullSyncSucceeded = (try? DurableFileSystem.synchronize(target, level: .full)) != nil
            && (try? DurableFileSystem.synchronize(target, level: .barrier)) != nil
            && (try? DurableFileSystem.synchronizeDirectory(directory)) != nil
        check(fullSyncSucceeded, "F_FULLFSYNC 与 F_BARRIERFSYNC 可用于文件和目录", into: &failures)

        check(
            GenerativeModelInstaller.interruptedSystemCallAttemptCountForTest(interruptionCount: 2) == 3,
            "共享 EINTR 重试封装重试直至成功",
            into: &failures
        )
    }

    private static func runRecoveryOrderingTests(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let directory = root.appendingPathComponent("recovery", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = ProcessingSessionStore(fileURL: directory.appendingPathComponent("pending-session.json"))
        let input = directory.appendingPathComponent("input.png")
        let original = PendingProcessingSession(
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [input]
        )
        try? store.save(original)

        // Data.write(.atomic) renamed before syncing. The baseline must now
        // be synced under its temporary name before it replaces the record.
        var updated = original
        updated.markCompleted(input: input, output: directory.appendingPathComponent("output.png"))
        let observer = DurableFileSystem.Observer()
        let saved = DurableFileSystem.$observer.withValue(observer) {
            (try? store.save(updated)) != nil
        }
        let events = observer.events
        let syncIndex = events.firstIndex { isTemporarySync($0, prefix: ".jgv-recovery-baseline-", level: .barrier) }
        let renameIndex = events.firstIndex {
            if case .rename(_, let to, _) = $0 { return to == store.fileURL.path }
            return false
        }
        let parentIndex = events.lastIndex { $0 == .synchronize(path: directory.path, level: .full) }
        var ordered = false
        if let syncIndex, let renameIndex, let parentIndex {
            ordered = syncIndex < renameIndex && renameIndex < parentIndex
        }
        check(
            saved && ordered && (try? store.load()) == updated,
            "恢复记录保存先同步临时文件再 rename，最后完整同步父目录",
            into: &failures
        )

        let failing = DurableFileSystem.Observer { event in
            isTemporarySync(event, prefix: ".jgv-recovery-baseline-", level: .barrier) ? EIO : nil
        }
        var lost = updated
        lost.markCompleted(input: directory.appendingPathComponent("other.png"), output: directory.appendingPathComponent("other-out.png"))
        let failedSave = DurableFileSystem.$observer.withValue(failing) {
            (try? store.save(lost)) == nil
        }
        let residue = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? [])
            .contains { $0.hasPrefix(".jgv-recovery-baseline-") }
        check(
            failedSave && (try? store.load()) == updated && !residue,
            "恢复记录临时文件同步失败时保留上一份完整记录",
            into: &failures
        )

        let appendObserver = DurableFileSystem.Observer()
        let appended = DurableFileSystem.$observer.withValue(appendObserver) {
            (try? store.append([.workDirectory(directory.appendingPathComponent(".jgv-image-a"))], to: original.identifier)) != nil
        }
        let journalFull = appendObserver.events.contains(.synchronize(path: store.journalFileURL.path, level: .full))
        let createdParentSync = appendObserver.events.contains(.synchronize(path: directory.path, level: .full))
        let secondObserver = DurableFileSystem.Observer()
        _ = DurableFileSystem.$observer.withValue(secondObserver) {
            try? store.append([.workDirectory(directory.appendingPathComponent(".jgv-image-b"))], to: original.identifier)
        }
        check(
            appended && journalFull && createdParentSync
                && secondObserver.events == [.synchronize(path: store.journalFileURL.path, level: .full)],
            "恢复日志追加使用 F_FULLFSYNC，仅新建日志时同步父目录",
            into: &failures
        )

        let staged = directory.appendingPathComponent(".staged-output.png")
        try? Data("pixels".utf8).write(to: staged)
        let commitObserver = DurableFileSystem.Observer()
        let committed = DurableFileSystem.$observer.withValue(commitObserver) {
            try? AtomicOutputCommitter.commit(
                stagedOutput: staged,
                preferredDestination: directory.appendingPathComponent("final.png")
            )
        }
        let commitEvents = commitObserver.events
        check(
            committed?.lastPathComponent == "final.png"
                && commitEvents.count == 3
                && commitEvents.first == .synchronize(path: staged.path, level: .barrier)
                && commitEvents.last == .synchronize(path: directory.path, level: .full),
            "输出提交先以屏障同步暂存文件，再排他 rename，最后完整同步目录",
            into: &failures
        )
    }

    private static func runLockAndRenameTests(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let directory = root.appendingPathComponent("locks", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent("shared.lock")

        let first = try? AdvisoryFileLock.acquire(at: lockURL, blocking: false)
        var secondWasContended = false
        do {
            _ = try AdvisoryFileLock.acquire(at: lockURL, blocking: false)
        } catch let error as AdvisoryFileLock.AcquisitionError {
            secondWasContended = error == .contended
        } catch {}
        first?.release()
        let third = try? AdvisoryFileLock.acquire(at: lockURL, blocking: true)
        let lockMode = ((try? manager.attributesOfItem(atPath: lockURL.path))?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        check(
            first != nil && secondWasContended && first?.isHeld == false && third?.isHeld == true
                && lockMode & 0o777 == 0o600,
            "共享 flock 封装非阻塞拒绝并发持有、释放后可重新获取",
            into: &failures
        )
        third?.release()

        let a = directory.appendingPathComponent("a", isDirectory: true)
        let b = directory.appendingPathComponent("b", isDirectory: true)
        try? manager.createDirectory(at: a, withIntermediateDirectories: true)
        try? manager.createDirectory(at: b, withIntermediateDirectories: true)
        try? Data("A".utf8).write(to: a.appendingPathComponent("id"))
        try? Data("B".utf8).write(to: b.appendingPathComponent("id"))
        var exclusiveRefused = false
        do {
            try DurableFileSystem.renameExclusively(a, to: b)
        } catch let error as POSIXError {
            exclusiveRefused = error.code == .EEXIST
        } catch {}
        let swapped = (try? DurableFileSystem.swap(a, b)) != nil
        check(
            exclusiveRefused && swapped
                && (try? Data(contentsOf: a.appendingPathComponent("id"))) == Data("B".utf8)
                && (try? Data(contentsOf: b.appendingPathComponent("id"))) == Data("A".utf8),
            "共享 RENAME_EXCL 拒绝覆盖、RENAME_SWAP 原子交换",
            into: &failures
        )
    }

    private static func runDiagnosticReportPermissionTests(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let directory = root.appendingPathComponent("diagnostics", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Files created here inherit an ACL that lets everyone read them,
        // which a 0600 mode alone would not prevent.
        let aclApplied = runShortTool("/bin/chmod", ["+a", "everyone allow read,file_inherit", directory.path]) == 0
        let control = directory.appendingPathComponent("control.txt")
        _ = manager.createFile(atPath: control.path, contents: Data())
        let controlInherited = hasExtendedACL(control)

        let destination = directory.appendingPathComponent("report.txt")
        try? Data("old".utf8).write(to: destination)
        var temporaryWasPrivate = false
        let report = "诊断报告内容\n"
        let wrote = (try? DiagnosticReportFileWriter.write(report, to: destination) { temporary in
            var status = stat()
            temporaryWasPrivate = lstat(temporary.path, &status) == 0
                && status.st_mode & S_IFMT == S_IFREG
                && status.st_mode & 0o777 == 0o600
                && status.st_size == 0
                && !hasExtendedACL(temporary)
                && temporary.lastPathComponent.hasPrefix(".jgv-diagnostics-")
        }) != nil
        var finalStatus = stat()
        let finalPrivate = lstat(destination.path, &finalStatus) == 0
            && finalStatus.st_mode & 0o777 == 0o600
            && !hasExtendedACL(destination)
        let residue = ((try? manager.contentsOfDirectory(atPath: directory.path)) ?? [])
            .contains { $0.hasPrefix(".jgv-diagnostics-") }
        check(
            aclApplied && controlInherited && wrote && temporaryWasPrivate && finalPrivate && !residue
                && (try? String(contentsOf: destination, encoding: .utf8)) == report,
            "诊断报告临时文件以 O_EXCL|O_NOFOLLOW 0600 创建并在写入前移除继承 ACL",
            into: &failures
        )
    }

    private static func runInstallerSyncLevelTests(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let parent = root.appendingPathComponent("installer", isDirectory: true)
        let source = parent.appendingPathComponent("source", isDirectory: true)
        let destination = parent.appendingPathComponent("destination", isDirectory: true)
        try? manager.createDirectory(at: source, withIntermediateDirectories: true)
        try? manager.createDirectory(at: destination, withIntermediateDirectories: true)
        try? Data("new".utf8).write(to: source.appendingPathComponent("new-model.bin"))
        try? Data("old".utf8).write(to: destination.appendingPathComponent("old-model.bin"))

        let observer = DurableFileSystem.Observer()
        _ = DurableFileSystem.$observer.withValue(observer) {
            try? GenerativeModelInstaller.installPreparedBundleForCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .beforeCommit
            )
        }
        let swapIndex = observer.events.firstIndex {
            if case .rename(_, _, let flags) = $0 { return flags == UInt32(RENAME_SWAP) }
            return false
        }
        let stagedFileBarrier = observer.events.contains {
            guard case .synchronize(let path, let level) = $0 else { return false }
            return path.hasSuffix("/new-model.bin") && level == .barrier
        }
        // The cancelled-before-commit run never swaps; run a committing one.
        let commitObserver = DurableFileSystem.Observer()
        _ = DurableFileSystem.$observer.withValue(commitObserver) {
            try? GenerativeModelInstaller.installPreparedBundleForCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .afterCommitStarted
            )
        }
        let commitEvents = commitObserver.events
        let parentSyncs = commitEvents.compactMap { event -> DurableFileSystem.SyncLevel? in
            guard case .synchronize(let path, let level) = event, path == parent.path else { return nil }
            return level
        }
        let commitSwap = commitEvents.firstIndex {
            if case .rename(_, _, let flags) = $0 { return flags == UInt32(RENAME_SWAP) }
            return false
        }
        let fullParentAfterSwap = commitSwap.map { index in
            commitEvents[(index + 1)...].contains(.synchronize(path: parent.path, level: .full))
        } ?? false
        let fullParentBeforeSwap = commitSwap.map { index in
            commitEvents[..<index].contains(.synchronize(path: parent.path, level: .full))
        } ?? false
        check(
            swapIndex == nil && stagedFileBarrier
                && !parentSyncs.isEmpty && parentSyncs.allSatisfy { $0 == .full }
                && fullParentBeforeSwap && fullParentAfterSwap,
            "模型安装暂存文件以屏障排序，父目录同步全部使用 F_FULLFSYNC",
            into: &failures
        )
    }

    private static func hasExtendedACL(_ url: URL) -> Bool {
        guard let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) else { return false }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, ACL_FIRST_ENTRY.rawValue, &entry) == 0
    }

    private static func runShortTool(_ executable: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
