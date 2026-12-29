import CoreGraphics
import Foundation

/// The Vision monitor runs on a dispatch queue. It cannot see the Swift
/// task's cancellation bit there, including when a CLI operation is stopped.
private final class FidelityCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    func check() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }
}

extension MediaProcessor {
    func frozenFidelitySource(_ input: URL, in directory: URL, options: ProcessingOptions,
                              forPreview: Bool = false) throws -> URL {
        guard forPreview || options.requiresPhotoFidelityProcessing(for: input) else { return input }
        let snapshot = directory.appendingPathComponent("source-\(UUID().uuidString)").appendingPathExtension(input.pathExtension)
        try checkCancellation()
        // copyItem on a symbolic link would freeze the link, leaving both
        // inference and protection dependent on a mutable external file.
        let resolved = input.resolvingSymlinksInPath()
        guard try FileManager.default.attributesOfItem(atPath: resolved.path)[.type] as? FileAttributeType == .typeRegular else {
            throw ProcessorError.invalidMedia("无法固定原图，请检查源文件类型并重试。")
        }
        try FileManager.default.copyItem(at: resolved, to: snapshot)
        let attributes = try FileManager.default.attributesOfItem(atPath: snapshot.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else {
            throw ProcessorError.invalidMedia("无法固定原图，请检查源文件类型并重试。")
        }
        try checkCancellation()
        if let manual = options.imageProtectionSelections.first(where: { $0.input.standardizedFileURL == input.standardizedFileURL }),
           !manual.rectangles.isEmpty, try PhotoFidelityProcessor.sourceSHA256(snapshot, checkCancellation: { try self.checkCancellation() }) != manual.sourceSHA256 {
            throw ProcessorError.invalidMedia("源图片已改变，旧文字保护框未应用。请重新框选。")
        }
        return snapshot
    }

    func applyPhotoFidelity(input: URL, frozenInput: URL?, selectionInput: URL, stagedOutput: URL,
                           options: ProcessingOptions, colorSpace: CGColorSpace, fraction: Double = 0.94,
                           progress: @escaping ProgressHandler) async throws {
        guard options.requiresPhotoFidelityProcessing(for: selectionInput) else { return }
        guard let frozenInput else { throw ProcessorError.invalidMedia("找不到本次处理的原图副本，请重新处理。") }
        try checkCancellation()
        if options.imageAIStrength == 0 && !options.photoAdjustments.isActive {
            progress(ProgressUpdate(fraction: fraction, stage: "原图插值完成",
                detail: "AI 强度 0%，未执行神经网络推理；整张图保留原图字形与结构。", kind: .log, input: selectionInput))
            return
        }
        progress(ProgressUpdate(fraction: fraction, stage: "低 AI 感与区域保护",
                                detail: "融合原图插值，在本机检测已启用的保护区域。", input: selectionInput))
        let fused = stagedOutput.deletingLastPathComponent().appendingPathComponent("fidelity-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: fused) }
        let cancellation = FidelityCancellation()
        let work = Task.detached(priority: QueueExecutionPolicy.current.priority) {
            try autoreleasepool {
                try PhotoFidelityProcessor.process(input: input, selectionInput: selectionInput, frozenInput: frozenInput,
                    aiOutput: stagedOutput, output: fused, options: options, colorSpace: colorSpace,
                    checkCancellation: {
                        try cancellation.check()
                        try self.checkCancellation()
                    })
            }
        }
        let report = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            cancellation.cancel()
            work.cancel()
        }
        try checkCancellation()
        // Both files are unpublished, owned by this exact processing work root.
        _ = try FileManager.default.replaceItemAt(stagedOutput, withItemAt: fused)
        progress(ProgressUpdate(fraction: fraction, stage: "保真融合完成", detail: report.summary,
                                kind: .log, input: selectionInput))
    }
}
