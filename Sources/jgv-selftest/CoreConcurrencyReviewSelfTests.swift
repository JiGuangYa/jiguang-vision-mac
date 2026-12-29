import Foundation
import JiGuangVisionCore

private final class CommitRaceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var outputs: [URL] = []
    private var errors: [String] = []

    func record(_ result: Result<URL, Error>) {
        lock.lock()
        defer { lock.unlock() }
        switch result {
        case .success(let output): outputs.append(output)
        case .failure(let error): errors.append(DurableFileSystem.describe(error))
        }
    }

    func snapshot() -> (outputs: [URL], errors: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (outputs, errors)
    }
}

private final class LockedProgressUpdates: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [ProgressUpdate] = []

    func append(_ update: ProgressUpdate) {
        lock.withLock { storage.append(update) }
    }

    var values: [ProgressUpdate] { lock.withLock { storage } }
}

/// Regression checks for the 2026-11-12 core concurrency and recovery review
/// (docs/reviews/2026-11-12-core-concurrency-review.md). Each check names the
/// finding it pins down.
extension SelfTest {
    static func runCoreConcurrencyReviewTests(into failures: inout [String]) async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("jgv-core-review-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        checkSnapshotKeepsJournalFacts(root: root, into: &failures)
        checkCommitWithoutExclusiveRename(root: root, into: &failures)
        await checkMuxKeepsVideoStartOffset(root: root, into: &failures)
        checkChunkPlanRespectsStorageBudget(root: root, into: &failures)
        checkCleanupScope(root: root, into: &failures)
        checkRIFEProgress(root: root, into: &failures)
    }

    /// V4: rife-ncnn-vulkan prints no percentages and, without -v, nothing
    /// per frame, so the interpolation stage never moved the progress bar.
    /// With -v it prints one "... -> <output> done" line per generated frame
    /// (lines below are copied from the bundled binary, out of order as it
    /// writes them).
    private static func checkRIFEProgress(root: URL, into failures: inout [String]) {
        let arguments = MediaProcessor.rifeArguments(
            input: root, output: root, generatedFrameCount: 6, model: root
        )
        let updates = LockedProgressUpdates()
        let forward = MediaProcessor().rifeProgressForwarder(
            start: 0.2, end: 0.8, stage: "RIFE", generatedFrameCount: 6, progress: updates.append
        )
        forward("""
        in/00000001.png in/00000002.png 0.000000 -> out/00000001.png done
        in/00000002.png in/00000003.png 0.000000 -> out/00000003.png done
        in/00000002.png in/00000003.png 1.000000 -> out/00000005.png done

        """)
        forward("""
        in/00000002.png in/00000003.png 1.000000 -> out/00000006.png done
        in/00000002.png in/00000003.png 0.500000 -> out/00000004.png done
        in/00000001.png in/00000002.png 0.500000 -> out/00000002.png done

        """)
        let progress = updates.values.filter { $0.kind == .stage }
        check(
            arguments.contains("-v")
                && progress.count >= 3
                && abs((progress.last?.fraction ?? 0) - 0.8) < 1e-9
                && progress.last?.detail.contains("6/6") == true
                && zip(progress, progress.dropFirst()).allSatisfy { $0.fraction <= $1.fraction },
            "V4 RIFE 补帧按真实生成帧数推进进度：\(progress.map(\.detail))",
            into: &failures
        )
    }

