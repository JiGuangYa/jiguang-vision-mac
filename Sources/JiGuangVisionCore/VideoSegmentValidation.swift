import Foundation

extension MediaProcessor {
    /// Shared by the recovery card and takeover. A hole invalidates the
    /// suffix, including interpolation context inherited from the bad chunk.
    /// Recheck the disk after acquiring the same lock used by the writer.
    func verifiedVideoPrefix(_ saved: VideoSegmentCheckpoint, root: URL, probe: MediaProbe,
                             ffprobe: URL, directInterpolation: Bool) async throws -> Int {
        let signature = saved.signature
        guard saved.formatVersion == VideoSegmentCheckpoint.currentFormatVersion,
              signature.framesPerChunk > 0, signature.chunkCount > 0 else { return 0 }
        let ext = [.prores422, .prores422HQ].contains(signature.videoCodec) ? "mov" : "mp4"
        let scale = signature.mode.performsUpscale ? signature.scale : 1
        let size = Self.evenEncoderSize(width: probe.width * scale, height: probe.height * scale)
        var valid = 0
        while valid < min(saved.records.count, signature.chunkCount) {
            try checkCancellation()
            let end = min(valid + QueueExecutionPolicy.current.concurrency(4), saved.records.count, signature.chunkCount)
            QueueExecutionPolicy.observe?(.probeWave, end - valid)
            var firstBad = end
            await withTaskGroup(of: Int?.self) { group in
                for index in valid..<end {
                    group.addTask {
                        let record = saved.records[index]
                        guard record.index == index, record.relativePath == String(format: "segments/segment_%05d.", index) + ext,
                              record.encoderIdentifier == signature.encoderIdentifier ||
                                (record.encoderIdentifier == nil && record.segmentSHA256 == nil && signature.coreMLStreamVersion == nil),
                              record.byteCount > 0, Self.videoFrameCountRange.contains(record.frameCount),
                              Self.validSourceFrames(in: saved, index: index, probe: probe),
                              self.validContext(record, in: root, signature: signature, direct: directInterpolation)
                        else { return index }
                        let url = root.appendingPathComponent(record.relativePath)
                        guard VideoWorkDirectory.regular(url), VideoSegmentCheckpointStore.byteCount(of: url) == record.byteCount else {
                            return index
                        }
                        if let digest = record.segmentSHA256,
                           (try? VideoSegmentCheckpointStore.digest(url, check: self.checkCancellation)) != digest { return index }
                        // Count actual packets even if the container header
                        // advertises a count. Decode legacy unhashed segments.
                        let legacy = record.segmentSHA256 == nil
                        let countKey = legacy ? "nb_read_frames" : "nb_read_packets"
                        // A ProcessRunner tracks one child. Sharing it across
                        // this wave makes only the last ffprobe cancellable.
                        let child = MediaProcessor(runner: self.runner.makeIndependentRunner())
                        let id = UUID()
                        guard self.registerChildProcessor(child, identifier: id) else { return index }
                        defer { self.unregisterChildProcessor(identifier: id) }
                        guard let text = try? await child.runner.run(executable: ffprobe, arguments: [
                            "-v", "error", "-protocol_whitelist", "file,pipe", "-select_streams", "V:0",
                            legacy ? "-count_frames" : "-count_packets", "-show_entries",
                            "stream=width,height,codec_name,\(countKey)", "-of", "json", url.path
                        ], maximumCapturedOutputBytes: 32768),
                        let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                        let stream = (json["streams"] as? [[String: Any]])?.first,
                        stream["width"] as? Int == size.width, stream["height"] as? Int == size.height,
                        let codec = stream["codec_name"] as? String, signature.encoderIdentifier.hasPrefix(codec),
                        (stream[countKey] as? String).flatMap(Int.init) == record.frameCount else { return index }
                        return nil
                    }
                }
                for await bad in group { if let bad { firstBad = min(firstBad, bad) } }
            }
            try checkCancellation()
            valid = firstBad
            if valid < end { break }
        }
        return valid
    }

