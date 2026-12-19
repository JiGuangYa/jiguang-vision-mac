import Dispatch
import Foundation
import JiGuangVisionCore

private final class InstallerTestSignal: @unchecked Sendable {
    private let lock = NSLock()
    private let releaseSemaphore = DispatchSemaphore(value: 0)
    private var storage = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func signal() {
        lock.lock()
        storage = true
        lock.unlock()
    }

    func signalAndWaitForRelease() {
        signal()
        releaseSemaphore.wait()
    }

    func release() {
        releaseSemaphore.signal()
    }
}

extension SelfTest {
    static func runGenerativeModelInstallerTests(into failures: inout [String]) async {
        check(GenerativeModelInstaller.expectedArtifactCount == 16, "模型安装器精确校验 16 个 Core ML 文件", into: &failures)
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "JiGuang/models/vosr-coreml/file.bin\n") == nil,
            "模型 ZIP 接受安全相对路径",
            into: &failures
        )
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "../escape.bin\n") == "../escape.bin",
            "模型 ZIP 拒绝父目录穿越",
            into: &failures
        )
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "/tmp/escape.bin\n") == "/tmp/escape.bin",
            "模型 ZIP 拒绝绝对路径",
            into: &failures
        )
        check(
            GenerativeModelInstaller.firstUnsafeArchivePath(in: "C:\\escape.bin\n") == "C:\\escape.bin",
            "模型 ZIP 拒绝盘符路径",
            into: &failures
        )
        let installerFixture = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-installer-selftest-\(UUID().uuidString)", isDirectory: true)
        let fixtureModelRoot = installerFixture.appendingPathComponent("models/vosr-coreml", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: fixtureModelRoot.appendingPathComponent("VOSRSD2Encoder.mlmodelc", isDirectory: true),
            withIntermediateDirectories: true
        )
        check(
            GenerativeModelInstaller.resolveBundleRoot(in: installerFixture) == fixtureModelRoot,
            "模型安装器识别标准目录结构",
            into: &failures
        )
        try? FileManager.default.removeItem(at: installerFixture)
        let installerCancellationBoundary = generativeInstallerCancellationBoundaryIsAtomic()
        check(
            installerCancellationBoundary.beforeCommitPreservedDestination,
            "模型安装交换前取消保留原目的目录并清理暂存",
            into: &failures
        )
        check(
            installerCancellationBoundary.afterCommitReturnedSuccess,
            "模型安装进入不可中断交换后完整提交并返回成功",
            into: &failures
        )
        let outer = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-gate-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outer) }
        let sentinels = [
            ".vosr-coreml-stage-\(UUID())",
            "vosr-coreml.previous.1700000000-\(UUID())",
            "vosr-coreml.previous.1750000000-\(UUID())",
        ]
        for name in sentinels {
            let directory = outer.appendingPathComponent(name, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? Data(name.utf8).write(to: directory.appendingPathComponent("payload"))
        }
        let installerActiveGate = await generativeInstallerActiveGateAndTaskCancellationWork(in: outer)
        check(
            (try? FileManager.default.contentsOfDirectory(atPath: outer.path).sorted()) == sentinels.sorted()
                && sentinels.allSatisfy { name in
                    (try? Data(contentsOf: outer.appendingPathComponent("\(name)/payload"))) == Data(name.utf8)
                },
            "模型安装并发自检不在外层临时目录留锁或改动同名暂存和备份哨兵",
            into: &failures
        )
        check(
            installerActiveGate.concurrentInstallWasRejected,
            "模型安装器确定性拒绝同实例并发安装",
            into: &failures
        )
        check(
            installerActiveGate.taskCancellationPropagated,
            "Task.cancel 通过安装器取消处理传播到准备阶段",
            into: &failures
        )
        let installerTaskCancellationBoundary = await generativeInstallerTaskCancellationBoundaryIsAtomic()
        check(
            installerTaskCancellationBoundary.beforeCommitWasCancelled,
            "Task.cancel 在交换前取消并保留旧模型",
            into: &failures
        )
        check(
            installerTaskCancellationBoundary.afterCommitReturnedSuccess,
            "Task.cancel 在交换开始后不改写成功终态",
            into: &failures
        )
        let alreadyInstalledBoundary = generativeInstallerAlreadyInstalledBoundaryIsLinearized()
        check(
            alreadyInstalledBoundary.beforeCompletionWasCancelled,
            "已安装快速返回在成功边界前响应取消",
            into: &failures
        )
        check(
            alreadyInstalledBoundary.afterCompletionReturnedSuccess,
            "已安装快速返回在成功边界后拒绝假取消",
            into: &failures
        )
        let postValidationRecovery = generativeInstallerPostValidationFailureRecoversSafely()
        check(
            postValidationRecovery.backupWasRestored,
            "模型安装后复核失败时恢复旧模型备份",
            into: &failures
        )
        check(
            postValidationRecovery.badDestinationWasQuarantined,
            "无旧备份且安装后复核失败时隔离坏模型",
            into: &failures
        )
        let destinationLock = await generativeInstallerDestinationLockExcludesOtherInstances()
        check(
            destinationLock.secondInstanceWasRejected,
            "模型安装目标锁跨实例非阻塞拒绝并发安装",
            into: &failures
        )
        check(
            destinationLock.lockWasReleased,
            "模型安装目标锁在任务终止后可重新获取",
            into: &failures
        )
        check(
            GenerativeModelInstaller.interruptedSystemCallAttemptCountForTest(interruptionCount: 3) == 4,
            "模型安装锁、原子改名与目录同步共享 EINTR 重试语义",
            into: &failures
        )
        let atomicExchangeRecovery = generativeInstallerAtomicExchangeResiduesRecover()
        check(
            atomicExchangeRecovery.archiveFailurePreservedSuccess,
            "原子交换后备份归档失败不伪报且保留旧模型",
            into: &failures
        )
        check(
            atomicExchangeRecovery.crashResidueWasRecovered,
            "原子交换后崩溃残留可归档恢复",
            into: &failures
        )
        check(
            atomicExchangeRecovery.firstInstallRaceWasExclusive,
            "首次安装竞态不覆盖并发出现的目标",
            into: &failures
        )
        check(
            generativeInstallerAbandonedStagingRecoveryCleans(),
            "目标锁恢复流程清理无交换标记的废弃暂存目录",
            into: &failures
        )
        let recoverySyncOrdering = await generativeInstallerRecoverySyncOrderingIsDurable()
        check(
            recoverySyncOrdering.markerSurvivedFailedParentSync,
            "恢复父目录持久化失败时保留交换标记供下次重试",
            into: &failures
        )
        check(
            recoverySyncOrdering.retrySyncedBeforeMarkerRemoval,
            "暂存已归档的恢复重试先持久化父目录再删除标记",
            into: &failures
        )
        check(
            recoverySyncOrdering.entrySyncFailureBlockedRecovery,
            "持锁入口父目录持久化失败时不恢复、不清标记且不快速成功",
            into: &failures
        )
        check(
            generativeInstallerBackupDurabilityFailureRestoresOldModel(),
            "备份目录持久化失败时原子恢复旧模型，说明新模型已校验并报告保留路径",
            into: &failures
        )
        check(
            generativeInstallerDurabilityRollbackFailureWarnsTruthfully(),
            "持久化失败且原子回滚失败时保留新模型并显式警告",
            into: &failures
        )
    }

    private static func generativeInstallerActiveGateAndTaskCancellationWork(in temporaryDirectory: URL) async -> (
        concurrentInstallWasRejected: Bool,
        taskCancellationPropagated: Bool
    ) {
        let installer = GenerativeModelInstaller()
        let started = InstallerTestSignal()
        let holdingTask = Task {
            try await installer.holdActiveInstallationUntilCancelledForTest {
                started.signal()
            }
        }
        let startDeadline = Date().addingTimeInterval(1)
        while !started.isSet, Date() < startDeadline {
            await Task.yield()
        }
        guard started.isSet else {
            holdingTask.cancel()
            _ = try? await holdingTask.value
            return (false, false)
        }

        let root = temporaryDirectory.appendingPathComponent("installer-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let missingSource = root.appendingPathComponent("missing-source")
        let unusedDestination = root.appendingPathComponent("models/vosr-coreml", isDirectory: true)
        let concurrentInstallWasRejected: Bool
        do {
            _ = try await installer.install(
                from: missingSource,
                destination: unusedDestination,
                progress: { _ in }
            )
            concurrentInstallWasRejected = false
        } catch let error as GenerativeModelInstallError {
            concurrentInstallWasRejected = error == .installationInProgress
                && error.errorDescription?.contains("正在进行") == true
                && !FileManager.default.fileExists(atPath: unusedDestination.path)
        } catch {
            concurrentInstallWasRejected = false
        }

        holdingTask.cancel()
        let cancellationReachedPreparation: Bool
        do {
            try await holdingTask.value
            cancellationReachedPreparation = false
        } catch is CancellationError {
            cancellationReachedPreparation = true
        } catch {
            cancellationReachedPreparation = false
        }
        let gateWasReleased: Bool
        do {
            _ = try await installer.install(
                from: missingSource,
                destination: unusedDestination,
                progress: { _ in }
            )
            gateWasReleased = true
        } catch GenerativeModelInstallError.installationInProgress {
            gateWasReleased = false
        } catch {
            gateWasReleased = true
        }
        return (concurrentInstallWasRejected, cancellationReachedPreparation && gateWasReleased)
    }

    private static func generativeInstallerDestinationLockExcludesOtherInstances() async -> (
        secondInstanceWasRejected: Bool,
        lockWasReleased: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-destination-lock-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("vosr-coreml", isDirectory: true)
        let missingSource = root.appendingPathComponent("missing-source")
        defer { try? manager.removeItem(at: root) }

        let firstInstaller = GenerativeModelInstaller()
        let secondInstaller = GenerativeModelInstaller()
        let started = InstallerTestSignal()
        let holdingTask = Task {
            try await firstInstaller.holdDestinationInstallationLockUntilCancelledForTest(
                at: destination,
                onStarted: { started.signal() }
            )
        }
        let lockWasAcquired = await waitForInstallerSignal(started, timeout: 1)
        guard lockWasAcquired else {
            holdingTask.cancel()
            _ = try? await holdingTask.value
            return (false, false)
        }

        let secondInstanceWasRejected: Bool
        do {
            _ = try await secondInstaller.install(
                from: missingSource,
                destination: destination,
                progress: { _ in }
            )
            secondInstanceWasRejected = false
        } catch GenerativeModelInstallError.installationInProgress {
            secondInstanceWasRejected = !manager.fileExists(atPath: destination.path)
        } catch {
            secondInstanceWasRejected = false
        }

        holdingTask.cancel()
        _ = try? await holdingTask.value
        let lockWasReleased: Bool
        do {
            _ = try await secondInstaller.install(
                from: missingSource,
                destination: destination,
                progress: { _ in }
            )
            lockWasReleased = true
        } catch GenerativeModelInstallError.installationInProgress {
            lockWasReleased = false
        } catch {
            lockWasReleased = true
        }
        return (secondInstanceWasRejected, lockWasReleased)
    }

    private static func generativeInstallerAtomicExchangeResiduesRecover() -> (
        archiveFailurePreservedSuccess: Bool,
        crashResidueWasRecovered: Bool,
        firstInstallRaceWasExclusive: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-atomic-exchange-\(UUID().uuidString)", isDirectory: true)
        let oldPayload = Data("old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        let archiveParent = root.appendingPathComponent("archive-failure", isDirectory: true)
        let archiveSource = archiveParent.appendingPathComponent("source", isDirectory: true)
        let archiveDestination = archiveParent.appendingPathComponent("destination", isDirectory: true)
        do {
            try manager.createDirectory(at: archiveSource, withIntermediateDirectories: true)
            try manager.createDirectory(at: archiveDestination, withIntermediateDirectories: true)
            try newPayload.write(to: archiveSource.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: archiveDestination.appendingPathComponent("old-model.bin"))
        } catch {
            return (false, false, false)
        }
        let archiveResult = try? GenerativeModelInstaller.installPreparedBundleWithBackupArchiveFailureForTest(
            from: archiveSource,
            to: archiveDestination
        )
        let residualBackup = archiveResult?.backupURL
        let markerBeforeRecovery = ((try? manager.contentsOfDirectory(atPath: archiveDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let residueWasTruthfullyReturned = archiveResult?.installedURL.standardizedFileURL
                == archiveDestination.standardizedFileURL
            && (try? Data(contentsOf: archiveDestination.appendingPathComponent("new-model.bin"))) == newPayload
            && archiveResult?.warning?.contains("旧模型暂时保留") == true
            && residualBackup?.lastPathComponent.hasPrefix(".vosr-coreml-stage-") == true
            && residualBackup.map {
                (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
            } == true
            && markerBeforeRecovery
        let recoveredArchiveBackups = try? GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
            at: archiveDestination
        )
        let recoveredArchive = recoveredArchiveBackups?.first
        let markerAfterRecovery = ((try? manager.contentsOfDirectory(atPath: archiveDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let archiveFailurePreservedSuccess = residueWasTruthfullyReturned
            && recoveredArchiveBackups?.count == 1
            && recoveredArchive.map {
                (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
            } == true
            && residualBackup.map { !manager.fileExists(atPath: $0.path) } == true
            && !markerAfterRecovery

        let crashParent = root.appendingPathComponent("crash", isDirectory: true)
        let crashSource = crashParent.appendingPathComponent("source", isDirectory: true)
        let crashDestination = crashParent.appendingPathComponent("destination", isDirectory: true)
        do {
            try manager.createDirectory(at: crashSource, withIntermediateDirectories: true)
            try manager.createDirectory(at: crashDestination, withIntermediateDirectories: true)
            try newPayload.write(to: crashSource.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: crashDestination.appendingPathComponent("old-model.bin"))
        } catch {
            return (archiveFailurePreservedSuccess, false, false)
        }
        let simulatedCrashWasRaised: Bool
        do {
            try GenerativeModelInstaller.installPreparedBundleSimulatingCrashAfterExchangeForTest(
                from: crashSource,
                to: crashDestination
            )
            simulatedCrashWasRaised = false
        } catch {
            simulatedCrashWasRaised = true
        }
        let crashMarkerWasPresent = ((try? manager.contentsOfDirectory(atPath: crashDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let recoveredCrashBackups = try? GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
            at: crashDestination
        )
        let crashMarkerRemains = ((try? manager.contentsOfDirectory(atPath: crashDestination.path)) ?? [])
            .contains(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        let crashResidueWasRecovered = simulatedCrashWasRaised
            && crashMarkerWasPresent
            && (try? Data(contentsOf: crashDestination.appendingPathComponent("new-model.bin"))) == newPayload
            && recoveredCrashBackups?.count == 1
            && recoveredCrashBackups?.first.map {
                (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
            } == true
            && !crashMarkerRemains

        let raceParent = root.appendingPathComponent("first-race", isDirectory: true)
        let raceSource = raceParent.appendingPathComponent("source", isDirectory: true)
        let raceDestination = raceParent.appendingPathComponent("destination", isDirectory: true)
        let competingPayload = Data("competing-model".utf8)
        do {
            try manager.createDirectory(at: raceSource, withIntermediateDirectories: true)
            try newPayload.write(to: raceSource.appendingPathComponent("new-model.bin"))
        } catch {
            return (archiveFailurePreservedSuccess, crashResidueWasRecovered, false)
        }
        let raceWasRejected: Bool
        do {
            try GenerativeModelInstaller.installPreparedBundleWithFirstInstallRaceForTest(
                from: raceSource,
                to: raceDestination,
                competingPayload: competingPayload
            )
            raceWasRejected = false
        } catch {
            raceWasRejected = true
        }
        let raceEntries = (try? manager.contentsOfDirectory(atPath: raceParent.path)) ?? []
        let firstInstallRaceWasExclusive = raceWasRejected
            && (try? Data(contentsOf: raceDestination.appendingPathComponent("competitor.bin"))) == competingPayload
            && !manager.fileExists(atPath: raceDestination.appendingPathComponent("new-model.bin").path)
            && !raceEntries.contains(where: { $0.hasPrefix(".vosr-coreml-stage-") })

        return (archiveFailurePreservedSuccess, crashResidueWasRecovered, firstInstallRaceWasExclusive)
    }

    private static func generativeInstallerAbandonedStagingRecoveryCleans() -> Bool {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-abandoned-stage-\(UUID().uuidString)", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let staging = root.appendingPathComponent(
            ".vosr-coreml-stage-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? manager.removeItem(at: root) }
        do {
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data("abandoned-new-model".utf8).write(to: staging.appendingPathComponent("payload.bin"))
            let backups = try GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
                at: destination
            )
            return backups.isEmpty && !manager.fileExists(atPath: staging.path)
        } catch {
            return false
        }
    }

    private static func generativeInstallerRecoverySyncOrderingIsDurable() async -> (
        markerSurvivedFailedParentSync: Bool,
        retrySyncedBeforeMarkerRemoval: Bool,
        entrySyncFailureBlockedRecovery: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-recovery-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let oldPayload = Data("known-good-old-model".utf8)
        let newPayload = Data("new-model".utf8)

        let recoveryParent = root.appendingPathComponent("marker-retry", isDirectory: true)
        let recoverySource = recoveryParent.appendingPathComponent("source", isDirectory: true)
        let recoveryDestination = recoveryParent.appendingPathComponent("destination", isDirectory: true)
        do {
            try manager.createDirectory(at: recoverySource, withIntermediateDirectories: true)
            try manager.createDirectory(at: recoveryDestination, withIntermediateDirectories: true)
            try newPayload.write(to: recoverySource.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: recoveryDestination.appendingPathComponent("old-model.bin"))
            try GenerativeModelInstaller.installPreparedBundleSimulatingCrashAfterExchangeForTest(
                from: recoverySource,
                to: recoveryDestination
            )
            return (false, false, false)
        } catch {
            // The injected post-exchange crash is the fixture setup.
        }
        let markerNameBeforeFailure = ((try? manager.contentsOfDirectory(atPath: recoveryDestination.path)) ?? [])
            .first(where: { $0.hasPrefix(".jgv-vosr-swap-") })
        guard let markerNameBeforeFailure else { return (false, false, false) }
        let failedRecoveryWasReported: Bool
        do {
            _ = try GenerativeModelInstaller.recoverInterruptedAtomicExchangeFailingParentSyncForTest(
                at: recoveryDestination
            )
            failedRecoveryWasReported = false
        } catch let error as GenerativeModelInstallError {
            failedRecoveryWasReported = error.localizedDescription.contains("已保留恢复标记等待重试")
        } catch {
            failedRecoveryWasReported = false
        }
        let markerAfterFailure = recoveryDestination.appendingPathComponent(markerNameBeforeFailure)
        let archivedOldModel = ((try? manager.contentsOfDirectory(
            at: recoveryParent,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        )) ?? []).first {
            $0.lastPathComponent.hasPrefix("vosr-coreml.previous.")
                && (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
        }
        let markerSurvivedFailedParentSync = failedRecoveryWasReported
            && manager.fileExists(atPath: markerAfterFailure.path)
            && archivedOldModel != nil

        let retryBackups = try? GenerativeModelInstaller.recoverInterruptedAtomicExchangeForTest(
            at: recoveryDestination
        )
        let retrySyncedBeforeMarkerRemoval = markerSurvivedFailedParentSync
            && retryBackups?.isEmpty == true
            && !manager.fileExists(atPath: markerAfterFailure.path)
            && archivedOldModel.map { manager.fileExists(atPath: $0.path) } == true

        let entryParent = root.appendingPathComponent("entry", isDirectory: true)
        let entryDestination = entryParent.appendingPathComponent("destination", isDirectory: true)
        let entryMarker = entryDestination.appendingPathComponent(
            ".jgv-vosr-swap-\(UUID().uuidString)"
        )
        do {
            try manager.createDirectory(at: entryDestination, withIntermediateDirectories: true)
            guard manager.createFile(atPath: entryMarker.path, contents: Data("marker".utf8)) else {
                return (markerSurvivedFailedParentSync, retrySyncedBeforeMarkerRemoval, false)
            }
        } catch {
            return (markerSurvivedFailedParentSync, retrySyncedBeforeMarkerRemoval, false)
        }
        let entryFailureWasReported: Bool
        do {
            _ = try await GenerativeModelInstaller().installWithEntryParentSyncFailureForTest(
                from: entryDestination,
                to: entryDestination
            )
            entryFailureWasReported = false
        } catch let error as GenerativeModelInstallError {
            entryFailureWasReported = error.localizedDescription.contains("未执行恢复或快速返回")
        } catch {
            entryFailureWasReported = false
        }
        let entrySyncFailureBlockedRecovery = entryFailureWasReported
            && manager.fileExists(atPath: entryMarker.path)
        return (
            markerSurvivedFailedParentSync,
            retrySyncedBeforeMarkerRemoval,
            entrySyncFailureBlockedRecovery
        )
    }

    private static func generativeInstallerBackupDurabilityFailureRestoresOldModel() -> Bool {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-backup-durability-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let oldPayload = Data("known-good-old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: source.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: destination.appendingPathComponent("old-model.bin"))
        } catch {
            return false
        }

        let failureDescription: String
        do {
            _ = try GenerativeModelInstaller.installPreparedBundleWithBackupDurabilityFailureForTest(
                from: source,
                to: destination
            )
            return false
        } catch let error as GenerativeModelInstallError {
            failureDescription = error.localizedDescription
        } catch {
            return false
        }

        let parentEntries = ((try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        )) ?? [])
        let retainedNewModel = parentEntries.first {
            $0.lastPathComponent.hasPrefix("vosr-coreml.previous.")
        }
        return failureDescription.contains("备份目录持久化失败")
            && failureDescription.contains("已原子恢复旧模型")
            && failureDescription.contains("新模型内容已通过校验")
            && !failureDescription.contains("失效")
            && (try? Data(contentsOf: destination.appendingPathComponent("old-model.bin"))) == oldPayload
            && !manager.fileExists(atPath: destination.appendingPathComponent("new-model.bin").path)
            && retainedNewModel.map {
                failureDescription.contains(root.appendingPathComponent($0.lastPathComponent).path)
                    && (try? Data(contentsOf: $0.appendingPathComponent("new-model.bin"))) == newPayload
            } == true
            && !parentEntries.contains(where: { $0.lastPathComponent.hasPrefix(".vosr-coreml-stage-") })
    }

    private static func generativeInstallerDurabilityRollbackFailureWarnsTruthfully() -> Bool {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-rollback-warning-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let oldPayload = Data("known-good-old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: source.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: destination.appendingPathComponent("old-model.bin"))
            let result = try GenerativeModelInstaller.installPreparedBundleWithDurabilityRollbackFailureForTest(
                from: source,
                to: destination
            )
            return result.warning?.contains("无法原子恢复") == true
                && (try? Data(contentsOf: destination.appendingPathComponent("new-model.bin"))) == newPayload
                && !manager.fileExists(atPath: destination.appendingPathComponent("old-model.bin").path)
                && result.backupURL.map {
                    (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
                } == true
        } catch {
            return false
        }
    }

    private static func generativeInstallerTaskCancellationBoundaryIsAtomic() async -> (
        beforeCommitWasCancelled: Bool,
        afterCommitReturnedSuccess: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-task-cancellation-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let sourceFile = source.appendingPathComponent("new-model.bin")
        let destinationFile = destination.appendingPathComponent("old-model.bin")
        let oldPayload = Data("old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: sourceFile)
            try oldPayload.write(to: destinationFile)
        } catch {
            return (false, false)
        }

        let installer = GenerativeModelInstaller()
        let earlyBarrier = InstallerTestSignal()
        let earlyTask = Task {
            try await installer.installPreparedBundleForTaskCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .beforeCommit,
                onCancellationPoint: { earlyBarrier.signalAndWaitForRelease() }
            )
        }
        let earlyReached = await waitForInstallerSignal(earlyBarrier, timeout: 1)
        earlyTask.cancel()
        earlyBarrier.release()
        let earlyThrewCancellation: Bool
        do {
            _ = try await earlyTask.value
            earlyThrewCancellation = false
        } catch is CancellationError {
            earlyThrewCancellation = true
        } catch {
            earlyThrewCancellation = false
        }
        let entriesAfterEarlyCancellation = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let beforeCommitWasCancelled = earlyReached
            && earlyThrewCancellation
            && (try? Data(contentsOf: destinationFile)) == oldPayload
            && !manager.fileExists(atPath: destination.appendingPathComponent("new-model.bin").path)
            && !entriesAfterEarlyCancellation.contains(where: {
                $0.hasPrefix(".vosr-coreml-stage-") || $0.hasPrefix("vosr-coreml.previous.")
            })

        let lateBarrier = InstallerTestSignal()
        let lateTask = Task {
            try await installer.installPreparedBundleForTaskCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .afterCommitStarted,
                onCancellationPoint: { lateBarrier.signalAndWaitForRelease() }
            )
        }
        let lateReached = await waitForInstallerSignal(lateBarrier, timeout: 1)
        lateTask.cancel()
        lateBarrier.release()
        let lateResult = try? await lateTask.value
        let installedFile = destination.appendingPathComponent("new-model.bin")
        let backupContainsOldModel = lateResult?.backupURL.map {
            (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
        } ?? false
        let remainingEntries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let afterCommitReturnedSuccess = lateReached
            && lateResult?.installedURL.standardizedFileURL == destination.standardizedFileURL
            && (try? Data(contentsOf: installedFile)) == newPayload
            && backupContainsOldModel
            && !remainingEntries.contains(where: { $0.hasPrefix(".vosr-coreml-stage-") })

        return (beforeCommitWasCancelled, afterCommitReturnedSuccess)
    }

    private static func waitForInstallerSignal(
        _ signal: InstallerTestSignal,
        timeout: TimeInterval
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !signal.isSet, Date() < deadline {
            await Task.yield()
        }
        return signal.isSet
    }

    private static func generativeInstallerAlreadyInstalledBoundaryIsLinearized() -> (
        beforeCompletionWasCancelled: Bool,
        afterCompletionReturnedSuccess: Bool
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-already-installed-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("models/vosr-coreml", isDirectory: true)
        let beforeCompletionWasCancelled: Bool
        do {
            _ = try GenerativeModelInstaller.completeAlreadyInstalledForCancellationTest(
                at: destination,
                cancelBeforeCompletion: true
            )
            beforeCompletionWasCancelled = false
        } catch is CancellationError {
            beforeCompletionWasCancelled = true
        } catch {
            beforeCompletionWasCancelled = false
        }
        let lateOutcome = try? GenerativeModelInstaller.completeAlreadyInstalledForCancellationTest(
            at: destination,
            cancelBeforeCompletion: false
        )
        let afterCompletionReturnedSuccess = lateOutcome?.result.wasAlreadyInstalled == true
            && lateOutcome?.result.installedURL.standardizedFileURL == destination.standardizedFileURL
            && lateOutcome?.cancellationWasAccepted == false
        return (beforeCompletionWasCancelled, afterCompletionReturnedSuccess)
    }

    private static func generativeInstallerPostValidationFailureRecoversSafely() -> (
        backupWasRestored: Bool,
        badDestinationWasQuarantined: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-post-validation-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: root) }

        let restoreParent = root.appendingPathComponent("restore", isDirectory: true)
        let restoreDestination = restoreParent.appendingPathComponent("vosr-coreml", isDirectory: true)
        let restoreBackup = restoreParent.appendingPathComponent("vosr-coreml.previous", isDirectory: true)
        let newPayload = Data("invalid-new-model".utf8)
        let oldPayload = Data("known-good-old-model".utf8)
        do {
            try manager.createDirectory(at: restoreDestination, withIntermediateDirectories: true)
            try manager.createDirectory(at: restoreBackup, withIntermediateDirectories: true)
            try newPayload.write(to: restoreDestination.appendingPathComponent("new-model.bin"))
            try oldPayload.write(to: restoreBackup.appendingPathComponent("old-model.bin"))
        } catch {
            return (false, false)
        }
        let restoreFailureWasReported: Bool
        do {
            try GenerativeModelInstaller.failCommittedInstallationValidationForTest(
                at: restoreDestination,
                backup: restoreBackup
            )
            restoreFailureWasReported = false
        } catch let error as GenerativeModelInstallError {
            if case .installationFailed = error {
                restoreFailureWasReported = error.localizedDescription.contains("恢复旧模型")
            } else {
                restoreFailureWasReported = false
            }
        } catch {
            restoreFailureWasReported = false
        }
        let restoreEntries = (try? manager.contentsOfDirectory(atPath: restoreParent.path)) ?? []
        let backupWasRestored = restoreFailureWasReported
            && (try? Data(contentsOf: restoreDestination.appendingPathComponent("old-model.bin"))) == oldPayload
            && !manager.fileExists(atPath: restoreDestination.appendingPathComponent("new-model.bin").path)
            && !manager.fileExists(atPath: restoreBackup.path)
            && !restoreEntries.contains(where: { $0.hasPrefix(".vosr-coreml-failed-") })

        let quarantineParent = root.appendingPathComponent("quarantine", isDirectory: true)
        let quarantineDestination = quarantineParent.appendingPathComponent("vosr-coreml", isDirectory: true)
        do {
            try manager.createDirectory(at: quarantineDestination, withIntermediateDirectories: true)
            try newPayload.write(to: quarantineDestination.appendingPathComponent("new-model.bin"))
        } catch {
            return (backupWasRestored, false)
        }
        let quarantineFailureWasReported: Bool
        do {
            try GenerativeModelInstaller.failCommittedInstallationValidationForTest(
                at: quarantineDestination,
                backup: nil
            )
            quarantineFailureWasReported = false
        } catch let error as GenerativeModelInstallError {
            if case .installationFailed = error {
                quarantineFailureWasReported = error.localizedDescription.contains("已隔离")
            } else {
                quarantineFailureWasReported = false
            }
        } catch {
            quarantineFailureWasReported = false
        }
        let quarantineEntries = ((try? manager.contentsOfDirectory(
            at: quarantineParent,
            includingPropertiesForKeys: nil
        )) ?? []).filter { $0.lastPathComponent.hasPrefix(".vosr-coreml-failed-") }
        let quarantinedPayload = quarantineEntries.first.flatMap {
            try? Data(contentsOf: $0.appendingPathComponent("new-model.bin"))
        }
        let badDestinationWasQuarantined = quarantineFailureWasReported
            && !manager.fileExists(atPath: quarantineDestination.path)
            && quarantineEntries.count == 1
            && quarantinedPayload == newPayload

        return (backupWasRestored, badDestinationWasQuarantined)
    }

    private static func generativeInstallerCancellationBoundaryIsAtomic() -> (
        beforeCommitPreservedDestination: Bool,
        afterCommitReturnedSuccess: Bool
    ) {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("jgv-installer-cancellation-selftest-\(UUID().uuidString)", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let sourceFile = source.appendingPathComponent("new-model.bin")
        let destinationFile = destination.appendingPathComponent("old-model.bin")
        let oldPayload = Data("old-model".utf8)
        let newPayload = Data("new-model".utf8)
        defer { try? manager.removeItem(at: root) }

        do {
            try manager.createDirectory(at: source, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            try newPayload.write(to: sourceFile)
            try oldPayload.write(to: destinationFile)
        } catch {
            return (false, false)
        }

        let cancelledBeforeCommit: Bool
        do {
            _ = try GenerativeModelInstaller.installPreparedBundleForCancellationTest(
                from: source,
                to: destination,
                cancellingAt: .beforeCommit
            )
            cancelledBeforeCommit = false
        } catch is CancellationError {
            cancelledBeforeCommit = true
        } catch {
            cancelledBeforeCommit = false
        }
        let entriesAfterEarlyCancellation = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let beforeCommitPreservedDestination = cancelledBeforeCommit
            && (try? Data(contentsOf: destinationFile)) == oldPayload
            && !manager.fileExists(atPath: destination.appendingPathComponent("new-model.bin").path)
            && !entriesAfterEarlyCancellation.contains(where: {
                $0.hasPrefix(".vosr-coreml-stage-") || $0.hasPrefix("vosr-coreml.previous.")
            })

        let lateOutcome = try? GenerativeModelInstaller.installPreparedBundleForCancellationTest(
            from: source,
            to: destination,
            cancellingAt: .afterCommitStarted
        )
        let installedFile = destination.appendingPathComponent("new-model.bin")
        let backupContainsOldModel = lateOutcome?.result.backupURL.map {
            (try? Data(contentsOf: $0.appendingPathComponent("old-model.bin"))) == oldPayload
        } ?? false
        let remainingEntries = (try? manager.contentsOfDirectory(atPath: root.path)) ?? []
        let afterCommitReturnedSuccess = lateOutcome?.cancellationWasAccepted == false
            && lateOutcome?.result.installedURL.standardizedFileURL == destination.standardizedFileURL
            && (try? Data(contentsOf: installedFile)) == newPayload
            && backupContainsOldModel
            && !remainingEntries.contains(where: { $0.hasPrefix(".vosr-coreml-stage-") })

        return (beforeCommitPreservedDestination, afterCommitReturnedSuccess)
    }

}