    /// RC5a/RC5b/RC1: recovery cleanup scope.
    private static func checkCleanupScope(root: URL, into failures: inout [String]) {
        let manager = FileManager.default
        let directory = root.appendingPathComponent("cleanup-scope", isDirectory: true)
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        func makeWorkDirectory(in outputFolder: URL, kind: String) -> URL {
            let work = outputFolder.appendingPathComponent(".jgv-\(kind)-\(UUID().uuidString)", isDirectory: true)
            try? manager.createDirectory(at: work, withIntermediateDirectories: true)
            let frame = kind == "video" ? "context_00000.png" : "frame.png"
            try? Data(count: 1_024).write(to: work.appendingPathComponent(frame))
            return work
        }
        // A directory name alone is not evidence of ownership. Use the same
        // lock and input/owner markers as a job killed during encoder preflight.
        func markVideoWork(_ work: URL, input: URL, session: PendingProcessingSession) {
            do {
                let lock = try AdvisoryFileLock.acquire(at: VideoSegmentCheckpointStore.lockURL(in: work), blocking: false)
                defer { lock.release() }
                try VideoWorkDirectory.register(work, input: input, session: session.identifier)
            } catch { check(false, "未能创建恢复清理测试所需的视频归属记录", into: &failures) }
        }
        func session(_ identifier: UUID = UUID(), inputs: [URL], work: [URL], output: URL? = nil,
                     mode: TaskMode = .videoUpscale) -> PendingProcessingSession {
            PendingProcessingSession(
                identifier: identifier, startedAt: Date(timeIntervalSince1970: 3_000), mode: mode,
                options: ProcessingOptions(scale: 2, outputDirectory: output),
                remainingInputs: inputs, workDirectories: work
            )
        }

        // RC5a: restore drops a source that went missing; its frames folder
        // must still be cleaned when the prepared session is dismissed or
        // taken over.
        for (index, path) in ["dismiss", "takeover"].enumerated() {
            let folderA = directory.appendingPathComponent("\(path)-A", isDirectory: true)
            let folderB = directory.appendingPathComponent("\(path)-B", isDirectory: true)
            let missing = folderA.appendingPathComponent("gone.mp4")
            let kept = folderB.appendingPathComponent("kept.mp4")
            try? manager.createDirectory(at: folderB, withIntermediateDirectories: true)
            try? Data("video".utf8).write(to: kept)
            let orphan = makeWorkDirectory(in: folderA.appendingPathComponent("JiGuang Vision Output"), kind: "video")
            let store = ProcessingSessionStore(fileURL: directory.appendingPathComponent("\(path).json"))
            let original = session(inputs: [missing, kept], work: [orphan])
            markVideoWork(orphan, input: missing, session: original)
            try? store.save(original)
            let prepared = session(original.identifier, inputs: [kept], work: [orphan])
            let failuresReported: [URL]?
            if index == 0 {
                failuresReported = try? store.clearSessionArtifacts(for: prepared, mountedVolumeURLs: [])
            } else {
                failuresReported = try? store.prepareSessionForResume(prepared, mountedVolumeURLs: [])
            }
            check(
                failuresReported?.isEmpty == true && !manager.fileExists(atPath: orphan.path),
                "RC5a 恢复时移除缺失素材后，\(path == "dismiss" ? "放弃" : "接管")仍清理该素材的暂存目录",
                into: &failures
            )
        }

        // RC5b: grouped image jobs record their work folder under the
        // symlink-resolved output folder.
        let realFolder = directory.appendingPathComponent("real-photos", isDirectory: true)
        let linkedFolder = directory.appendingPathComponent("linked-photos", isDirectory: true)
        try? manager.createDirectory(at: realFolder, withIntermediateDirectories: true)
        try? manager.createSymbolicLink(at: linkedFolder, withDestinationURL: realFolder)
        let linkedInput = linkedFolder.appendingPathComponent("photo.png")
        try? Data("image".utf8).write(to: linkedInput)
        let resolvedWork = makeWorkDirectory(in: realFolder.appendingPathComponent("JiGuang Vision Output"), kind: "image-batch")
        let linkStore = ProcessingSessionStore(fileURL: directory.appendingPathComponent("linked.json"))
        let linked = session(inputs: [linkedInput], work: [resolvedWork], mode: .imageUpscale)
        try? linkStore.save(linked)
        let linkFailures = try? linkStore.clearSessionArtifacts(for: linked, mountedVolumeURLs: [])
        check(
            linkFailures?.isEmpty == true && !manager.fileExists(atPath: resolvedWork.path),
            "RC5b 素材路径含符号链接时清理按真实路径记录的批量暂存目录",
            into: &failures
        )

        // RC1: a record whose external disk never comes back must still be
        // discardable after an explicit second confirmation.
        let offline = URL(fileURLWithPath: "/Volumes/JGV-Review-Offline-\(UUID().uuidString)", isDirectory: true)
        let localOutput = directory.appendingPathComponent("offline-output", isDirectory: true)
        let localWork = makeWorkDirectory(in: localOutput, kind: "video")
        let offlineStore = ProcessingSessionStore(fileURL: directory.appendingPathComponent("offline.json"))
        let offlineSession = session(inputs: [offline.appendingPathComponent("clip.mp4")], work: [localWork], output: localOutput)
        markVideoWork(localWork, input: offlineSession.remainingInputs[0], session: offlineSession)
        try? offlineStore.save(offlineSession)
        var guarded = false
        do {
            _ = try offlineStore.clearSessionArtifacts(for: offlineSession, mountedVolumeURLs: [])
        } catch ProcessingSessionStoreError.unmountedVolumes {
            guarded = true
        } catch {}
        let discarded = try? offlineStore.clearSessionArtifacts(
            for: offlineSession, mountedVolumeURLs: [], discardingUnmountedVolumes: true
        )
        check(
            guarded && discarded?.isEmpty == true
                && offlineStore.loadForLaunch() == .noSession
                && !manager.fileExists(atPath: localWork.path),
            "RC1 外置磁盘永久缺失时，确认后仍可放弃恢复记录并清理本地暂存",
            into: &failures
        )
    }

