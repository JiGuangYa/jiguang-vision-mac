import CoreGraphics
import Darwin
import Foundation
import ImageIO
import JiGuangVisionCore

private func verifyReview(_ condition: Bool, _ message: String) throws {
    if !condition { throw ProcessorError.invalidMedia("审片验收失败：\(message)") }
}

extension SelfTest {
    static func runReviewFixture(root: URL, scenario: String) async -> Int32 {
        do {
            guard ProcessInfo.processInfo.environment["JGV_REVIEW_FIXTURE"] == root.standardizedFileURL.path else {
                throw ProcessorError.invalidOptions("需要隔离的审片夹具目录")
            }
            switch scenario {
            case "review-workflow":
                var issues: [String] = []
                runBatchReviewTests(into: &issues)
                checkReviewControls(into: &issues)
                runPhotoFidelityTests(into: &issues)
                try verifyReview(issues.isEmpty, issues.joined(separator: "\n"))
                try await reviewRealQueue(root: root)
            case "review-memory":
                try reviewFidelityMemory()
            case "review-p3":
                try await reviewP3(root: root)
            default:
                throw ProcessorError.invalidOptions("未知审片夹具")
            }
            return 0
        } catch {
            print(error.localizedDescription)
            return 1
        }
    }

    private static func reviewP3(root: URL) async throws {
        // Replace only our own test copies, after the production pipeline has
        // frozen them. The grouped path deliberately leaves a hole at index 1.
        let manager = FileManager.default
        for grouped in [false, true] {
            for strength in [0, 1] {
                let kind = grouped ? "batch" : "single"
                let dir = root.appendingPathComponent("gradient-\(kind)-\(strength)", isDirectory: true)
                try manager.createDirectory(at: dir, withIntermediateDirectories: false)
                let out = dir.appendingPathComponent("out", isDirectory: true)
                let orientations = grouped ? [6, 8] : [6]
                let inputs = try orientations.map { orientation in
                    let file = dir.appendingPathComponent("p3-\(orientation).tiff")
                    try manager.copyItem(at: root.appendingPathComponent(file.lastPathComponent), to: file)
                    return file
                }
                let stale = dir.appendingPathComponent("stale.tiff")
                var batch = inputs
                if grouped {
                    try manager.copyItem(at: inputs[0], to: stale)
                    batch.insert(stale, at: 1)
                }
                let selections = try batch.map { url in
                    let digest = url == stale ? String(repeating: "0", count: 64) : try PhotoFidelityProcessor.sourceSHA256(url)
                    return ImageProtectionSelection(input: url, sourceSHA256: digest, rectangles: [
                        .init(x: 0, y: 0, width: 0.5, height: 0.375)
                    ])
                }
                let options = ProcessingOptions(imageOutputFormat: .tiff, scale: 2, model: .photoFast, outputDirectory: out,
                    imageColorSpace: .source, imageAIStrength: Double(strength),
                    imageProtectionSelections: selections)
                let progress: MediaProcessor.ProgressHandler = { update in
                    let targets: [URL]
                    if update.stage == "AI 批量图片超分" {
                        targets = inputs
                    } else if ["AI 图片超分", "原图插值"].contains(update.stage),
                              let input = update.input, inputs.contains(input) {
                        targets = [input]
                    } else { return }
                    for input in targets {
                        try? Data("changed".utf8).write(to: input, options: .atomic)
                    }
                }
                let results: [URL]
                if grouped {
                    let report = try await MediaProcessor().processBatch(inputs: batch, mode: .imageUpscale,
                                                                          options: options, progress: progress)
                    try verifyReview(report.completions.map(\.input) == inputs && report.failures.map(\.input) == [stale]
                                     && report.failures.first?.message.contains("源图片已改变") == true,
                                     "批量冻结副本索引、指纹或处理有误 \(report.failures)")
                    results = report.outputs
                } else {
                    results = try await MediaProcessor().process(inputs: inputs, mode: .imageUpscale,
                                                                  options: options, progress: progress)
                }
                try verifyReview(results.count == inputs.count, "广色域结果数量不符")
                for (input, output) in zip(inputs, results) {
                    let changed = try Data(contentsOf: input)
                    try verifyReview(changed == Data("changed".utf8), "未在冻结后替换测试源")
                    let result = try PhotoFidelityProcessor.orientedImage(at: output)
                    let orientation = ImageMetadata.sourceProperties(at: output)?[kCGImagePropertyOrientation] as? Int ?? 1
                    try verifyReview(result.bitsPerComponent == 16 && result.colorSpace?.isWideGamutRGB == true &&
                                     orientation == 1 && result.width == 256 && result.height == 384,
                                     "广色域或方向丢失 \(output.lastPathComponent)")
                    try manager.copyItem(at: output, to: dir.appendingPathComponent("result-" + input.lastPathComponent))
                }
                print("广色域 \(kind)，强度 \(strength)，冻结后替换 \(inputs.count) 个输入，方向与 16 位通过")
            }
        }
    }