    private func validContext(_ record: VideoSegmentCheckpointRecord, in root: URL,
                              signature: VideoSegmentTaskSignature, direct: Bool) -> Bool {
        if let recorded = record.directInterpolation, recorded != direct { return false }
        guard signature.mode.performsInterpolation else {
            return record.contextRelativePath == nil && record.animationKey == nil
        }
        guard let scene = record.trailingSceneSignature, scene.rgb.count == 32 * 32 * 3,
              scene.histogram.count == 24, scene.rgb.allSatisfy({ (0...1).contains($0) }),
              scene.histogram.allSatisfy({ (0...1).contains($0) }) else { return false }
        if let relative = record.contextRelativePath {
            guard !direct, relative == String(format: "context_%05d.png", record.index), let hash = record.contextSHA256 else { return false }
            let context = root.appendingPathComponent(relative)
            // safeContents has already proved any other links are internal
            // PNG staging names left by the interrupted interpolation step.
            return VideoSegmentCheckpointStore.matchesContext(context, headTail: hash, full: record.contextFileSHA256,
                                                               check: checkCancellation)
        }
        return record.index + 1 == signature.chunkCount ||
            (direct && signature.interpolationSettings.engine == .system && !signature.interpolationSettings.deduplicateAnimationFrames)
    }

    private static func validSourceFrames(in saved: VideoSegmentCheckpoint, index: Int, probe: MediaProbe) -> Bool {
        let s = saved.signature, record = saved.records[index], settings = s.interpolationSettings
        let last = index + 1 == s.chunkCount
        let start = index * s.framesPerChunk
        // Legacy picture-only segments may omit the input count. Only a
        // one-to-one timeline can infer it from the verified output frames.
        let legacyCount = !s.mode.performsInterpolation && s.coreMLStreamVersion == nil &&
            record.segmentSHA256 == nil ? record.frameCount : nil
        guard let count = record.sourceFrameCount ?? legacyCount, videoFrameCountRange.contains(count),
              last ? (!probe.frameCountIsReported || start + count == probe.frameCount) : count == s.framesPerChunk
        else { return false }
        if !s.mode.performsInterpolation { return record.frameCount == count }
        let rate = settings.isSlowMotion ? probe.fps * Double(settings.slowMotionFactor)
            : settings.effectiveTargetFPS(sourceFPS: probe.fps, interpolationFactor: s.interpolationFactor)
        if settings.engine == .rife {
            guard record.animationKey == nil, let factor = Int(exactly: (rate / probe.fps).rounded()) else { return false }
            return interpolationChunkFramePlan(sourceFrameCount: count, interpolationFactor: factor,
                hasLeadingContext: index > 0, hasFollowingChunk: !last)?.retainedFrameCount == record.frameCount
        }
        if let key = record.animationKey {
            guard settings.engine == .system, settings.deduplicateAnimationFrames, !last,
                  (start..<(start + count)).contains(key.frame), (0...key.frame).contains(key.runStart) else { return false }
        }
        let first = index == 0 ? 0 : saved.records[index - 1].animationKey?.frame ?? start - 1
        let end = last ? start + count : record.animationKey?.frame ?? start + count - 1
        guard first >= 0, first <= start, end > first else { return false }
        let total = last ? end : max(probe.frameCount, end + 1)
        return InterpolationTimelinePlan(sourceFrameCount: total, sourceFrameRate: probe.fps, targetFrameRate: rate,
                                         chunkFirstFrame: first, chunkFrameCount: end - first)?.outputFrameCount == record.frameCount
    }
}

extension VideoSegmentCheckpointStore {
    package static func matchesContext(_ context: URL, headTail: String, full: String?, check: () throws -> Void) -> Bool {
        guard VideoWorkDirectory.info(context, kind: S_IFREG) != nil,
              headTail == (try? VideoSegmentTaskSignature.fingerprint(of: context).headTailSHA256) else { return false }
        guard let full else { return true }
        return (try? digest(context, check: check)) == full
    }

    static func acquireCandidate(in directory: URL, signature: VideoSegmentTaskSignature, input: URL,
                                 session: PendingProcessingSession?, job: String?) throws
    -> (root: URL, checkpoint: VideoSegmentCheckpoint, lock: AdvisoryFileLock)? {
        for (root, _) in discover(in: directory, matching: signature)
        where VideoWorkDirectory.belongs(root, to: session, input: input, job: job) {
            guard let lock = try? VideoWorkDirectory.acquire(root) else {
                if session != nil { throw ProcessorError.invalidOptions("视频缓存正在使用中，请稍后重试") }
                continue
            }
            guard let current = try? load(from: root), current.signature == signature,
                  current.formatVersion == VideoSegmentCheckpoint.currentFormatVersion,
                  VideoWorkDirectory.belongs(root, to: session, input: input, job: job) else { continue }
            try VideoWorkDirectory.safeContents(root)
            return (root, current, lock)
        }
        return nil
    }
}
