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
    func frozenFidelitySource(_ input: URL, in directory: URL, options: ProcessingOptions) throws -> URL {
        guard options.requiresPhotoFidelityProcessing(for: input) else { return input }
        let snapshot = directory.appendingPathComponent("source-\(UUID().uuidString)").appendingPathExtension(input.pathExtension)
        try FileManager.default.copyItem(at: input, to: snapshot)
        if let manual = options.imageProtectionSelections.first(where: { $0.input.standardizedFileURL == input.standardizedFileURL }),
           !manual.rectangles.isEmpty, try PhotoFidelityProcessor.sourceSHA256(snapshot, checkCancellation: { try self.checkCancellation() }) != manual.sourceSHA256 {
            throw ProcessorError.invalidMedia("源图片已改变，旧文字保护框未应用。请重新框选。")
        }
        return snapshot
    }

    func applyPhotoFidelity(input: URL, selectionInput: URL, stagedOutput: URL,
                           options: ProcessingOptions, colorSpace: CGColorSpace, fraction: Double = 0.94,
                           progress: @escaping ProgressHandler) async throws {
        guard options.requiresPhotoFidelityProcessing(for: selectionInput) else { return }
        try checkCancellation()
        if options.imageAIStrength == 0 {
            progress(ProgressUpdate(fraction: fraction, stage: "原图插值完成",
                detail: "AI 强度 0%，未执行神经网络推理；整张图保留原图字形与结构。", kind: .log, input: selectionInput))
            return
        }
        progress(ProgressUpdate(fraction: fraction, stage: "低 AI 感与区域保护",
                                detail: "融合原图插值，在本机检测已启用的保护区域。", input: selectionInput))
        let fused = stagedOutput.deletingLastPathComponent().appendingPathComponent("fidelity-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: fused) }
        let cancellation = FidelityCancellation()
        let work = Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                try PhotoFidelityProcessor.process(input: input, selectionInput: selectionInput,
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