    private static func reviewRealQueue(root: URL) async throws {
        let source = root.appendingPathComponent("source.png")
        let name = "同名,\"照片\".png"
        let a = root.appendingPathComponent("甲组\n一").appendingPathComponent(name)
        let b = root.appendingPathComponent("乙组").appendingPathComponent(name)
        let removed = root.appendingPathComponent("移除.png")
        let bad = root.appendingPathComponent("坏图.png")
        let bad2 = root.appendingPathComponent("坏图二.png")
        let directory = root.appendingPathComponent("outputs")
        let manager = FileManager.default
        for url in [a, b, removed] {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try manager.copyItem(at: source, to: url)
        }
        try Data("broken".utf8).write(to: bad)
        try Data("also broken".utf8).write(to: bad2)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let options = ProcessingOptions(scale: 2, model: .photoFast, outputDirectory: directory, imageAIStrength: 0)
        func prepare(_ files: [URL], _ name: String, _ recipe: ProcessingOptions) throws -> (RunningQueue, ProcessingSessionStore) {
            let session = PendingProcessingSession(mode: .imageUpscale, options: recipe, remainingInputs: files)
            let store = ProcessingSessionStore(fileURL: root.appendingPathComponent("\(name)-recovery.json"))
            try store.save(session)
            return (RunningQueue(session: session, store: store), store)
        }
        let (queue, store) = try prepare([a, bad, bad2, removed], "first", options)
        let recorder = BatchReviewRecorder()
        let report = try await MediaProcessor().processQueue(queue, mode: .imageUpscale, options: options,
            recoveryCheckpointHandler: { try queue.record($0) }) { event in
                recorder.record(event)
                if event.kind == .completedFile, event.input == a {
                    // Failures here are checked through both the final output
                    // identities and the persisted on-disk session below.
                    try? queue.remove(removed)
                    _ = try? queue.append([b])
                }
            }
        let review = try recorder.finish(report: report, session: queue.session).build()
        let saved = try store.load()
        try verifyReview(report.completions.map(\.input) == [a, b] && report.failures.map(\.input) == [bad, bad2]
                         && saved?.remainingInputs == [bad, bad2] && Set(report.outputs).count == 2,
                         "运行时增删、同名输出或恢复记录错误")
        try verifyReview(review.outcome == .partial && review.succeeded == 2 && review.failed == 2
                         && review.groups.first?.count == 2 && review.rows.count == 4,
                         "失败汇总、实际结果或去重错误")
        try review.export(.json, to: root.appendingPathComponent("review.json"))
        try review.export(.csv, to: root.appendingPathComponent("review.csv"))
        let before = try report.outputs.map { try Data(contentsOf: $0) }
        let (cancelQueue, cancelStore) = try prepare([a, bad, removed], "cancel", options)
        let processor = MediaProcessor()
        let cancelling = BatchReviewRecorder()
        do {
            _ = try await processor.processQueue(cancelQueue, mode: .imageUpscale, options: options,
                recoveryCheckpointHandler: { try cancelQueue.record($0) }) { event in
                    cancelling.record(event)
                    if event.kind == .completedFile {
                        try? cancelQueue.remove(removed)
                        _ = try? cancelQueue.append([b])
                    }
                    if event.kind == .failedFile { processor.cancel() }
                }
            throw ProcessorError.invalidMedia("取消后仍完整执行了批次")
        } catch ProcessorError.cancelled { } catch is CancellationError { }
        let partial = try cancelling.finish(report: nil, session: cancelQueue.session).build()
        let remaining = try cancelStore.load()?.remainingInputs
        try verifyReview(partial.filtered(.success).map(\.input) == [a.path] && partial.filtered(.failure).map(\.input) == [bad.path]
                         && partial.filtered(.unfinished).map(\.input) == [b.path] && remaining == [bad, b],
                         "取消丢失已提交配对或误报待处理项")
        try partial.export(.json, to: root.appendingPathComponent("cancelled.json"))

        guard let selected = review.filtered(.success).first(where: { $0.input == b.path }),
              let plan = review.rerunPlan(selected: [selected.id], queue: MediaQueueState(files: [bad, b, removed, bad2]),
                                          mode: .imageUpscale) else {
            throw ProcessorError.invalidOptions("无法生成重跑计划")
        }
        var changed = options
        changed.imageAIStrength = 1
        let (selectedQueue, selectedStore) = try prepare(plan.inputs, "selected", changed)
        let selectedRecord = BatchReviewRecorder()
        let rerun = try await MediaProcessor().processQueue(selectedQueue, mode: .imageUpscale, options: changed,
            recoveryCheckpointHandler: { try selectedQueue.record($0) }, progress: selectedRecord.record)
        let selectedReview = try selectedRecord.finish(report: rerun, session: selectedQueue.session).build()
        let done = try selectedStore.load()
        try verifyReview(rerun.completions.map(\.input) == [b] && rerun.failures.isEmpty &&
                         done?.remainingInputs.isEmpty == true && done?.options.imageAIStrength == 1 &&
                         plan.remainingQueue(after: rerun.failures).files == [bad, removed, bad2],
                         "更换参数重跑选中项影响了无关队列或恢复配置")
        try selectedReview.export(.json, to: root.appendingPathComponent("selected.json"))

        let repaired = try Data(contentsOf: source)
        try repaired.write(to: bad)
        try repaired.write(to: bad2)
        guard let retry = FailedRetryPlan(queue: MediaQueueState(files: [bad, removed, bad2]),
                                         failures: report.failures, mode: .imageUpscale) else {
            throw ProcessorError.invalidOptions("无法生成失败重试计划")
        }
        let (retryQueue, _) = try prepare(retry.inputs, "retry", options)
        let retried = try await MediaProcessor().processQueue(retryQueue, mode: .imageUpscale, options: options,
            recoveryCheckpointHandler: { try retryQueue.record($0) }, progress: { _ in })
        let after = try report.outputs.map { try Data(contentsOf: $0) }
        try verifyReview(retried.completions.map(\.input) == [bad, bad2] && retry.remainingQueue(after: []).files == [removed]
                         && before == after, "修复失败项重试改动了既有结果或消耗了未选输入")

        let four = report.outputs + rerun.outputs + retried.outputs.prefix(1)
        let cells = ComparisonReviewState.cells(count: four.count, selected: 2)
        try verifyReview(Set(cells.map { four[$0.index] }).count == 4, "四宫格未使用四个独立文件")
        var state = ComparisonReviewState()
        state.mode = .grid
        state.actualPixels(4)
        let pane = state.paneSize(in: CGSize(width: 201, height: 141))
        let size = ComparisonImagePipeline.pixelSize(at: four[0])!
        state.move(to: CGSize(width: 30, height: 20), images: [size], pane: pane, backing: 2)
        for cell in cells {
            guard let raster = await ComparisonImagePipeline.shared.raster(at: four[cell.index], maximumPixelDimension: 4096),
                  let crop = state.viewport(for: raster.pixelSize, pane: pane, backing: 2)
                    .crop(imageSize: raster.pixelSize, rasterSize: raster.pixelSize),
                  let pixels = raster.image.cropping(to: crop.pixels) else { throw ProcessorError.invalidMedia("四宫格无法解码") }
            try verifyReview(Double(pixels.width) * 4 == crop.frame.width * 2, "四宫格实际像素未对齐")
        }
        print("真实批次通过，完成 \(review.succeeded)，失败 \(review.failed)，中断前完成 \(partial.succeeded)，选中重跑 \(rerun.succeededCount)，修复后重试 \(retried.succeededCount)，四宫格 \(cells.count) 张")
    }