    /// V1: 1080p60 with 4x upscale and 4x RIFE needs about 363 MB of
    /// temporary frames per source frame. A 1 GB chunk limit allows two, so
    /// the plan uses the guarded 8-frame minimum. A quarter-second floor left
    /// over from time-based chunking raised that to 15 frames (5.4 GB) after
    /// the free-space check had already passed.
    private static func checkChunkPlanRespectsStorageBudget(root: URL, into failures: inout [String]) {
        let probe = MediaProbe(width: 1920, height: 1080, fps: 60, duration: 10, frameCount: 600, audioStreamCount: 0)
        var options = ProcessingOptions(scale: 4)
        options.interpolationFactor = 4
        options.chunkStorageLimitGB = 1
        do {
            let tight = try MediaProcessor().makeChunkPlan(
                probe: probe, mode: .videoEnhance, options: options, outputDirectory: root
            )
            options.chunkStorageLimitGB = 6
            let roomy = try MediaProcessor().makeChunkPlan(
                probe: probe, mode: .videoEnhance, options: options, outputDirectory: root
            )
            check(
                tight.framesPerChunk == 8 && tight.chunkCount == 75 && roomy.framesPerChunk == 16,
                "V1 高帧率视频分段不超出临时空间预算：1 GB 时 \(tight.framesPerChunk) 帧/段，6 GB 时 \(roomy.framesPerChunk) 帧/段",
                into: &failures
            )
        } catch ProcessorError.insufficientSpace {
            print("跳过分段预算自检：本机剩余空间不足 4 GB")
        } catch {
            check(false, "V1 分段预算自检：\(error.localizedDescription)", into: &failures)
        }
    }

