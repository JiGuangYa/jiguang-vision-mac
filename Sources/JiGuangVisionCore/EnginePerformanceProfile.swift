import Foundation

/// Hardware inputs are explicit so scheduling can be tested without depending
/// on the Mac running the tests. A manual tile size is never changed on retry.
package struct EnginePerformanceProfile: Sendable {
    package let physicalMemory: UInt64
    package let activeProcessorCount: Int

    package init(physicalMemory: UInt64, activeProcessorCount: Int) {
        self.physicalMemory = physicalMemory
        self.activeProcessorCount = activeProcessorCount
    }

    static var current: Self {
        let process = ProcessInfo.processInfo
        return Self(physicalMemory: process.physicalMemory, activeProcessorCount: process.activeProcessorCount)
    }

    private var lowMemory: Bool { physicalMemory <= 8 * 1_024 * 1_024 * 1_024 }

    /// Limit queue overlap independently of the model cache. Leave room for
    /// the source, codec scratch space and the subsequent full decode.
    package func mayOverlapImageEncoding(bytes: Int) -> Bool {
        QueueExecutionPolicy.current.allowsOverlap && bytes > 0 && UInt64(bytes) <= min(128 << 20, physicalMemory / 128)
    }

    package func realESRGANTileSizes(
        requested: Int, model: CurrentUpscaleModel, inferenceScale: Int, longestEdge: Int?
    ) -> [Int] {
        guard requested == 0 else { return [requested] }
        if lowMemory { return [128, 64, 32] }
        // Unknown graphs can have very different working sets. Keep ncnn's
        // original auto sizing and fallback for third-party weights.
        guard case .builtin(let builtin) = model.source else { return [0, 128, 64, 32] }
        // The M4's 16 GiB can also fit 512px x2plus tiles. Keep extra
        // headroom on intermediate memory configurations for that graph.
        let x2plus = builtin.engineModelName(forInferenceScale: inferenceScale) == "realesrgan-x2plus"
        let maximum = x2plus && physicalMemory < 16 * 1_024 * 1_024 * 1_024 ? 256 : 512
        // A tile bigger than the picture buys nothing. Keep one tile for
        // small inputs, rounded up to the next supported size.
        let edge = max(1, longestEdge ?? maximum)
        return [512, 256, 128, 64, 32].filter { $0 <= maximum && ($0 == 32 || $0 / 2 < edge) }
    }

    package func realESRGANJobs(outputIsDirectory: Bool) -> String {
        if QueueExecutionPolicy.current == .energySaving { return "1:1:1" }
        guard outputIsDirectory, !lowMemory, activeProcessorCount >= 8 else { return "1:2:2" }
        return activeProcessorCount >= 10 ? "4:2:4" : "2:2:4"
    }

    package func rifeJobs(width: Int, height: Int) -> String {
        if QueueExecutionPolicy.current == .energySaving { return "1:1:1" }
        guard activeProcessorCount >= 8, !lowMemory else { return "1:2:2" }
        // Four loaders help with textured 1080p PNGs. On 4K they instead
        // increase the working set and compete with output compression.
        return activeProcessorCount >= 10 && !Self.usesUHD(width: width, height: height) ? "4:2:4" : "2:2:4"
    }

    package static func usesUHD(width: Int, height: Int) -> Bool {
        width >= 3_000 || height >= 1_800
    }
}