    nonisolated private static func reviewFidelityMemory() throws {
        // One scaled baseline plus the source and AI image. Keep the extra
        // headroom bounded even for 16-bit output, with no full mask or
        // second output-sized color-conversion buffer.
        // RSS drops if the kernel compresses pages while both inputs and the
        // result are still alive. The VM ledger keeps charging those pages.
        // Take both high-water marks, and also check both live values after
        // each release so compression cannot hide a retained allocation.
        func memory() throws -> (rss: UInt64, footprint: UInt64, peakRSS: Int64, peakFootprint: Int64) {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.size)
            let capacity = Int(count)
            let status = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) { pointer in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), pointer, &count)
                }
            }
            var stats = rusage()
            try verifyReview(status == KERN_SUCCESS && info.ledger_phys_footprint_peak > 0 &&
                             getrusage(RUSAGE_SELF, &stats) == 0 && stats.ru_maxrss > 0, "无法读取内存水位")
            return (info.resident_size, info.phys_footprint, Int64(stats.ru_maxrss), info.ledger_phys_footprint_peak)
        }
        let baseline = try memory()
        let idle = baseline.rss
        let margin: UInt64 = 80 * 1024 * 1024
        func releasedRSS() throws -> UInt64 {
            let sample = try memory()
            try verifyReview(sample.footprint < baseline.footprint + margin, "释放后仍持有大图物理内存或压缩页")
            return sample.rss
        }
        for (width, height, bits) in [(6000, 4000, 8), (6000, 4000, 16), (9504, 6336, 16)] {
            let outputBytes = Int64(width * height * (bits / 2))
            let budget = baseline.peakRSS + outputBytes * 5 / 2 + 112 * 1024 * 1024
            var peaks: [Int64] = []
            var rssPeaks: [Int64] = []
            var footprintPeaks: [Int64] = []
            var released: [UInt64] = []
            var cancelled: [UInt64] = []
            // Recreate independent, native-depth inputs for every run. Keep
            // both input buffers populated and alive across cancellation.
            for iteration in 0..<5 {
                try autoreleasepool {
                    func solid(_ w: Int, _ h: Int, red: Bool) throws -> CGImage {
                        let flags = (bits == 16 ? CGBitmapInfo.byteOrder16Little : CGBitmapInfo.byteOrder32Big).rawValue
                        if iteration >= 3 {
                            return try residentSolid(width: w, height: h, bits: bits, flags: flags, red: red)
                        }
                        guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: bits, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: flags | CGImageAlphaInfo.premultipliedLast.rawValue) else {
                            throw ProcessorError.invalidMedia("无法创建大图")
                        }
                        c.setFillColor(red: red ? 1 : 0, green: 0, blue: red ? 0 : 1, alpha: 1)
                        c.fill(CGRect(x: 0, y: 0, width: w, height: h))
                        guard let image = c.makeImage() else { throw ProcessorError.invalidMedia("大图创建失败") }
                        return image
                    }
                    let source = try solid(width / 2, height / 2, red: true)
                    let ai = try solid(width, height, red: false)
                    let boxes = [ImageProtectionRectangle(x: 0.1, y: 0.2, width: 0.6, height: 0.5)]
                    if iteration >= 3 {
                        let inputsOnly = try memory()
                        var checks = 0, mapped: UInt64 = 0
                        func interrupt() throws {
                            checks += 1
                            // The fourth checkpoint follows a complete band.
                            if checks == 4 {
                                mapped = try memory().footprint
                                throw CancellationError()
                            }
                        }
                        do {
                            _ = try bits == 16
                                ? PhotoFidelityProcessor.compose16Bit(source: source, ai: ai, strength: 0.75,
                                                                      rectangles: boxes, checkCancellation: interrupt)
                                : PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 0.75,
                                                                 rectangles: boxes, checkCancellation: interrupt)
                            throw ProcessorError.invalidMedia("分带处理中取消却返回了结果")
                        } catch is CancellationError { try verifyReview(checks == 4, "取消发生在映射分配之前") }
                        let unwound = try withExtendedLifetime((source, ai)) { try memory() }
                        print("保留两幅输入，分配前物理占用 \(inputsOnly.footprint)，分带中 \(mapped)，取消后 \(unwound.footprint)")
                        try verifyReview(unwound.footprint < inputsOnly.footprint + margin && mapped > unwound.footprint,
                                         "取消后仍持有映射")
                        return
                    }
                    let result = try bits == 16
                        ? PhotoFidelityProcessor.compose16Bit(source: source, ai: ai, strength: 0.75, rectangles: boxes)
                        : PhotoFidelityProcessor.compose(source: source, ai: ai, strength: 0.75, rectangles: boxes)
                    try verifyReview(result.width == width && result.height == height && result.bitsPerComponent == bits,
                                     "大图尺寸或位深不符")
                    let usage = try withExtendedLifetime((result, source, ai)) { try memory() }
                    rssPeaks.append(usage.peakRSS)
                    footprintPeaks.append(usage.peakFootprint)
                    peaks.append(max(usage.peakRSS, usage.peakFootprint))
                }
                if iteration < 3 { released.append(try releasedRSS()) }
                else { cancelled.append(try releasedRSS()) }
            }
            print("释放后常驻字节 \(released)，初始 \(idle)")
            try verifyReview(released.allSatisfy { $0 < idle + 80 * 1024 * 1024 }, "融合释放后仍保留整幅画布")
            print("保真融合 \(width)×\(height) \(bits) 位 RSS 峰值 \(rssPeaks)，物理占用峰值 \(footprintPeaks)，两者取大 \(peaks) 上限 \(budget)")
            try verifyReview(peaks[0] > 0 && peaks[2] < budget && peaks[2] - peaks[0] < 80 * 1024 * 1024,
                             "大图峰值超预算或每轮增长")
            print("分带中途取消两轮后常驻字节 \(cancelled)")
            try verifyReview(cancelled.count == 2 && cancelled.allSatisfy { $0 < idle + 80 * 1024 * 1024 },
                             "中途取消未释放映射")
            // The original default-order Quartz control exercises a
            // different failure: a converted copy can survive the image.
            // Run twice with fresh sources to catch cumulative retention.
            for _ in 0..<2 {
                try autoreleasepool {
                    guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                        let image = canvas.makeImage() else { throw ProcessorError.invalidMedia("无法创建取消对照图") }
                    for _ in 0..<2 {
                        var checks = 0
                        func interrupt() throws {
                            checks += 1
                            if checks == 4 { throw CancellationError() }
                        }
                        do {
                            _ = try bits == 16
                                ? PhotoFidelityProcessor.compose16Bit(source: image, ai: image, strength: 0.5,
                                                                      rectangles: [], checkCancellation: interrupt)
                                : PhotoFidelityProcessor.compose(source: image, ai: image, strength: 0.5,
                                                                 rectangles: [], checkCancellation: interrupt)
                            throw ProcessorError.invalidMedia("分带处理中取消却返回了结果")
                        } catch is CancellationError { try verifyReview(checks == 4, "取消发生在映射分配之前") }
                    }
                }
                let afterCancellation = try releasedRSS()
                print("默认字节序分带中途取消两轮后常驻字节 \(afterCancellation)")
                try verifyReview(afterCancellation < idle + 80 * 1024 * 1024, "中途取消未释放映射或保留转换副本")
            }
        }
    }

    /// A solid Quartz snapshot is lazy. Its first draw can fault in the
    /// entire 120 MB source during the measurement. Populate test pixels
    /// explicitly, independent of Quartz and the processor's own canvas.
    nonisolated private static func residentSolid(width: Int, height: Int, bits: Int,
                                                  flags: UInt32, red: Bool) throws -> CGImage {
        let stride = width * (bits / 2), length = stride * height
        guard let data = mmap(nil, length, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
              data != MAP_FAILED else { throw ProcessorError.invalidMedia("无法创建常驻输入") }
        if bits == 16 {
            let pattern: [UInt16] = red ? [.max, 0, 0, .max] : [0, 0, .max, .max]
            pattern.withUnsafeBytes { memset_pattern8(data, $0.baseAddress!, length) }
        } else {
            let pattern: [UInt8] = red ? [.max, 0, 0, .max] : [0, 0, .max, .max]
            pattern.withUnsafeBytes { memset_pattern4(data, $0.baseAddress!, length) }
        }
        guard let provider = CGDataProvider(dataInfo: nil, data: data, size: length, releaseData: { _, ptr, bytes in
            munmap(UnsafeMutableRawPointer(mutating: ptr), bytes)
        }) else {
            munmap(data, length)
            throw ProcessorError.invalidMedia("创建常驻输入数据失败")
        }
        let format = CGBitmapInfo(rawValue: flags | CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let image = CGImage(width: width, height: height, bitsPerComponent: bits, bitsPerPixel: bits * 4,
            bytesPerRow: stride, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: format,
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else {
            throw ProcessorError.invalidMedia("创建常驻输入图片失败")
        }
        return image
    }
}