    /// V2: the rebuilt video always starts at zero, while FFmpeg keeps the
    /// original audio at its offset from the container start. A source whose
    /// video starts after its audio (MPEG-TS/AVCHD, many MKV files) came out
    /// with the audio late by exactly that gap; up to 0.25 s passed the audit.
    private static func checkMuxKeepsVideoStartOffset(root: URL, into failures: inout [String]) async {
        let tools = ToolLocator.discover()
        guard let ffmpeg = tools.ffmpeg, tools.ffprobe != nil else {
            print("跳过音画起点自检：本机未安装 FFmpeg / FFprobe")
            return
        }
        let directory = root.appendingPathComponent("mux-offset", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("source.ts")
        let segment = directory.appendingPathComponent("segment.mp4")
        let output = directory.appendingPathComponent("muxed.mp4")
        let runner = ProcessRunner()
        let quiet = ["-hide_banner", "-loglevel", "error", "-y"]
        do {
            _ = try await runner.run(executable: ffmpeg, arguments: quiet + [
                "-itsoffset", "0.2", "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=30:duration=2",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=2.4",
                "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac",
                source.path,
            ])
            _ = try await runner.run(executable: ffmpeg, arguments: quiet + [
                "-f", "lavfi", "-i", "testsrc2=size=64x48:rate=30:duration=2",
                "-c:v", "libx264", "-pix_fmt", "yuv420p", segment.path,
            ])
            let processor = MediaProcessor()
            let sourceProbe = try await processor.probe(source)
            _ = try await runner.run(executable: ffmpeg, arguments: processor.videoMuxArguments(
                videoInputArguments: ["-i", segment.path],
                originalInput: source,
                outputDuration: 2,
                videoStartOffset: MediaProcessor.muxVideoStartOffset(for: sourceProbe),
                audioPlan: MediaProcessor.audioMuxPlan(for: sourceProbe, bitrate: "128k"),
                preserveMetadata: false,
                output: output
            ))
            let outputProbe = try await processor.probe(output)
            let sourceOffset = (sourceProbe.audioStreamStartTimes.first ?? 0) - sourceProbe.videoStartTime
            let outputOffset = (outputProbe.audioStreamStartTimes.first ?? 0) - outputProbe.videoStartTime
            check(
                sourceOffset < -0.15
                    && abs(outputOffset - sourceOffset) <= 1.0 / 30
                    && outputProbe.frameCount == 60,
                String(
                    format: "V2 视频晚于音轨开始的源（TS/MKV）合并后保持音画同步：源偏移 %.3f 秒，输出偏移 %.3f 秒，%d 帧",
                    sourceOffset, outputOffset, outputProbe.frameCount
                ),
                into: &failures
            )
        } catch {
            check(false, "V2 音画起点自检夹具：\(error.localizedDescription)", into: &failures)
        }
    }

    /// Manual check for a real volume, e.g. a mounted exFAT or FAT32 disk
    /// image: `jgv-selftest --commit-volume-fixture /path/on/volume`. Four
    /// writers race for one name next to an existing file in every round.
    static func runCommitVolumeFixture(directory: URL, rounds: Int = 40) -> Int32 {
        let manager = FileManager.default
        for round in 0..<rounds {
            let roundDirectory = directory.appendingPathComponent("jgv-commit-race-\(round)", isDirectory: true)
            do {
                try? manager.removeItem(at: roundDirectory)
                try manager.createDirectory(at: roundDirectory, withIntermediateDirectories: false)
                let preferred = roundDirectory.appendingPathComponent("result.png")
                try Data("existing".utf8).write(to: preferred)
                let payloads = (0..<4).map { Data("payload-\($0)".utf8) }
                let stages = (0..<4).map { roundDirectory.appendingPathComponent(".stage-\($0).png") }
                for (stage, payload) in zip(stages, payloads) { try payload.write(to: stage) }
                let recorder = CommitRaceRecorder()
                let group = DispatchGroup()
                let start = DispatchSemaphore(value: 0)
                for stage in stages {
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        start.wait()
                        recorder.record(Result {
                            try AtomicOutputCommitter.commit(stagedOutput: stage, preferredDestination: preferred)
                        })
                        group.leave()
                    }
                }
                stages.forEach { _ in start.signal() }
                group.wait()
                let (outputs, errors) = recorder.snapshot()
                let committedPayloads = Set(outputs.compactMap { try? Data(contentsOf: $0) })
                let names = (try? manager.contentsOfDirectory(atPath: roundDirectory.path)) ?? []
                guard errors.isEmpty,
                      Set(outputs.map(\.path)).count == 4,
                      committedPayloads == Set(payloads),
                      (try? Data(contentsOf: preferred)) == Data("existing".utf8),
                      names.count == 5 else {
                    print("第 \(round) 轮失败：errors=\(errors) names=\(names.sorted())")
                    return 1
                }
                try manager.removeItem(at: roundDirectory)
            } catch {
                print("第 \(round) 轮异常：\(DurableFileSystem.describe(error))")
                return 1
            }
        }
        print("\(rounds) 轮 4 路并发同名提交全部编号且未覆盖：\(directory.path)")
        return 0
    }

