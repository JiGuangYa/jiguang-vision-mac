import Foundation
import JiGuangVisionCore

private final class PauseVideoGate: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var count = 0
    private var rifeCount = 0
    private var encodeClaimed = false

    func claim(stage: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stage.contains("RIFE 补帧") {
            guard rifeCount < 2 else { return false }
            rifeCount += 1
        } else if stage.contains("编码视频") {
            guard !encodeClaimed else { return false }
            encodeClaimed = true
        } else {
            return false
        }
        count += 1
        return true
    }
}

private final class PauseVideoStageList: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock(); values.append(value); lock.unlock()
    }

    var uniqueValues: [String] {
        lock.lock(); defer { lock.unlock() }
        return Array(NSOrderedSet(array: values)) as? [String] ?? values
    }
}

extension SelfTest {
    /// Production MediaProcessor + ProcessRunner fixture.
    /// The caller runs this once with `paused` false and once with true, then
    /// compares decoded frame hashes from the two produced videos.
    static func runPauseVideoFixture(input: URL, outputDirectory: URL, paused: Bool) async -> Int32 {
        do {
            try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            var options = ProcessingOptions(
                scale: 2,
                outputDirectory: outputDirectory,
                chunkStorageLimitGB: 1,
                videoCodec: .h264,
                videoQuality: .balanced
            )
            options.model = .anime
            options.interpolationFactor = 2
            options.interpolationSettings = InterpolationSettings(engine: .rife, target: .factor)
            let processor = MediaProcessor(
                runner: ProcessRunner(),
                generativeProcessor: GenerativeImageProcessor(),
                faithfulInferenceConcurrencyOverride: nil,
                // Keep the real pipeline but force an 8-frame storage budget,
                // yielding several chunks even for this tiny evidence clip.
                availableSpaceOverride: { _ in 5_000_000 }
            )
            let gate = PauseVideoGate()
            let stages = PauseVideoStageList()
            let outputs = try await processor.process(
                inputs: [input], mode: .videoEnhance, options: options,
                progress: { update in
                    if !update.stage.isEmpty { stages.append(update.stage) }
                    guard paused, gate.claim(stage: update.stage) else { return }
                    _ = processor.pause()
                    print("JGV_PAUSE stage=\(update.stage) count=\(gate.count)")
                    Task.detached {
                        try? await Task.sleep(for: .seconds(2))
                        processor.resume()
                        print("JGV_RESUME count=\(gate.count)")
                    }
                }
            )
            guard let output = outputs.first else { throw CocoaError(.fileNoSuchFile) }
            let stageSummary = stages.uniqueValues
            print("JGV_PAUSE_VIDEO_OUTPUT=\(output.path)")
            print("JGV_PAUSE_VIDEO_COUNT=\(gate.count)")
            print("JGV_PAUSE_VIDEO_STAGES=\(stageSummary.joined(separator: "|"))")
            if paused && gate.count < 3 { return 3 }
            return 0
        } catch {
            FileHandle.standardError.write(Data("JGV_PAUSE_VIDEO_ERROR \(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}
