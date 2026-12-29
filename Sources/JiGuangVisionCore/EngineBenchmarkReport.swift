import Foundation

/// No images, filenames, identifiers or user settings are stored in this file.
/// GUI and CLI use the same versioned local table, independent of bundle ID.
package struct EngineBenchmarkReport: Codable, Sendable, Equatable {
    package enum Status: String, Codable, Sendable { case measured, unavailable, failed }

    package struct Measurement: Codable, Sendable, Equatable {
        package let id: String
        package let status: Status
        package let reason: String?
        package let width: Int
        package let height: Int
        package let count: Int
        package let seconds: Double
        package let megapixelsPerSecond: Double?
        package let framesPerSecond: Double?

        init(_ id: String, status: Status, reason: String) {
            self.id = id
            self.status = status
            self.reason = reason
            width = 0
            height = 0
            count = 0
            seconds = 0
            megapixelsPerSecond = nil
            framesPerSecond = nil
        }

        package init(_ id: String, width: Int, height: Int, count: Int, seconds: Double, frames: Bool) throws {
            guard width > 0, height > 0, count > 0, seconds.isFinite, seconds > 0 else {
                throw ProcessorError.outputValidationFailed("没有取得有效的计时样本")
            }
            self.id = id
            status = .measured
            reason = nil
            self.width = width
            self.height = height
            self.count = count
            self.seconds = seconds
            let rate = Double(count) / seconds
            megapixelsPerSecond = frames ? nil : rate * Double(width) * Double(height) / 1_000_000
            framesPerSecond = frames ? rate : nil
        }

        func isValid(frames: Bool) -> Bool {
            if status != .measured {
                return status == .unavailable && reason?.isEmpty == false && megapixelsPerSecond == nil
                    && framesPerSecond == nil && width == 0 && height == 0 && count == 0 && seconds == 0
            }
            guard (1...32768).contains(width), (1...32768).contains(height), (1...1000).contains(count),
                  (0.000001...3600).contains(seconds),
                  let reference = try? Self(id, width: width, height: height, count: count, seconds: seconds, frames: frames)
            else { return false }
            return reference == self
        }
    }

    package let schemaVersion: Int
    package let chip: String
    package let measuredAt: Date
    package let models: [Measurement]
    package let interpolation: [Measurement]
    package let elapsedSeconds: Double

    package init(models: [Measurement], interpolation: [Measurement], elapsedSeconds: Double) {
        schemaVersion = 1
        chip = Self.chipName
        measuredAt = Date()
        self.models = models
        self.interpolation = interpolation
        self.elapsedSeconds = elapsedSeconds
    }

    private static var chipName: String {
        var length = 0
        let key = "machdep.cpu.brand_string"
        guard sysctlbyname(key, nil, &length, nil, 0) == 0, length > 0, length < 512 else { return "Mac" }
        var bytes = [UInt8](repeating: 0, count: length)
        guard sysctlbyname(key, &bytes, &length, nil, 0) == 0 else { return "Mac" }
        return String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    package var canSave: Bool {
        let names = Set(UpscaleModel.allCases.flatMap(\.coreMLModelFilenames).map { String($0.dropLast(".mlmodelc".count)) })
        return schemaVersion == 1 && chip == Self.chipName && elapsedSeconds.isFinite && elapsedSeconds > 0
            && measuredAt.timeIntervalSince1970 > 0 && measuredAt.timeIntervalSinceNow <= 300
            && models.count == names.count && Set(models.map(\.id)) == names
            && interpolation.count == InterpolationEngine.allCases.count
            && Set(interpolation.map(\.id)) == Set(InterpolationEngine.allCases.map(\.rawValue))
            && models.contains { $0.status == .measured } && models.allSatisfy { $0.isValid(frames: false) }
            && interpolation.allSatisfy { $0.isValid(frames: true) }
    }

    package func secondsPerInputMegapixel(for key: AIUpscaleCostKey) -> Double? {
        guard key.usesCoreML, key.customModelName == nil, !key.usesTTA else { return nil }
        let id = key.model.coreMLModelName(forInferenceScale: key.inferenceScale)
        guard let rate = models.first(where: { $0.id == id })?.megapixelsPerSecond, rate.isFinite, rate > 0
        else { return nil }
        return 1 / rate
    }

    package func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}

package struct BenchmarkStore: Sendable {
    private let file: URL?
    let temporaryRoot: URL

    package init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let support: URL?
        if let root = environment["JGV_UI_SMOKE_TEST_ROOT"], !root.isEmpty {
            // macOS Foundation can ignore TMPDIR. Keep test frames and
            // persisted calibration under the same explicit isolation root.
            temporaryRoot = URL(fileURLWithPath: root, isDirectory: true)
            support = temporaryRoot.appendingPathComponent("Library/Application Support")
        } else {
            temporaryRoot = FileManager.default.temporaryDirectory
            support = environment["JGV_ISOLATED_TOOL_DISCOVERY"] == "1" ? nil
                : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        }
        file = support?.appendingPathComponent("JiGuang Vision Mac/benchmark-v1.json")
    }

    package func load() -> EngineBenchmarkReport? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let file, let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size <= 128 * 1024,
              let data = try? Data(contentsOf: file),
              let result = try? decoder.decode(EngineBenchmarkReport.self, from: data), result.canSave
        else { return nil }
        return result
    }

    package func save(_ report: EngineBenchmarkReport) throws {
        guard let file, report.canSave else {
            throw ProcessorError.invalidOptions("校准数据不完整或本机存储不可用，已保留之前的结果")
        }
        let data = try report.json()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Task.checkCancellation()
        try data.write(to: file, options: .atomic)
    }
}