    /// C1: exFAT and FAT32 (camera cards, cross-platform drives) answer
    /// `renameatx_np(RENAME_EXCL)` with ENOTSUP. The commit must still never
    /// overwrite an existing file, and must not fail every output.
    private static func checkCommitWithoutExclusiveRename(root: URL, into failures: inout [String]) {
        let directory = root.appendingPathComponent("no-rename-excl", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let preferred = directory.appendingPathComponent("photo-AI-2x.png")
        try? Data("existing".utf8).write(to: preferred)
        let firstStage = directory.appendingPathComponent(".stage-1.png")
        let secondStage = directory.appendingPathComponent(".stage-2.png")
        try? Data("first".utf8).write(to: firstStage)
        try? Data("second".utf8).write(to: secondStage)
        let observer = DurableFileSystem.Observer { event in
            if case .rename(_, _, let flags) = event, flags == UInt32(RENAME_EXCL) { return ENOTSUP }
            return nil
        }
        var committed: [URL] = []
        var errors: [String] = []
        DurableFileSystem.$observer.withValue(observer) {
            for stage in [firstStage, secondStage] {
                do {
                    committed.append(try AtomicOutputCommitter.commit(stagedOutput: stage, preferredDestination: preferred))
                } catch {
                    errors.append(DurableFileSystem.describe(error))
                }
            }
        }
        let names = committed.map(\.lastPathComponent)
        let contents = committed.map { (try? String(contentsOf: $0, encoding: .utf8)) ?? "" }
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix(".") }
        check(
            errors.isEmpty
                && names == ["photo-AI-2x-2.png", "photo-AI-2x-3.png"]
                && contents == ["first", "second"]
                && (try? String(contentsOf: preferred, encoding: .utf8)) == "existing"
                && leftovers.isEmpty,
            "C1 卷不支持 RENAME_EXCL（exFAT/FAT32）时仍能提交、自动编号且不覆盖既有文件：\(errors)",
            into: &failures
        )
    }

    /// R1: a full snapshot written from the app's in-memory view must not
    /// discard journal entries that were made durable after that view was
    /// drained (a parallel worker commits between the drain and the save).
    private static func checkSnapshotKeepsJournalFacts(root: URL, into failures: inout [String]) {
        let directory = root.appendingPathComponent("snapshot-merge", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent("JiGuang Vision Output", isDirectory: true)
        let inputA = directory.appendingPathComponent("a.png")
        let inputB = directory.appendingPathComponent("b.png")
        let inputC = directory.appendingPathComponent("c.png")
        let outputA = output.appendingPathComponent("a-AI-2x.png")
        let workDirectory = output.appendingPathComponent(".jgv-image-\(UUID().uuidString)", isDirectory: true)
        let store = ProcessingSessionStore(fileURL: directory.appendingPathComponent("pending-session.json"))
        let base = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 1_000),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [inputA, inputB]
        )
        try? store.save(base)
        // A worker durably acknowledges its work directory and its committed
        // output. Its progress events have not reached the UI yet, so the
        // snapshot the UI writes next still lists A as pending.
        try? store.append([
            .workDirectory(workDirectory),
            .completed(input: inputA, output: outputA),
        ], to: base.identifier)
        let staleSnapshot = base
        let saved = (try? store.save(staleSnapshot)) != nil
        let loaded = try? store.load()
        check(
            saved
                && loaded?.remainingInputs == [inputB]
                && loaded?.completedOutputs == [outputA.standardizedFileURL]
                && loaded?.workDirectories == [workDirectory.standardizedFileURL],
            "R1 完整快照不会丢弃快照之后才被 UI 看到的已持久化完成项与暂存目录",
            into: &failures
        )

        // A takeover deliberately drops an output that went missing before
        // resume; the merge must not resurrect it, and it must not reopen
        // inputs the snapshot no longer lists.
        var takeoverBase = PendingProcessingSession(
            startedAt: Date(timeIntervalSince1970: 2_000),
            mode: .imageUpscale,
            options: ProcessingOptions(scale: 2),
            remainingInputs: [inputA, inputB, inputC]
        )
        let takeoverStore = ProcessingSessionStore(fileURL: directory.appendingPathComponent("takeover-session.json"))
        try? takeoverStore.save(takeoverBase)
        try? takeoverStore.append([.completed(input: inputA, output: outputA)], to: takeoverBase.identifier)
        takeoverBase = PendingProcessingSession(
            identifier: takeoverBase.identifier,
            startedAt: takeoverBase.startedAt,
            mode: takeoverBase.mode,
            options: takeoverBase.options,
            remainingInputs: [inputB],
            completedOutputs: []
        )
        let takeoverSaved = (try? takeoverStore.save(takeoverBase)) != nil
        check(
            takeoverSaved && (try? takeoverStore.load()) == takeoverBase,
            "R1 接管快照合并日志时不复活已缺失输出，也不改变快照外的队列",
            into: &failures
        )
    }
}
