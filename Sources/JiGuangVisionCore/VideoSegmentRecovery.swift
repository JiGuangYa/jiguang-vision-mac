import Foundation

extension PendingProcessingSession {
    /// A normal per-file failure can leave useful work (for example a failed
    /// mux). Keep its session until the user retries or explicitly discards it.
    public func hasPendingVideoProgress() -> Bool {
        guard !mode.expectsImages else { return false }
        let remaining = Set(remainingInputs.map(\.standardizedFileURL.path))
        if publishedVideoRanges.contains(where: { remaining.contains($0.input.standardizedFileURL.path) }) { return true }
        return workDirectories.contains { root in
            guard let owner = VideoWorkDirectory.owner(root), owner.session == identifier, !owner.ledger,
                  remaining.contains(owner.input) else { return false }
            return ((try? VideoSegmentCheckpointStore.load(from: root))?.completedCount ?? 0) > 0
        }
    }
}

extension MediaProcessor {
    /// Read-only preview. Rebuild the effective per-input recipe and the
    /// picture grid from today's source. Takeover repeats all checks with the
    /// encoder actually selected after hardware preflight.
    public func videoRecoverySummary(for session: PendingProcessingSession, tools: ToolchainStatus) async -> String? {
        guard !session.mode.expectsImages, let ffprobe = tools.ffprobe, let ffmpeg = tools.ffmpeg else { return nil }
        let remaining = Set(session.remainingInputs.map(\.standardizedFileURL.path))
        var byInput: [String: [URL]] = [:]
        for directory in session.workDirectories where VideoWorkDirectory.isRoot(directory) {
            let owner = VideoWorkDirectory.owner(directory)
            guard owner?.ledger != true, owner == nil || owner?.session == session.identifier,
                  let path = owner?.input ?? VideoWorkDirectory.legacyInput(directory), remaining.contains(path) else { continue }
            byInput[path, default: []].append(directory)
        }
        var summaries: [String] = []
        for input in session.remainingInputs {
            if Task.isCancelled { return nil }
            if summaries.count >= 3 { break }
            let position = session.nextVideoRange(for: input)
            let prefix = "《\(input.lastPathComponent)》" + (position.map { "\($0.title) · " } ?? "")
            guard let roots = byInput[input.standardizedFileURL.path] else {
                if let position, position.index > 0 { summaries.append(prefix + "已发布 \(position.index) 个区间，从当前区间开始") }
                continue
            }
            do {
                let recipe = session.presetLocks.recipe(for: input, mode: session.mode, options: session.options)
                var options = recipe.options.scopedToQueueInputs([input])
                try recipe.validate(inputs: [input])
                if recipe.mode.performsUpscale { options.resolvedCurrentModel = try options.resolvedModelForTask() }
                let whole = try await probe(input, ffprobe: ffprobe)
                let geometry = try await resolveVideoGeometry(input, probe: whole,
                    settings: options.videoInputHandling.geometry, ffmpeg: ffmpeg)
                let job = position == nil ? nil : try VideoRangePublication.identity(
                    input: input, mode: recipe.mode, options: options, geometry: geometry?.identity)
                if let position { options.setVideoRange(position.range, for: input) }
                let window = try options.videoRange(for: input)?.window(in: whole)
                let probe = (window.map { whole.cut(to: $0, subtitleTracks: [], attachments: []) } ?? whole).applying(geometry)
                let directory = outputDirectory(for: input, options: options)
                let route = VideoFrameRoute.choose(mode: recipe.mode, options: options, tools: tools, color: whole.source.color)
                let plan = try makeChunkPlan(probe: probe, mode: recipe.mode, options: options, outputDirectory: directory,
                                             streaming: route.isDirect)
                var best: Int?
                var busy = false
                for root in roots where root.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path {
                    try checkCancellation()
                    guard VideoWorkDirectory.belongs(root, to: session, input: input, job: job) else { continue }
                    guard let lock = try? VideoWorkDirectory.acquire(root) else { busy = true; continue }
                    defer { lock.release() }
                    guard (try? VideoWorkDirectory.safeContents(root)) != nil,
                          let saved = try? VideoSegmentCheckpointStore.load(from: root),
                          Self.acceptsEncoder(saved.signature.encoderIdentifier, options: options, probe: whole) else { continue }
                    let signature = try VideoSegmentTaskSignature.make(
                        input: input, mode: recipe.mode, options: options,
                        plan: (plan.framesPerChunk, plan.chunkCount, plan.sourceFrameEstimate), tools: tools,
                        encoderIdentifier: saved.signature.encoderIdentifier,
                        streamsCoreML: route.isDirect && recipe.mode.performsUpscale, geometry: geometry?.identity,
                        rangeWindow: window.map { ($0.firstFrame, $0.frameCount, $0.reachesEnd) }
                    )
                    guard saved.signature == signature else { continue }
                    // Direct interpolation regenerates its leading picture.
                    // v1.12's HDR path already had this property.
                    let direct = route.isDirect && recipe.mode.performsInterpolation
                    let count = try await verifiedVideoPrefix(saved, root: root, probe: probe, ffprobe: ffprobe,
                                                              directInterpolation: direct)
                    best = max(best ?? 0, count)
                }
                if busy { summaries.append(prefix + "缓存正在使用中，请稍后再继续或清理") }
                else if let best {
                    summaries.append(prefix + VideoSegmentProgress(completed: best, total: plan.chunkCount).summary)
                } else {
                    summaries.append(prefix + "没有匹配当前素材和参数的有效缓存，将从第 1 段开始")
                }
            } catch {
                summaries.append(prefix + "暂时无法校验缓存，接管时会重新检查")
            }
        }
        return summaries.isEmpty ? nil : summaries.joined(separator: "\n")
    }

    private static func acceptsEncoder(_ identifier: String, options: ProcessingOptions, probe: MediaProbe) -> Bool {
        let keep = options.videoInputHandling.keepsColor(of: probe.source.color)
        let codec = keep && options.videoCodec == .automatic ? VideoCodec.hevc10 : options.videoCodec
        let backends: [VideoEncoder.Backend]
        switch codec {
        case .automatic: backends = [.hevcVideoToolbox, .h264VideoToolbox, .h264Software]
        case .h264: backends = [.h264VideoToolbox, .h264Software]
        case .hevc: backends = [.hevcVideoToolbox, .hevcSoftware]
        case .hevc10: backends = [.hevc10VideoToolbox, .hevc10Software]
        case .prores422, .prores422HQ: backends = [.proresVideoToolbox, .proresSoftware]
        }
        return backends.contains { backend in
            [false, true].contains { aq in
                VideoEncoder(backend: backend, quality: options.videoQuality, requestedCodec: codec, usesSpatialAQ: aq).identifier == identifier
            }
        }
    }
}
