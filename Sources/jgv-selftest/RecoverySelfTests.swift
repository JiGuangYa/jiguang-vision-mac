import Darwin
import Foundation
import JiGuangVisionCore


private final class ConcurrentCommitRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [URL] = []
    private var errorCount = 0

    func record(_ result: Result<URL, Error>) {
        lock.lock()
        defer { lock.unlock() }
        switch result {
        case let .success(output): outputs.append(output)
        case .failure: errorCount += 1
        }
    }

    func snapshot() -> (outputs: [URL], errorCount: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (outputs, errorCount)
    }
}

extension SelfTest {
    static func runRecoveryTests(into failures: inout [String]) {
        let recoveryFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-recovery-selftest-\(UUID().uuidString)", isDirectory: true)
        let recoveryOutputDirectory = recoveryFixture.appendingPathComponent("JiGuang Vision Output", isDirectory: true)
        try? FileManager.default.createDirectory(at: recoveryOutputDirectory, withIntermediateDirectories: true)

        let leaseFixture = recoveryFixture.appendingPathComponent("lease", isDirectory: true)
        let leaseURL = leaseFixture.appendingPathComponent("instance.lock")
        let primaryLease = ProcessLifetimeLease(fileURL: leaseURL)
        let guardedRecoveryStore = ProcessingSessionStore(
            fileURL: leaseFixture.appendingPathComponent("pending-session.json")
        )
        let guardedCorruptRecord = Data("{\"identifier\":\"must-not-be-touched".utf8)
        try? guardedCorruptRecord.write(to: guardedRecoveryStore.fileURL)
        let losingLease = ProcessLifetimeLease(fileURL: leaseURL)
        let losingProcessWasBlocked = guardedRecoveryChildWasBlocked(
            leaseURL: leaseURL,
            recoveryURL: guardedRecoveryStore.fileURL,
            statusURL: leaseFixture.appendingPathComponent("child-status")
        )
        if losingLease.isHeld {
            _ = guardedRecoveryStore.loadForLaunch()
        }
        let guardedArchives = ((try? FileManager.default.contentsOfDirectory(
            atPath: leaseFixture.path
        )) ?? []).filter { $0.hasPrefix("corrupt-recovery-") }
        check(
            primaryLease.isHeld
                && !losingLease.isHeld
                && losingProcessWasBlocked
                && (try? Data(contentsOf: guardedRecoveryStore.fileURL)) == guardedCorruptRecord
                && guardedArchives.isEmpty,
            "未持有进程生命周期 lease 的真实第二进程完全不访问或改写恢复记录",
            into: &failures
        )
        primaryLease.release()
        let successorLease = ProcessLifetimeLease(fileURL: leaseURL)
        check(successorLease.isHeld, "主实例释放后新进程可接管生命周期 lease", into: &failures)
        successorLease.release()

        let preferredOutput = recoveryOutputDirectory.appendingPathComponent("result.png")
        let stagedOutput = recoveryOutputDirectory.appendingPathComponent(".staged-output.png")
        try? Data("existing".utf8).write(to: preferredOutput)
        try? Data("validated".utf8).write(to: stagedOutput)
        let committedCollision = try? AtomicOutputCommitter.commit(
            stagedOutput: stagedOutput,
            preferredDestination: preferredOutput
        )
        check(committedCollision?.lastPathComponent == "result-2.png", "原子提交遇到同名文件自动编号", into: &failures)
        check((try? Data(contentsOf: preferredOutput)) == Data("existing".utf8), "原子提交不覆盖既有输出", into: &failures)
        check(committedCollision.flatMap { try? Data(contentsOf: $0) } == Data("validated".utf8), "原子提交保留暂存文件内容", into: &failures)

        let cancelledCommitStage = recoveryOutputDirectory.appendingPathComponent(".cancelled-stage.png")
        let cancelledCommitDestination = recoveryOutputDirectory.appendingPathComponent("cancelled.png")
        try? Data("cancel-before-rename".utf8).write(to: cancelledCommitStage)
        var preCommitCheckCount = 0
        let cancellationAfterFileSyncWasHonored: Bool
        do {
            _ = try AtomicOutputCommitter.commit(
                stagedOutput: cancelledCommitStage,
                preferredDestination: cancelledCommitDestination,
                beforeCommit: {
                    preCommitCheckCount += 1
                    throw CancellationError()
                }
            )
            cancellationAfterFileSyncWasHonored = false
        } catch is CancellationError {
            cancellationAfterFileSyncWasHonored = true
        } catch {
            cancellationAfterFileSyncWasHonored = false
        }
        check(
            cancellationAfterFileSyncWasHonored
                && preCommitCheckCount == 1
                && FileManager.default.fileExists(atPath: cancelledCommitStage.path)
                && !FileManager.default.fileExists(atPath: cancelledCommitDestination.path),
            "暂存文件 fsync 后取消会在线性化 rename 前停止提交",
            into: &failures
        )

        let syncFailureStage = recoveryOutputDirectory.appendingPathComponent(".sync-failure-stage")
        let extensionlessPreferred = recoveryOutputDirectory.appendingPathComponent("extensionless")
        try? Data("existing-extensionless".utf8).write(to: extensionlessPreferred)
        try? Data("committed-despite-sync-warning".utf8).write(to: syncFailureStage)
        let syncFailureCommit = try? AtomicOutputCommitter.commit(
            stagedOutput: syncFailureStage,
            preferredDestination: extensionlessPreferred,
            directorySynchronizer: { _ in throw POSIXError(.EIO) }
        )
        check(
            syncFailureCommit?.lastPathComponent == "extensionless-2"
                && syncFailureCommit.flatMap { try? Data(contentsOf: $0) }
                    == Data("committed-despite-sync-warning".utf8),
            "rename 后目录同步失败仍返回已提交结果且无扩展名编号不产生尾点",
            into: &failures
        )

        let boundaryInput = recoveryFixture.appendingPathComponent("commit-boundary-input.png")
        let boundaryWorkRoot = recoveryOutputDirectory.appendingPathComponent(
            ".jgv-image-commit-boundary",
            isDirectory: true
        )
        let boundaryStage = boundaryWorkRoot.appendingPathComponent("output.png")
        let boundaryDestination = recoveryOutputDirectory.appendingPathComponent("commit-boundary.png")
        let boundaryStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("commit-boundary-session.json")
        )
        var boundarySession = PendingProcessingSession(
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: recoveryOutputDirectory),
            remainingInputs: [boundaryInput]
        )
        boundarySession.registerWorkDirectory(boundaryWorkRoot)
        try? FileManager.default.createDirectory(at: boundaryWorkRoot, withIntermediateDirectories: true)
        try? Data("validated-boundary-output".utf8).write(to: boundaryStage)
        try? boundaryStore.save(boundarySession)
        var checkpointObservedPublishedRename = false
        let boundaryCommit = try? AtomicOutputCommitter.commit(
            stagedOutput: boundaryStage,
            preferredDestination: boundaryDestination,
            afterCommit: { destination in
                checkpointObservedPublishedRename = FileManager.default.fileExists(atPath: destination.path)
                    && !FileManager.default.fileExists(atPath: boundaryStage.path)
                try boundaryStore.append([
                    .completed(input: boundaryInput, output: destination),
                ], to: boundarySession.identifier)
            }
        )
        // This models the enclosing processor's defer: the durable completion
        // must already exist before cleanup can erase every other work artifact.
        try? FileManager.default.removeItem(at: boundaryWorkRoot)
        let boundaryRecoveredSession = try? ProcessingSessionStore(
            fileURL: boundaryStore.fileURL
        ).load()
        check(
            boundaryCommit == boundaryDestination
                && checkpointObservedPublishedRename
                && boundaryRecoveredSession?.remainingInputs.isEmpty == true
                && boundaryRecoveredSession?.completedOutputs == [boundaryDestination.standardizedFileURL],
            "成品 rename 在返回或清理暂存目录前同步持久化完成检查点",
            into: &failures
        )

        let failedCheckpointStage = recoveryOutputDirectory.appendingPathComponent(
            ".checkpoint-failure-stage.png"
        )
        let failedCheckpointDestination = recoveryOutputDirectory.appendingPathComponent(
            "checkpoint-failure.png"
        )
        try? Data("published-before-checkpoint-failure".utf8).write(to: failedCheckpointStage)
        let failedCheckpointChange = ProcessingSessionChange.completed(
            input: boundaryInput,
            output: failedCheckpointDestination
        )
        let checkpointFailureEscapedWithPublishedOutput: Bool
        do {
            _ = try AtomicOutputCommitter.commit(
                stagedOutput: failedCheckpointStage,
                preferredDestination: failedCheckpointDestination,
                afterCommit: { _ in
                    throw ProcessorError.recoveryCheckpointFailed(
                        change: failedCheckpointChange,
                        detail: "injected journal failure"
                    )
                }
            )
            checkpointFailureEscapedWithPublishedOutput = false
        } catch ProcessorError.recoveryCheckpointFailed(let change, _) {
            checkpointFailureEscapedWithPublishedOutput = change == failedCheckpointChange
                && FileManager.default.fileExists(atPath: failedCheckpointDestination.path)
                && !FileManager.default.fileExists(atPath: failedCheckpointStage.path)
        } catch {
            checkpointFailureEscapedWithPublishedOutput = false
        }
        check(
            checkpointFailureEscapedWithPublishedOutput,
            "journal 失败会携带已发布输出逃离 commit 边界而不会静默成功",
            into: &failures
        )
        check(
            ProcessorError.recoveryCheckpointFailed(
                change: failedCheckpointChange,
                detail: "injected journal failure"
            ).requiresBatchAbort
                && !ProcessorError.invalidMedia("isolated item failure").requiresBatchAbort,
            "恢复检查点失败必须全局中止而普通素材失败仍可隔离",
            into: &failures
        )
        check(
            concurrentAtomicCommitsPreserveEveryOutput(in: recoveryOutputDirectory, rounds: 256),
            "256 轮并发原子提交均不覆盖同名成品",
            into: &failures
        )

        let pendingInputA = recoveryFixture.appendingPathComponent("a.png")
        let pendingInputB = recoveryFixture.appendingPathComponent("b.png")
        let recoveryWorkDirectory = recoveryOutputDirectory.appendingPathComponent(".jgv-image-test", isDirectory: true)
        try? FileManager.default.createDirectory(at: recoveryWorkDirectory, withIntermediateDirectories: true)
        var pendingSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 123),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [pendingInputA, pendingInputB]
        )
        pendingSession.registerWorkDirectory(recoveryWorkDirectory)
        pendingSession.markCompleted(input: pendingInputA, output: preferredOutput)
        check(pendingSession.remainingInputs == [pendingInputB], "恢复记录只保留未完成输入", into: &failures)
        check(pendingSession.completedOutputs == [preferredOutput.standardizedFileURL], "恢复记录保存已完成输出", into: &failures)
        var changedResumeOptions = ProcessingOptions(scale: 2)
        changedResumeOptions.useTTA = true
        check(
            pendingSession.matchesPreparedResume(
                mode: .imageUpscale,
                options: ProcessingOptions(scale: 2),
                remainingInputs: [pendingInputB]
            )
                && !pendingSession.matchesPreparedResume(
                    mode: .videoUpscale,
                    options: ProcessingOptions(scale: 2),
                    remainingInputs: [pendingInputB]
                )
                && !pendingSession.matchesPreparedResume(
                    mode: .imageUpscale,
                    options: changedResumeOptions,
                    remainingInputs: [pendingInputB]
                )
                && !pendingSession.matchesPreparedResume(
                    mode: .imageUpscale,
                    options: ProcessingOptions(scale: 2),
                    remainingInputs: [pendingInputB, pendingInputA]
                ),
            "安全续跑只接受原模式、原参数与精确剩余队列",
            into: &failures
        )
        let recoveryStore = ProcessingSessionStore(fileURL: recoveryFixture.appendingPathComponent("pending-session.json"))
        try? recoveryStore.save(pendingSession)
        check(
            (try? recoveryStore.load()) == pendingSession
                && recoveryStore.loadForLaunch() == .session(pendingSession),
            "恢复记录可原子持久化并由启动路径读取",
            into: &failures
        )

        let readableFixture = recoveryFixture.appendingPathComponent("readable-recovery", isDirectory: true)
        let readableFile = readableFixture.appendingPathComponent("readable.png")
        let missingFile = readableFixture.appendingPathComponent("missing.png")
        let deniedDirectory = readableFixture.appendingPathComponent("denied", isDirectory: true)
        let deniedFile = deniedDirectory.appendingPathComponent("denied.png")
        try? FileManager.default.createDirectory(at: deniedDirectory, withIntermediateDirectories: true)
        try? Data("readable".utf8).write(to: readableFile)
        try? Data("denied".utf8).write(to: deniedFile)
        let readablePathWasAccepted = (try? ProcessingSessionStore.readableRegularFileExists(
            at: readableFile
        )) == true
        let missingPathWasConfirmed = (try? ProcessingSessionStore.readableRegularFileExists(
            at: missingFile
        )) == false
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: deniedDirectory.path
        )
        let deniedPathThrew: Bool
        do {
            _ = try ProcessingSessionStore.readableRegularFileExists(at: deniedFile)
            deniedPathThrew = false
        } catch {
            deniedPathThrew = true
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: deniedDirectory.path
        )
        check(
            readablePathWasAccepted && missingPathWasConfirmed && deniedPathThrew,
            "恢复素材校验只把 ENOENT 当缺失并将 EACCES 保留为可重试错误",
            into: &failures
        )

        let resumeOutputDirectory = recoveryFixture.appendingPathComponent("resume-output", isDirectory: true)
        let resumeWorkDirectory = resumeOutputDirectory.appendingPathComponent(".jgv-image-resume", isDirectory: true)
        let resumeWorkSentinel = resumeWorkDirectory.appendingPathComponent("frame.png")
        let resumeInput = readableFixture.appendingPathComponent("resume-input.png")
        let resumeOutput = resumeOutputDirectory.appendingPathComponent("resume-output.png")
        try? FileManager.default.createDirectory(at: resumeWorkDirectory, withIntermediateDirectories: true)
        try? Data("input".utf8).write(to: resumeInput)
        try? Data("output".utf8).write(to: resumeOutput)
        try? Data("temporary".utf8).write(to: resumeWorkSentinel)
        let resumeSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 234),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: resumeOutputDirectory),
            remainingInputs: [resumeInput],
            completedOutputs: [resumeOutput],
            workDirectories: [resumeWorkDirectory]
        )
        let resumeStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("resume-session.json")
        )
        try? resumeStore.save(resumeSession)
        let validationSucceeded = (try? ProcessingSessionStore.readableRegularFileExists(at: resumeInput)) == true
            && (try? ProcessingSessionStore.readableRegularFileExists(at: resumeOutput)) == true
        let freshStoreAfterRestoreClick = ProcessingSessionStore(fileURL: resumeStore.fileURL)
        check(
            validationSucceeded && (try? freshStoreAfterRestoreClick.load()) == resumeSession,
            "点击恢复仅验证并载入内存，崩溃重启仍可读取原恢复点",
            into: &failures
        )
        let resumeSentinelWasLocked = setUserImmutable(true, at: resumeWorkSentinel)
        let blockedResumeCleanup = try? resumeStore.prepareSessionForResume(resumeSession)
        check(
            resumeSentinelWasLocked
                && blockedResumeCleanup == [resumeWorkDirectory.standardizedFileURL]
                && (try? resumeStore.load()) == resumeSession,
            "恢复接管前旧暂存清理失败时不启动且保留原恢复点",
            into: &failures
        )
        let resumeSentinelWasUnlocked = !resumeSentinelWasLocked
            || setUserImmutable(false, at: resumeWorkSentinel)
        let preparedForResume = try? resumeStore.prepareSessionForResume(resumeSession)
        let takeoverSession = PendingProcessingSession(
            identifier: resumeSession.identifier,
            startedAt: resumeSession.startedAt,
            mode: resumeSession.mode,
            options: resumeSession.options,
            remainingInputs: [resumeInput],
            completedOutputs: [resumeOutput]
        )
        try? resumeStore.save(takeoverSession)
        check(
            resumeSentinelWasUnlocked
                && preparedForResume?.isEmpty == true
                && !FileManager.default.fileExists(atPath: resumeWorkDirectory.path)
                && (try? ProcessingSessionStore(fileURL: resumeStore.fileURL).load()) == takeoverSession,
            "旧暂存清理后以同 identifier 持久接管，任意后续崩溃均恢复新队列",
            into: &failures
        )

        let journalInputA = recoveryFixture.appendingPathComponent("journal-a.png")
        let journalInputB = recoveryFixture.appendingPathComponent("journal-b.png")
        let journalOutputA = recoveryOutputDirectory.appendingPathComponent("journal-a-output.png")
        let journalOutputB = recoveryOutputDirectory.appendingPathComponent("journal-b-output.png")
        var expectedJournalSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 456),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA, journalInputB]
        )
        let journalStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("journal-session.json")
        )
        try? journalStore.save(expectedJournalSession)
        let journalBaseline = try? Data(contentsOf: journalStore.fileURL)
        try? journalStore.append([
            .workDirectory(recoveryWorkDirectory),
            .completed(input: journalInputA, output: journalOutputA),
        ], to: expectedJournalSession.identifier)
        expectedJournalSession.registerWorkDirectory(recoveryWorkDirectory)
        expectedJournalSession.markCompleted(input: journalInputA, output: journalOutputA)
        check(
            (try? Data(contentsOf: journalStore.fileURL)) == journalBaseline
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复增量日志不重写原子基线且可完整回放",
            into: &failures
        )
        let wrongOwnerIdentifier = UUID()
        let journalBeforeWrongOwnerAppend = try? Data(contentsOf: journalStore.journalFileURL)
        let wrongOwnerAppendWasRejected: Bool
        do {
            try journalStore.append([
                .completed(input: journalInputB, output: journalOutputB),
            ], to: wrongOwnerIdentifier)
            wrongOwnerAppendWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            wrongOwnerAppendWasRejected = error == .ownershipConflict(
                expected: wrongOwnerIdentifier,
                actual: expectedJournalSession.identifier
            )
        } catch {
            wrongOwnerAppendWasRejected = false
        }
        check(
            wrongOwnerAppendWasRejected
                && (try? Data(contentsOf: journalStore.journalFileURL)) == journalBeforeWrongOwnerAppend
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复日志拒绝其他任务写入且逐字节保持原记录",
            into: &failures
        )
        let wrongOwnerSession = PendingProcessingSession(
            identifier: wrongOwnerIdentifier,
            startedAt: Date(timeIntervalSince1970: 457),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: recoveryOutputDirectory),
            remainingInputs: [journalInputB],
            workDirectories: [recoveryWorkDirectory]
        )
        let baselineBeforeWrongOwnerSave = try? Data(contentsOf: journalStore.fileURL)
        let journalBeforeWrongOwnerSave = try? Data(contentsOf: journalStore.journalFileURL)
        let wrongOwnerSaveWasRejected: Bool
        do {
            try journalStore.save(wrongOwnerSession)
            wrongOwnerSaveWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            wrongOwnerSaveWasRejected = error == .ownershipConflict(
                expected: wrongOwnerIdentifier,
                actual: expectedJournalSession.identifier
            )
        } catch {
            wrongOwnerSaveWasRejected = false
        }
        check(
            wrongOwnerSaveWasRejected
                && (try? Data(contentsOf: journalStore.fileURL)) == baselineBeforeWrongOwnerSave
                && (try? Data(contentsOf: journalStore.journalFileURL)) == journalBeforeWrongOwnerSave
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复快照拒绝其他任务替换且逐字节保持原记录",
            into: &failures
        )
        let wrongOwnerCleanupWasRejected: Bool
        do {
            _ = try journalStore.clearSessionArtifacts(
                for: wrongOwnerSession,
                mountedVolumeURLs: []
            )
            wrongOwnerCleanupWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            wrongOwnerCleanupWasRejected = error == .ownershipConflict(
                expected: wrongOwnerIdentifier,
                actual: expectedJournalSession.identifier
            )
        } catch {
            wrongOwnerCleanupWasRejected = false
        }
        check(
            wrongOwnerCleanupWasRejected
                && FileManager.default.fileExists(atPath: recoveryWorkDirectory.path)
                && (try? Data(contentsOf: journalStore.fileURL)) == baselineBeforeWrongOwnerSave
                && (try? Data(contentsOf: journalStore.journalFileURL)) == journalBeforeWrongOwnerSave
                && (try? journalStore.load()) == expectedJournalSession,
            "恢复清理拒绝其他任务且不删除其恢复证据或暂存目录",
            into: &failures
        )
        if let handle = try? FileHandle(forWritingTo: journalStore.journalFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{\"truncated\"".utf8))
            try? handle.close()
        }
        check(
            (try? journalStore.load()) == expectedJournalSession,
            "恢复读取只容忍未结束的最后半行",
            into: &failures
        )
        try? journalStore.append([
            .completed(input: journalInputB, output: journalOutputB),
        ], to: expectedJournalSession.identifier)
        expectedJournalSession.markCompleted(input: journalInputB, output: journalOutputB)
        let repairedJournal = try? Data(contentsOf: journalStore.journalFileURL)
        check(
            (try? journalStore.load()) == expectedJournalSession
                && repairedJournal?.range(of: Data("{\"truncated\"".utf8)) == nil,
            "恢复追加先移除截断尾行再持久化后续有效记录",
            into: &failures
        )

        var validTailSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 567),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA]
        )
        let validTailStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("valid-tail-session.json")
        )
        try? validTailStore.save(validTailSession)
        try? validTailStore.append([
            .completed(input: journalInputA, output: journalOutputA),
        ], to: validTailSession.identifier)
        validTailSession.markCompleted(input: journalInputA, output: journalOutputA)
        if var validTailData = try? Data(contentsOf: validTailStore.journalFileURL),
           validTailData.last == 0x0A {
            validTailData.removeLast()
            try? validTailData.write(to: validTailStore.journalFileURL)
        }
        check(
            (try? validTailStore.load()) == validTailSession,
            "没有换行但 JSON 完整的最后日志仍会回放",
            into: &failures
        )
        try? validTailStore.append([
            .workDirectory(recoveryWorkDirectory),
        ], to: validTailSession.identifier)
        validTailSession.registerWorkDirectory(recoveryWorkDirectory)
        check(
            (try? validTailStore.load()) == validTailSession
                && (try? Data(contentsOf: validTailStore.journalFileURL))?.last == 0x0A,
            "继续追加会保留并结束完整的无换行日志",
            into: &failures
        )

        let invalidSchemaTailStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("invalid-schema-tail-session.json")
        )
        let invalidSchemaTailSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 589),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA]
        )
        try? invalidSchemaTailStore.save(invalidSchemaTailSession)
        let invalidSchemaTail = Data("{\"broken\":true}".utf8)
        try? invalidSchemaTail.write(to: invalidSchemaTailStore.journalFileURL)
        let invalidSchemaAppendWasRejected: Bool
        do {
            try invalidSchemaTailStore.append([
                .completed(input: journalInputA, output: journalOutputA),
            ], to: invalidSchemaTailSession.identifier)
            invalidSchemaAppendWasRejected = false
        } catch is DecodingError {
            invalidSchemaAppendWasRejected = true
        } catch {
            invalidSchemaAppendWasRejected = false
        }
        let invalidSchemaTailOutcome = invalidSchemaTailStore.loadForLaunch(
            quarantineDate: Date(timeIntervalSince1970: 3_456)
        )
        let invalidSchemaTailArchive: URL?
        if case .corruptFilesArchived(let archive) = invalidSchemaTailOutcome {
            invalidSchemaTailArchive = archive
        } else {
            invalidSchemaTailArchive = nil
        }
        check(
            invalidSchemaAppendWasRejected
                && invalidSchemaTailArchive?.lastPathComponent.hasPrefix("corrupt-recovery-3456-") == true
                && invalidSchemaTailArchive.flatMap {
                    try? Data(contentsOf: $0.appendingPathComponent(invalidSchemaTailStore.journalFileURL.lastPathComponent))
                } == invalidSchemaTail,
            "无换行但语法完整的错误结构不会被当作半写尾行",
            into: &failures
        )

        let corruptJournalStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("corrupt-journal-session.json")
        )
        let corruptJournalSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 678),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA, journalInputB]
        )
        try? corruptJournalStore.save(corruptJournalSession)
        try? corruptJournalStore.append([
            .completed(input: journalInputA, output: journalOutputA),
        ], to: corruptJournalSession.identifier)
        if let handle = try? FileHandle(forWritingTo: corruptJournalStore.journalFileURL) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data("{\"broken\":true}\n".utf8))
            try? handle.close()
        }
        try? corruptJournalStore.append([
            .completed(input: journalInputB, output: journalOutputB),
        ], to: corruptJournalSession.identifier)
        let corruptJournalBaseline = try? Data(contentsOf: corruptJournalStore.fileURL)
        let completeCorruptJournal = try? Data(contentsOf: corruptJournalStore.journalFileURL)
        let corruptJournalOutcome = corruptJournalStore.loadForLaunch(
            quarantineDate: Date(timeIntervalSince1970: 2_345)
        )
        let corruptJournalArchive: URL?
        if case .corruptFilesArchived(let archive) = corruptJournalOutcome {
            corruptJournalArchive = archive
        } else {
            corruptJournalArchive = nil
        }
        check(
            corruptJournalArchive?.lastPathComponent.hasPrefix("corrupt-recovery-2345-") == true
                && corruptJournalBaseline != nil
                && completeCorruptJournal?.range(of: Data("{\"broken\":true}\n".utf8)) != nil
                && corruptJournalArchive.flatMap {
                    try? Data(contentsOf: $0.appendingPathComponent(corruptJournalStore.fileURL.lastPathComponent))
                } == corruptJournalBaseline
                && corruptJournalArchive.flatMap {
                    try? Data(contentsOf: $0.appendingPathComponent(corruptJournalStore.journalFileURL.lastPathComponent))
                } == completeCorruptJournal
                && !FileManager.default.fileExists(atPath: corruptJournalStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: corruptJournalStore.journalFileURL.path),
            "完整损坏日志行不会被后续有效记录掩盖并会原样归档",
            into: &failures
        )

        let scaleInputs = (0..<500).map {
            recoveryFixture.appendingPathComponent(String(format: "scale-input-%04d.png", $0))
        }
        let scaleOutputs = (0..<500).map {
            recoveryOutputDirectory.appendingPathComponent(String(format: "scale-output-%04d.png", $0))
        }
        let scaleSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 789),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: scaleInputs
        )
        var rewriteSimulation = scaleSession
        var fullSnapshotBytes = 0
        for index in scaleInputs.indices {
            rewriteSimulation.markCompleted(input: scaleInputs[index], output: scaleOutputs[index])
            fullSnapshotBytes += (try? JSONEncoder().encode(rewriteSimulation).count) ?? 0
        }
        let scaleStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("scale-session.json")
        )
        try? scaleStore.save(scaleSession)
        try? scaleStore.append(zip(scaleInputs, scaleOutputs).map {
            .completed(input: $0.0, output: $0.1)
        }, to: scaleSession.identifier)
        let journalBytes = ((try? FileManager.default.attributesOfItem(
            atPath: scaleStore.journalFileURL.path
        )[.size]) as? NSNumber)?.intValue ?? Int.max
        check(
            journalBytes < fullSnapshotBytes / 20,
            "500 项恢复写入量 \(fullSnapshotBytes)→\(journalBytes) 字节，降低 95% 以上",
            into: &failures
        )

        let corruptStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("corrupt-session.json")
        )
        let corruptBaseline = Data("{\"identifier\":\"truncated".utf8)
        let corruptJournal = Data("{\"journal\":\"preserved\"}\n".utf8)
        try? corruptBaseline.write(to: corruptStore.fileURL)
        try? corruptJournal.write(to: corruptStore.journalFileURL)
        let corruptOutcome = corruptStore.loadForLaunch(
            quarantineDate: Date(timeIntervalSince1970: 1_234)
        )
        let corruptArchive: URL?
        if case .corruptFilesArchived(let archive) = corruptOutcome {
            corruptArchive = archive
        } else {
            corruptArchive = nil
        }
        let archivedBaseline = corruptArchive.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent(corruptStore.fileURL.lastPathComponent))
        }
        let archivedJournal = corruptArchive.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent(corruptStore.journalFileURL.lastPathComponent))
        }
        check(
            corruptArchive?.lastPathComponent.hasPrefix("corrupt-recovery-1234-") == true
                && archivedBaseline == corruptBaseline
                && archivedJournal == corruptJournal
                && !FileManager.default.fileExists(atPath: corruptStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: corruptStore.journalFileURL.path)
                && corruptStore.loadForLaunch() == .noSession,
            "启动时确认损坏后完整归档恢复基线与增量日志",
            into: &failures
        )

        let readFailureParent = recoveryFixture.appendingPathComponent("read-failure", isDirectory: true)
        let readFailureStore = ProcessingSessionStore(
            fileURL: readFailureParent.appendingPathComponent("pending-session.json")
        )
        try? FileManager.default.createDirectory(
            at: readFailureStore.fileURL,
            withIntermediateDirectories: true
        )
        let readFailureOutcome = readFailureStore.loadForLaunch()
        var readFailureIsReported = false
        if case .readFailed = readFailureOutcome { readFailureIsReported = true }
        var isStillDirectory: ObjCBool = false
        let readFailureRecordStillExists = FileManager.default.fileExists(
            atPath: readFailureStore.fileURL.path,
            isDirectory: &isStillDirectory
        )
        let createdUnexpectedArchive = ((try? FileManager.default.contentsOfDirectory(
            atPath: readFailureParent.path
        )) ?? []).contains { $0.hasPrefix("corrupt-recovery-") }
        check(
            readFailureIsReported
                && readFailureRecordStillExists
                && isStillDirectory.boolValue
                && !createdUnexpectedArchive,
            "暂时读取失败保持原恢复记录不变且允许下次重试",
            into: &failures
        )
        let cleanupFailures = recoveryStore.cleanupWorkDirectories(for: pendingSession)
        check(
            cleanupFailures.isEmpty && !FileManager.default.fileExists(atPath: recoveryWorkDirectory.path),
            "恢复时只清理记录内的隐藏暂存目录",
            into: &failures
        )

        let alreadyRemovedParent = recoveryFixture.appendingPathComponent(
            "already-removed-work",
            isDirectory: true
        )
        let alreadyRemovedOutput = alreadyRemovedParent.appendingPathComponent(
            "JiGuang Vision Output",
            isDirectory: true
        )
        let alreadyRemovedWork = alreadyRemovedOutput.appendingPathComponent(
            ".jgv-image-already-removed",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: alreadyRemovedWork, withIntermediateDirectories: true)
        let alreadyRemovedSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 1_500),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: alreadyRemovedOutput),
            remainingInputs: [alreadyRemovedParent.appendingPathComponent("input.png")],
            workDirectories: [alreadyRemovedWork]
        )
        let alreadyRemovedStore = ProcessingSessionStore(
            fileURL: alreadyRemovedParent.appendingPathComponent("recovery/pending-session.json")
        )
        try? alreadyRemovedStore.save(alreadyRemovedSession)
        try? FileManager.default.removeItem(at: alreadyRemovedWork)
        let alreadyRemovedCleanup = try? alreadyRemovedStore.clearSessionArtifacts(
            for: alreadyRemovedSession
        )
        check(
            alreadyRemovedCleanup?.isEmpty == true
                && alreadyRemovedStore.loadForLaunch() == .noSession,
            "处理器已删除暂存目录时正常结束仍清除恢复基线与 journal",
            into: &failures
        )

        let blockedClearParent = recoveryFixture.appendingPathComponent("blocked-clear", isDirectory: true)
        let blockedClearStore = ProcessingSessionStore(
            fileURL: blockedClearParent.appendingPathComponent("pending-session.json")
        )
        try? blockedClearStore.save(pendingSession)
        try? blockedClearStore.append([
            .completed(input: pendingInputB, output: preferredOutput),
        ], to: pendingSession.identifier)
        let blockedClearBaseline = try? Data(contentsOf: blockedClearStore.fileURL)
        let blockedClearJournal = try? Data(contentsOf: blockedClearStore.journalFileURL)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: blockedClearParent.path
        )
        let blockedClearWasRejected: Bool
        do {
            try blockedClearStore.clear()
            blockedClearWasRejected = false
        } catch {
            blockedClearWasRejected = true
        }
        let blockedClearPreservedBoth = blockedClearBaseline != nil
            && blockedClearJournal != nil
            && (try? Data(contentsOf: blockedClearStore.fileURL)) == blockedClearBaseline
            && (try? Data(contentsOf: blockedClearStore.journalFileURL)) == blockedClearJournal
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: blockedClearParent.path
        )
        try? blockedClearStore.clear()
        check(
            blockedClearWasRejected
                && blockedClearPreservedBoth
                && !FileManager.default.fileExists(atPath: blockedClearStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: blockedClearStore.journalFileURL.path),
            "基线无法清除时逐字节保留恢复证据且权限恢复后可重试",
            into: &failures
        )

        let secondStepClearParent = recoveryFixture.appendingPathComponent(
            "blocked-journal-clear",
            isDirectory: true
        )
        let secondStepClearStore = ProcessingSessionStore(
            fileURL: secondStepClearParent.appendingPathComponent("pending-session.json")
        )
        var secondStepClearSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 5_678),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [journalInputA, journalInputB]
        )
        try? secondStepClearStore.save(secondStepClearSession)
        try? secondStepClearStore.append([
            .completed(input: journalInputA, output: journalOutputA),
        ], to: secondStepClearSession.identifier)
        secondStepClearSession.markCompleted(input: journalInputA, output: journalOutputA)
        let secondStepBaseline = try? Data(contentsOf: secondStepClearStore.fileURL)
        let secondStepJournal = try? Data(contentsOf: secondStepClearStore.journalFileURL)
        let journalWasMadeImmutable = setUserImmutable(true, at: secondStepClearStore.journalFileURL)
        check(journalWasMadeImmutable, "建立 journal 第二步清理失败条件", into: &failures)

        let secondStepClearWasRejected: Bool
        if journalWasMadeImmutable {
            do {
                try secondStepClearStore.clear()
                secondStepClearWasRejected = false
            } catch {
                secondStepClearWasRejected = true
            }
        } else {
            secondStepClearWasRejected = false
        }
        let clearTransactionResidue = ((try? FileManager.default.contentsOfDirectory(
            atPath: secondStepClearParent.path
        )) ?? []).filter { $0.hasPrefix(".jgv-recovery-clear-") }
        check(
            secondStepClearWasRejected
                && secondStepBaseline != nil
                && secondStepJournal != nil
                && (try? Data(contentsOf: secondStepClearStore.fileURL)) == secondStepBaseline
                && (try? Data(contentsOf: secondStepClearStore.journalFileURL)) == secondStepJournal
                && (try? secondStepClearStore.load()) == secondStepClearSession
                && clearTransactionResidue.isEmpty,
            "journal 第二步失败时事务回滚并保留可加载的完整证据",
            into: &failures
        )

        let journalWasUnlocked = !journalWasMadeImmutable
            || setUserImmutable(false, at: secondStepClearStore.journalFileURL)
        let secondStepClearSucceededAfterUnlock: Bool
        do {
            try secondStepClearStore.clear()
            secondStepClearSucceededAfterUnlock = true
        } catch {
            secondStepClearSucceededAfterUnlock = false
        }
        check(
            journalWasUnlocked
                && secondStepClearSucceededAfterUnlock
                && !FileManager.default.fileExists(atPath: secondStepClearStore.fileURL.path)
                && !FileManager.default.fileExists(atPath: secondStepClearStore.journalFileURL.path)
                && secondStepClearStore.loadForLaunch() == .noSession,
            "journal 解锁后可重试并完整清除恢复记录",
            into: &failures
        )

        let clearCrashRecovery = clearTransactionCrashRecoveryWorks(
            in: recoveryFixture.appendingPathComponent("clear-crash-recovery", isDirectory: true)
        )
        check(
            clearCrashRecovery.baselineOnlyMoveRecovered,
            "清理事务仅移动基线后崩溃可自动回滚并完整回放 journal",
            into: &failures
        )
        check(
            clearCrashRecovery.bothMovedWhilePreparingRecovered,
            "清理事务移动两份记录但未提交时崩溃可自动回滚",
            into: &failures
        )
        check(
            clearCrashRecovery.committedDirectoryFinishedClear,
            "清理事务目录提交后崩溃可自动完成清理且不复活旧任务",
            into: &failures
        )
        check(
            clearCrashRecovery.partialCommittedDeletionNeverResurrected,
            "committed 目录递归删除失败后始终保持提交身份且二次访问不复活任务",
            into: &failures
        )
        check(
            clearCrashRecovery.legacyPreparingRecovered,
            "旧候选版本无 marker 清理目录按未提交事务安全回滚",
            into: &failures
        )
        check(
            clearCrashRecovery.legacyCommittedFinishedClear,
            "旧候选版本内部 marker 先迁移稳定 committed 身份再完成清理",
            into: &failures
        )
        check(
            clearTransactionSurvivesActualProcessKill(
                in: recoveryFixture.appendingPathComponent("clear-real-kill", isDirectory: true)
            ),
            "真实子进程在 committed 递归删除中被 SIGKILL 后旧任务不会复活",
            into: &failures
        )

        let blockedCleanupParent = recoveryFixture.appendingPathComponent("blocked-cleanup", isDirectory: true)
        let blockedWorkDirectory = blockedCleanupParent.appendingPathComponent(".jgv-image-blocked", isDirectory: true)
        try? FileManager.default.createDirectory(at: blockedWorkDirectory, withIntermediateDirectories: true)
        let blockedCleanupSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 4_567),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: blockedCleanupParent),
            remainingInputs: [pendingInputB],
            workDirectories: [blockedWorkDirectory]
        )
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o500],
            ofItemAtPath: blockedCleanupParent.path
        )
        let blockedCleanupFailures = recoveryStore.cleanupWorkDirectories(for: blockedCleanupSession)
        let blockedWorkDirectoryRemains = FileManager.default.fileExists(atPath: blockedWorkDirectory.path)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: blockedCleanupParent.path
        )
        let cleanupAfterPermissionRestore = recoveryStore.cleanupWorkDirectories(for: blockedCleanupSession)
        check(
            blockedCleanupFailures == [blockedWorkDirectory.standardizedFileURL]
                && blockedWorkDirectoryRemains
                && cleanupAfterPermissionRestore.isEmpty
                && !FileManager.default.fileExists(atPath: blockedWorkDirectory.path),
            "暂存目录清理失败返回精确路径且权限恢复后可重试",
            into: &failures
        )

        let retainedCleanupParent = recoveryFixture.appendingPathComponent("retained-cleanup", isDirectory: true)
        let retainedOutputDirectory = retainedCleanupParent.appendingPathComponent(
            "JiGuang Vision Output",
            isDirectory: true
        )
        let retainedWorkDirectory = retainedOutputDirectory.appendingPathComponent(
            ".jgv-video-\(UUID().uuidString)",
            isDirectory: true
        )
        let retainedSentinel = retainedWorkDirectory.appendingPathComponent("context_00000.png")
        try? FileManager.default.createDirectory(at: retainedWorkDirectory, withIntermediateDirectories: true)
        try? Data("temporary".utf8).write(to: retainedSentinel)
        let retainedCleanupSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 6_789),
            mode: .videoUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: retainedOutputDirectory),
            remainingInputs: [retainedCleanupParent.appendingPathComponent("input.mov")],
            workDirectories: [retainedWorkDirectory]
        )
        let retainedCleanupStore = ProcessingSessionStore(
            fileURL: recoveryFixture.appendingPathComponent("retained-cleanup-session.json")
        )
        // Use the same owner/lock proof as a real interrupted video. Keep
        // the immutable-file failure and both retry assertions below.
        try? VideoWorkDirectory.register(retainedWorkDirectory, input: retainedCleanupSession.remainingInputs[0],
                                         session: retainedCleanupSession.identifier)
        let retainedLock = try? AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: retainedWorkDirectory), blocking: false)
        retainedLock?.release()
        try? retainedCleanupStore.save(retainedCleanupSession)
        let retainedSentinelWasLocked = setUserImmutable(true, at: retainedSentinel)
        let retainedCleanupFailures = try? retainedCleanupStore.clearSessionArtifacts(
            for: retainedCleanupSession
        )
        check(
            retainedSentinelWasLocked
                && retainedCleanupFailures == [retainedWorkDirectory.standardizedFileURL]
                && (try? retainedCleanupStore.load()) == retainedCleanupSession
                && FileManager.default.fileExists(atPath: retainedWorkDirectory.path),
            "暂存目录残留时保留可重试的完整恢复记录",
            into: &failures
        )
        let retainedSentinelWasUnlocked = !retainedSentinelWasLocked
            || setUserImmutable(false, at: retainedSentinel)
        let retainedCleanupRetry = try? retainedCleanupStore.clearSessionArtifacts(
            for: retainedCleanupSession
        )
        check(
            retainedSentinelWasUnlocked
                && retainedCleanupRetry?.isEmpty == true
                && !FileManager.default.fileExists(atPath: retainedWorkDirectory.path)
                && retainedCleanupStore.loadForLaunch() == .noSession,
            "暂存目录限制解除后同时清理目录与恢复记录",
            into: &failures
        )

        let unavailableVolumeRoot = URL(
            fileURLWithPath: "/Volumes/JGV-SelfTest-Unmounted-\(UUID().uuidString)",
            isDirectory: true
        )
        let mountedVolumeRoot = URL(
            fileURLWithPath: "/Volumes/JGV-SelfTest-Mounted-\(UUID().uuidString)",
            isDirectory: true
        )
        let volumeGuardParent = recoveryFixture.appendingPathComponent("volume-guard", isDirectory: true)
        let volumeGuardOutput = volumeGuardParent.appendingPathComponent("output", isDirectory: true)
        let volumeGuardWork = volumeGuardOutput.appendingPathComponent(".jgv-image-volume", isDirectory: true)
        try? FileManager.default.createDirectory(at: volumeGuardWork, withIntermediateDirectories: true)
        var volumeGuardSession = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 7_890),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2, outputDirectory: volumeGuardOutput),
            remainingInputs: [unavailableVolumeRoot.appendingPathComponent("input.png")],
            completedOutputs: [mountedVolumeRoot.appendingPathComponent("finished.png")],
            workDirectories: [volumeGuardWork]
        )
        let volumeGuardStore = ProcessingSessionStore(
            fileURL: volumeGuardParent.appendingPathComponent("pending-session.json")
        )
        try? volumeGuardStore.save(volumeGuardSession)
        let volumeGuardRecord = try? Data(contentsOf: volumeGuardStore.fileURL)
        let unavailableVolumeWasRejected: Bool
        do {
            _ = try volumeGuardStore.clearSessionArtifacts(
                for: volumeGuardSession,
                mountedVolumeURLs: [mountedVolumeRoot]
            )
            unavailableVolumeWasRejected = false
        } catch let error as ProcessingSessionStoreError {
            unavailableVolumeWasRejected = error == .unmountedVolumes([
                unavailableVolumeRoot.standardizedFileURL.path,
            ])
        } catch {
            unavailableVolumeWasRejected = false
        }
        check(
            unavailableVolumeWasRejected
                && FileManager.default.fileExists(atPath: volumeGuardWork.path)
                && (try? Data(contentsOf: volumeGuardStore.fileURL)) == volumeGuardRecord
                && (try? volumeGuardStore.load()) == volumeGuardSession,
            "外置卷离线时所有清理入口保留恢复记录和本地暂存目录",
            into: &failures
        )
        volumeGuardSession.markCompleted(
            input: unavailableVolumeRoot.appendingPathComponent("input.png"),
            output: mountedVolumeRoot.appendingPathComponent("finished.png")
        )
        let outputOnlyMissingRoots = ProcessingSessionStore.unmountedVolumeRoots(
            for: volumeGuardSession,
            mountedVolumeURLs: [unavailableVolumeRoot]
        )
        check(
            outputOnlyMissingRoots == [mountedVolumeRoot.standardizedFileURL],
            "外置卷预检覆盖已完成输出而非只检查待处理源文件",
            into: &failures
        )
        let volumeGuardCleanupRetry = try? volumeGuardStore.clearSessionArtifacts(
            for: volumeGuardSession,
            mountedVolumeURLs: [unavailableVolumeRoot, mountedVolumeRoot]
        )
        check(
            volumeGuardCleanupRetry?.isEmpty == true
                && !FileManager.default.fileExists(atPath: volumeGuardWork.path)
                && volumeGuardStore.loadForLaunch() == .noSession,
            "外置卷重新挂载后可安全重试清理",
            into: &failures
        )
        try? FileManager.default.removeItem(at: blockedCleanupParent)
        try? FileManager.default.removeItem(at: retainedCleanupParent)
        try? recoveryStore.clear()
        try? journalStore.clear()
        try? validTailStore.clear()
        try? scaleStore.clear()
        check(
            (try? recoveryStore.load()) == nil
                && !FileManager.default.fileExists(atPath: journalStore.journalFileURL.path)
                && !FileManager.default.fileExists(atPath: scaleStore.journalFileURL.path),
            "恢复记录正常结束后清除基线与增量日志",
            into: &failures
        )
        try? FileManager.default.removeItem(at: recoveryFixture)
    }

    private static func setUserImmutable(_ immutable: Bool, at url: URL) -> Bool {
        url.path.withCString { path in
            chflags(path, immutable ? UInt32(UF_IMMUTABLE) : 0) == 0
        }
    }

    private static func guardedRecoveryChildWasBlocked(
        leaseURL: URL,
        recoveryURL: URL,
        statusURL: URL
    ) -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        let child = Process()
        child.executableURL = executable
        child.arguments = [
            "--guarded-recovery-child",
            leaseURL.path,
            recoveryURL.path,
            statusURL.path,
        ]
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            child.waitUntilExit()
            return child.terminationReason == .exit
                && child.terminationStatus == 0
                && (try? String(contentsOf: statusURL, encoding: .utf8)) == "blocked"
        } catch {
            return false
        }
    }

    private static func clearTransactionCrashRecoveryWorks(
        in root: URL
    ) -> (
        baselineOnlyMoveRecovered: Bool,
        bothMovedWhilePreparingRecovered: Bool,
        committedDirectoryFinishedClear: Bool,
        partialCommittedDeletionNeverResurrected: Bool,
        legacyPreparingRecovered: Bool,
        legacyCommittedFinishedClear: Bool
    ) {
        let manager = FileManager.default
        try? manager.removeItem(at: root)
        try? manager.createDirectory(at: root, withIntermediateDirectories: true)

        func preparedStore(named name: String) throws -> (
            store: ProcessingSessionStore,
            expected: PendingProcessingSession
        ) {
            let parent = root.appendingPathComponent(name, isDirectory: true)
            let store = ProcessingSessionStore(
                fileURL: parent.appendingPathComponent("pending-session.json")
            )
            let input = parent.appendingPathComponent("input.png")
            let output = parent.appendingPathComponent("output.png")
            var expected = PendingProcessingSession(
                startedAt: Date(timeIntervalSince1970: 8_901),
                mode: .imageUpscale,
                options: ProcessingOptions(scale: 2),
                remainingInputs: [input]
            )
            try store.save(expected)
            try store.append([.completed(input: input, output: output)], to: expected.identifier)
            expected.markCompleted(input: input, output: output)
            return (store, expected)
        }

        func transactionDirectory(
            for store: ProcessingSessionStore,
            state: String
        ) throws -> URL {
            let directory = store.fileURL.deletingLastPathComponent().appendingPathComponent(
                ".jgv-recovery-clear-\(state)\(UUID().uuidString)",
                isDirectory: true
            )
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
            return directory
        }

        var baselineOnlyMoveRecovered = false
        do {
            let fixture = try preparedStore(named: "baseline-only")
            let transaction = try transactionDirectory(for: fixture.store, state: "preparing-")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            baselineOnlyMoveRecovered = try fixture.store.load() == fixture.expected
                && manager.fileExists(atPath: fixture.store.fileURL.path)
                && manager.fileExists(atPath: fixture.store.journalFileURL.path)
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            baselineOnlyMoveRecovered = false
        }

        var bothMovedWhilePreparingRecovered = false
        do {
            let fixture = try preparedStore(named: "both-uncommitted")
            let transaction = try transactionDirectory(for: fixture.store, state: "preparing-")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            bothMovedWhilePreparingRecovered = try fixture.store.load() == fixture.expected
                && manager.fileExists(atPath: fixture.store.fileURL.path)
                && manager.fileExists(atPath: fixture.store.journalFileURL.path)
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            bothMovedWhilePreparingRecovered = false
        }

        var committedDirectoryFinishedClear = false
        do {
            let fixture = try preparedStore(named: "committed")
            let transaction = try transactionDirectory(for: fixture.store, state: "committed-")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            committedDirectoryFinishedClear = fixture.store.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            committedDirectoryFinishedClear = false
        }

        var partialCommittedDeletionNeverResurrected = false
        do {
            let fixture = try preparedStore(named: "committed-partial-delete")
            let transaction = try transactionDirectory(for: fixture.store, state: "committed-")
            let archivedBaseline = transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            let archivedJournal = transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            try manager.moveItem(at: fixture.store.fileURL, to: archivedBaseline)
            try manager.moveItem(at: fixture.store.journalFileURL, to: archivedJournal)
            let immutableWasSet = setUserImmutable(true, at: archivedJournal)
            let firstOutcome = fixture.store.loadForLaunch()
            var firstAccessReportedFailure = false
            if case .readFailed = firstOutcome { firstAccessReportedFailure = true }
            let stayedCommitted = immutableWasSet
                && firstAccessReportedFailure
                && manager.fileExists(atPath: transaction.path)
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
            let immutableWasCleared = !immutableWasSet || setUserImmutable(false, at: archivedJournal)
            partialCommittedDeletionNeverResurrected = stayedCommitted
                && immutableWasCleared
                && fixture.store.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: transaction.path)
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
        } catch {
            partialCommittedDeletionNeverResurrected = false
        }

        var legacyPreparingRecovered = false
        do {
            let fixture = try preparedStore(named: "legacy-preparing")
            let transaction = try transactionDirectory(for: fixture.store, state: "")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            legacyPreparingRecovered = try fixture.store.load() == fixture.expected
                && !manager.fileExists(atPath: transaction.path)
        } catch {
            legacyPreparingRecovered = false
        }

        var legacyCommittedFinishedClear = false
        do {
            let fixture = try preparedStore(named: "legacy-committed")
            let transaction = try transactionDirectory(for: fixture.store, state: "")
            try manager.moveItem(
                at: fixture.store.fileURL,
                to: transaction.appendingPathComponent(fixture.store.fileURL.lastPathComponent)
            )
            try manager.moveItem(
                at: fixture.store.journalFileURL,
                to: transaction.appendingPathComponent(fixture.store.journalFileURL.lastPathComponent)
            )
            try Data("committed\n".utf8).write(
                to: transaction.appendingPathComponent(".committed")
            )
            legacyCommittedFinishedClear = fixture.store.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: transaction.path)
                && !manager.fileExists(atPath: fixture.store.fileURL.path)
                && !manager.fileExists(atPath: fixture.store.journalFileURL.path)
        } catch {
            legacyCommittedFinishedClear = false
        }

        return (
            baselineOnlyMoveRecovered,
            bothMovedWhilePreparingRecovered,
            committedDirectoryFinishedClear,
            partialCommittedDeletionNeverResurrected,
            legacyPreparingRecovered,
            legacyCommittedFinishedClear
        )
    }

    private static func clearTransactionSurvivesActualProcessKill(in root: URL) -> Bool {
        let manager = FileManager.default
        try? manager.removeItem(at: root)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: root, withIntermediateDirectories: true)
            let store = ProcessingSessionStore(
                fileURL: root.appendingPathComponent("pending-session.json")
            )
            let session = PendingProcessingSession(
                startedAt: Date(timeIntervalSince1970: 9_012),
                mode: .imageUpscale,
                options: ProcessingOptions(scale: 2),
                remainingInputs: [root.appendingPathComponent("input.png")]
            )
            try store.save(session)

            // A directory is accepted as a clear source but takes long enough
            // to remove recursively for the parent to kill the child after the
            // committed rename has become observable.
            try manager.createDirectory(at: store.journalFileURL, withIntermediateDirectories: false)
            for index in 0..<25_000 {
                _ = manager.createFile(
                    atPath: store.journalFileURL.appendingPathComponent("entry-\(index)").path,
                    contents: nil
                )
            }

            guard let executable = Bundle.main.executableURL else { return false }
            let child = Process()
            child.executableURL = executable
            child.arguments = ["--clear-recovery-child", store.fileURL.path]
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()

            var observedCommittedDirectory = false
            let deadline = Date().addingTimeInterval(8)
            while child.isRunning, Date() < deadline {
                let entries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
                if entries.contains(where: { $0.hasPrefix(".jgv-recovery-clear-committed-") }) {
                    observedCommittedDirectory = true
                    _ = Darwin.kill(child.processIdentifier, SIGKILL)
                    break
                }
                usleep(200)
            }
            child.waitUntilExit()
            guard observedCommittedDirectory,
                  child.terminationReason == .uncaughtSignal,
                  child.terminationStatus == SIGKILL else { return false }

            let outcome = store.loadForLaunch()
            let residue = ((try? manager.contentsOfDirectory(atPath: root.path)) ?? []).filter {
                $0.hasPrefix(".jgv-recovery-clear-")
            }
            return outcome == .noSession
                && residue.isEmpty
                && !manager.fileExists(atPath: store.fileURL.path)
                && !manager.fileExists(atPath: store.journalFileURL.path)
        } catch {
            return false
        }
    }

    private static func concurrentAtomicCommitsPreserveEveryOutput(
        in parentDirectory: URL,
        rounds: Int
    ) -> Bool {
        let manager = FileManager.default
        let firstPayload = Data("first-payload".utf8)
        let secondPayload = Data("second-payload".utf8)

        for round in 0..<rounds {
            let roundDirectory = parentDirectory.appendingPathComponent(
                ".atomic-race-\(round)",
                isDirectory: true
            )
            do {
                try manager.createDirectory(at: roundDirectory, withIntermediateDirectories: false)
                let stagedOutputs = [
                    roundDirectory.appendingPathComponent(".first.png"),
                    roundDirectory.appendingPathComponent(".second.png"),
                ]
                try firstPayload.write(to: stagedOutputs[0])
                try secondPayload.write(to: stagedOutputs[1])

                let preferredDestination = roundDirectory.appendingPathComponent("result.png")
                let recorder = ConcurrentCommitRecorder()
                let ready = DispatchGroup()
                let finished = DispatchGroup()
                let start = DispatchSemaphore(value: 0)
                for stagedOutput in stagedOutputs {
                    ready.enter()
                    finished.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        ready.leave()
                        start.wait()
                        recorder.record(Result {
                            try AtomicOutputCommitter.commit(
                                stagedOutput: stagedOutput,
                                preferredDestination: preferredDestination
                            )
                        })
                        finished.leave()
                    }
                }
                ready.wait()
                stagedOutputs.forEach { _ in start.signal() }
                finished.wait()

                let result = recorder.snapshot()
                let outputPaths = Set(result.outputs.map { $0.standardizedFileURL.path })
                let outputPayloads = Set(result.outputs.compactMap { try? Data(contentsOf: $0) })
                guard result.errorCount == 0,
                      outputPaths.count == 2,
                      outputPayloads == Set([firstPayload, secondPayload]) else {
                    return false
                }
                try manager.removeItem(at: roundDirectory)
            } catch {
                return false
            }
        }
        return true
    }

}
