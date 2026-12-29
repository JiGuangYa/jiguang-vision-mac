import Foundation

/// A named task recipe. Presets deliberately omit the output directory, the
/// naming rules and manually selected text-protection rectangles: those belong
/// to one Mac or one input, so applying a recipe must leave them alone.
public struct ProcessingPreset: Codable, Equatable, Sendable, Identifiable {
    public static let currentSchemaVersion = 1
    public let id: UUID
    public var name: String
    public var mode: TaskMode
    public var options: ProcessingOptions
    public var reason: String?
    public let schemaVersion: Int

    public init(
        id: UUID = UUID(),
        name: String,
        mode: TaskMode,
        options: ProcessingOptions,
        reason: String? = nil,
        schemaVersion: Int = ProcessingPreset.currentSchemaVersion
    ) {
        self.id = id
        self.name = Self.cleanName(name)
        self.mode = mode
        self.options = options.withoutPresetExcludedValues
        self.reason = reason
        self.schemaVersion = schemaVersion
    }

    private enum CodingKeys: String, CodingKey { case id, name, mode, options, reason, schemaVersion }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = Self.cleanName(try values.decode(String.self, forKey: .name))
        mode = try values.decode(TaskMode.self, forKey: .mode)
        // A hand-written or edited file may still carry the excluded values.
        // Dropping them here keeps an imported entry readable afterwards.
        options = (try values.decodeIfPresent(ProcessingOptions.self, forKey: .options) ?? ProcessingOptions())
            .withoutPresetExcludedValues
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }

    /// Names from imported files reach menus, file names and terminals. Drops
    /// control characters and marks that reverse the text direction; line
    /// breaks and tabs become spaces.
    package static func cleanName(_ name: String) -> String {
        var cleaned = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            switch scalar.value {
            case 0x09...0x0D, 0x85, 0x2028, 0x2029: cleaned.append(" ")
            case 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: continue
            default: if scalar.properties.generalCategory != .control { cleaned.append(scalar) }
            }
        }
        return String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var validationIssue: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return "预设名称必须是 1–80 个字符" }
        guard schemaVersion <= Self.currentSchemaVersion else { return "预设版本过新" }
        return options.validationIssue(for: mode)
    }

    public func applying(to current: ProcessingOptions) -> ProcessingOptions {
        var result = options
        result.outputDirectory = current.outputDirectory
        result.outputNaming = current.outputNaming
        result.imageProtectionSelections = current.imageProtectionSelections
        result.videoRangeSelections = current.videoRangeSelections
        return result
    }
}

public extension ProcessingOptions {
    var withoutPresetExcludedValues: ProcessingOptions {
        var copy = self
        copy.outputDirectory = nil
        copy.outputNaming = ProcessingOptions().outputNaming
        copy.imageProtectionSelections = []
        copy.videoRangeSelections = []
        return copy
    }
}

public enum ProcessingPresetError: LocalizedError, Sendable {
    case invalid(String)
    case tooLarge
    case duplicateName
    case notFound
    case cannotRead(String)
    case cannotWrite(String)

    public var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        case .tooLarge: return "预设文件过大，已拒绝导入"
        case .duplicateName: return "已有同名预设，请先改名"
        case .notFound: return "找不到预设"
        case .cannotRead(let message): return "无法读取预设：\(message)"
        case .cannotWrite(let message): return "无法保存预设：\(message)"
        }
    }
}

public struct ProcessingPresetLoadReport: Sendable {
    public let presets: [ProcessingPreset]
    public let issue: String?
    public init(presets: [ProcessingPreset], issue: String?) { self.presets = presets; self.issue = issue }
}

/// JSON persistence for custom presets. The file is independent from
/// UserDefaults and is injected in tests so user settings stay untouched.
public struct ProcessingPresetStore {
    public static let maximumFileBytes = 1_048_576
    public static let maximumPresetCount = 256

    public let fileURL: URL
    private let fileManager: FileManager

    public init(fileURL: URL? = nil, fileManager: FileManager = .default) {
        if let fileURL {
            self.fileURL = fileURL
        } else if let configured = ProcessInfo.processInfo.environment["JGV_PRESETS_FILE"], !configured.isEmpty {
            self.fileURL = URL(fileURLWithPath: configured)
        } else if ProcessInfo.processInfo.environment["JGV_ISOLATED_TOOL_DISCOVERY"] == "1" {
            self.fileURL = URL(fileURLWithPath: "/dev/null/jgv-presets.json")
        } else {
            let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.fileURL = support
                .appendingPathComponent("JiGuang Vision Mac", isDirectory: true)
                .appendingPathComponent("presets.json")
        }
        self.fileManager = fileManager
    }

    public var directoryURL: URL { fileURL.deletingLastPathComponent() }

    private static let builtInIDs: [String] = [
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F01",
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F02",
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F03",
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F04",
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F05",
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F06",
        "A7B64A72-3E76-4F93-BF23-DA7EA7D76F07"
    ]

    public func builtInPresets() -> [ProcessingPreset] {
        let ids = Self.builtInIDs.compactMap(UUID.init(uuidString:))
        // RIFE only reaches 60 fps from exact halves and quarters, so prefer
        // the system engine wherever this macOS provides it.
        var smooth = ProcessingOptions(preserveMetadata: true)
        smooth.interpolationSettings = InterpolationSettings(
            engine: SystemInterpolationEngineAvailability.isSupported ? .system : .rife, target: .fps60)
        return [
            ProcessingPreset(id: ids[0], name: "照片 2× 自然", mode: .imageUpscale,
                             options: ProcessingOptions(scale: 2, model: .fidelity),
                             reason: "以照片保真模型放大 2×，减少人像和纹理臆造，适合日常照片。"),
            ProcessingPreset(id: ids[1], name: "照片 4× 细节", mode: .imageUpscale,
                             options: ProcessingOptions(scale: 4, model: .general),
                             reason: "照片增强模型的 4× 推理更强调纹理和锐度，适合细节丰富的照片。"),
            ProcessingPreset(id: ids[2], name: "动漫插画 4×", mode: .imageUpscale,
                             options: ProcessingOptions(scale: 4, model: .animeDetailed),
                             reason: "动漫插画模型保留线稿、网点和清晰边缘，适合静态插画。"),
            ProcessingPreset(id: ids[3], name: "动漫视频 2×", mode: .videoUpscale,
                             options: ProcessingOptions(scale: 2, model: .anime, chunkStorageLimitGB: 6),
                             reason: "动漫视频模型有原生 2× 权重，速度快且帧间表现稳定。"),
            ProcessingPreset(id: ids[4], name: "旧视频修复", mode: .videoUpscale,
                             options: ProcessingOptions(scale: 2, model: .fidelity, preserveMetadata: true),
                             reason: "照片保真模型以 2× 自然修复旧视频，隔行画面先自动去隔行，保留媒体元数据和音轨。"),
            ProcessingPreset(id: ids[5], name: "流畅 60 帧", mode: .videoInterpolate,
                             options: smooth,
                             reason: SystemInterpolationEngineAvailability.isSupported
                                 ? "用系统引擎把任意帧率补到 60 fps（NTSC 片源为 59.94 fps），不改变像素尺寸。"
                                 : "用 RIFE 把 30 或 15 fps 的素材补到 60 fps，不改变像素尺寸。"),
            ProcessingPreset(id: ids[6], name: "照片 2× 极速", mode: .imageUpscale,
                             options: ProcessingOptions(scale: 2, model: .photoFast),
                             reason: "使用原生 2× 轻量模型，适合快速放大相机照片和批量处理。")
        ]
    }

    public func isBuiltIn(_ preset: ProcessingPreset) -> Bool {
        builtInPresets().contains { $0.id == preset.id }
    }

    private struct RawFile {
        var entries: [Any]
        let wasCorrupt: Bool
    }

    private func readRawFile() throws -> RawFile {
        guard fileManager.fileExists(atPath: fileURL.path) else { return RawFile(entries: [], wasCorrupt: false) }
        let data: Data
        do { data = try Data(contentsOf: fileURL) }
        catch { throw ProcessingPresetError.cannotRead(error.localizedDescription) }
        guard data.count <= Self.maximumFileBytes else { return RawFile(entries: [], wasCorrupt: true) }
        guard let object = try? JSONSerialization.jsonObject(with: data), let entries = object as? [Any] else {
            return RawFile(entries: [], wasCorrupt: true)
        }
        return RawFile(entries: entries, wasCorrupt: false)
    }

    private func rawDictionary(_ raw: Any) -> [String: Any]? { raw as? [String: Any] }

    private func decode(_ raw: Any) -> ProcessingPreset? {
        guard JSONSerialization.isValidJSONObject(raw), let encoded = try? JSONSerialization.data(withJSONObject: raw),
              let preset = try? JSONDecoder().decode(ProcessingPreset.self, from: encoded), preset.validationIssue == nil else { return nil }
        return preset
    }

    private func stableID(for raw: Any, index: Int, avoiding used: Set<UUID>) -> UUID {
        let bytes = (try? JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])) ?? Data()
        var hash: UInt64 = 1469598103934665603
        for byte in bytes + Data("#\(index)".utf8) { hash = (hash ^ UInt64(byte)) &* 1099511628211 }
        var salt = 0
        while true {
            let suffix = String(format: "%016llx%016llx", hash, hash ^ UInt64(salt))
            let text = "00000000-0000-4000-8000-\(suffix.suffix(12))"
            if let id = UUID(uuidString: text), !used.contains(id), !isBuiltInID(id) { return id }
            salt += 1
        }
    }

    private func isBuiltInID(_ id: UUID) -> Bool { builtInPresets().contains { $0.id == id } }

    private func decodedEntries(_ entries: [Any]) -> [(index: Int, preset: ProcessingPreset)] {
        var used = Set<UUID>()
        var result: [(Int, ProcessingPreset)] = []
        for (index, raw) in entries.enumerated() {
            guard let decoded = decode(raw) else { continue }
            var id = decoded.id
            let dictionaryID = (rawDictionary(raw)?["id"] as? String).flatMap(UUID.init(uuidString:))
            if dictionaryID == nil || isBuiltInID(id) || used.contains(id) {
                id = stableID(for: raw, index: index, avoiding: used)
            }
            let normalized = ProcessingPreset(id: id, name: decoded.name, mode: decoded.mode, options: decoded.options,
                                              reason: decoded.reason, schemaVersion: decoded.schemaVersion)
            used.insert(id)
            result.append((index, normalized))
        }
        return result
    }

    /// Built-ins are returned even if a user file is damaged. Raw entries are
    /// retained by save/delete so unknown and future fields survive a rewrite.
    public func loadReport() -> ProcessingPresetLoadReport {
        let builtIns = builtInPresets()
        let raw: RawFile
        do { raw = try readRawFile() }
        catch {
            return ProcessingPresetLoadReport(presets: builtIns, issue: "无法读取预设文件（\(fileURL.path)）：\(error.localizedDescription)")
        }
        guard !raw.wasCorrupt else {
            return ProcessingPresetLoadReport(presets: builtIns, issue: "预设文件损坏或过大，已暂不读取（\(fileURL.path)）。保存新预设时会先备份原文件。")
        }
        var result = builtIns
        var seenNames = Set(result.map { $0.name.folding(options: .caseInsensitive, locale: .current) })
        for (_, preset) in decodedEntries(raw.entries).prefix(Self.maximumPresetCount) {
            let key = preset.name.folding(options: .caseInsensitive, locale: .current)
            if seenNames.insert(key).inserted { result.append(preset) }
        }
        return ProcessingPresetLoadReport(presets: result, issue: nil)
    }

    public func load() -> [ProcessingPreset] { loadReport().presets }

    public func preset(named name: String) -> ProcessingPreset? {
        let key = ProcessingPreset.cleanName(name).folding(options: .caseInsensitive, locale: .current)
        return load().first { $0.name.folding(options: .caseInsensitive, locale: .current) == key }
    }

    public func saveCustom(_ preset: ProcessingPreset, replacingID: UUID? = nil) throws {
        try saveCustom(preset, replacingID: replacingID, rawOverride: nil)
    }

    private func saveCustom(_ preset: ProcessingPreset, replacingID: UUID?, rawOverride: [String: Any]?) throws {
        guard preset.validationIssue == nil else { throw ProcessingPresetError.invalid(preset.validationIssue!) }
        let lock = try acquireWriteLock()
        defer { lock.release() }
        var file = try readRawFile()
        if file.wasCorrupt {
            try backupCorruptFile()
            file = RawFile(entries: [], wasCorrupt: false)
        }
        var entries = file.entries
        let existing = decodedEntries(entries)
        let incomingKey = preset.name.folding(options: .caseInsensitive, locale: .current)
        if let replacingID {
            guard let match = existing.first(where: { $0.preset.id == replacingID }) else { throw ProcessingPresetError.notFound }
            guard !entries.enumerated().contains(where: { index, raw in
                index != match.index && rawName(raw) == incomingKey
            }), !builtInPresets().contains(where: { $0.id != replacingID && $0.name.folding(options: .caseInsensitive, locale: .current) == incomingKey }) else {
                throw ProcessingPresetError.duplicateName
            }
            entries[match.index] = try mergedRaw(original: entries[match.index], replacement: preset)
        } else {
            guard !loadNames(in: entries).contains(incomingKey), !builtInPresets().contains(where: { $0.name.folding(options: .caseInsensitive, locale: .current) == incomingKey }) else {
                throw ProcessingPresetError.duplicateName
            }
            let raw: [String: Any]
            if let rawOverride { raw = rawOverride } else { raw = try rawObject(preset) }
            entries.append(raw)
        }
        guard entries.count <= Self.maximumPresetCount else { throw ProcessingPresetError.invalid("预设数量过多") }
        try write(entries)
    }

    public func deleteCustom(id: UUID) throws {
        let lock = try acquireWriteLock()
        defer { lock.release() }
        var file = try readRawFile()
        if file.wasCorrupt {
            try backupCorruptFile()
            throw ProcessingPresetError.notFound
        }
        guard let index = decodedEntries(file.entries).first(where: { $0.preset.id == id })?.index else {
            throw ProcessingPresetError.notFound
        }
        file.entries.remove(at: index)
        try write(file.entries)
    }

    public func export(_ preset: ProcessingPreset, to url: URL) throws {
        guard preset.validationIssue == nil else { throw ProcessingPresetError.invalid(preset.validationIssue!) }
        let data = try JSONEncoder().encode(preset)
        guard data.count <= Self.maximumFileBytes else { throw ProcessingPresetError.tooLarge }
        do { try data.write(to: url, options: .atomic) }
        catch { throw ProcessingPresetError.cannotWrite(error.localizedDescription) }
    }

    public func importPreset(from url: URL) throws -> ProcessingPreset {
        let data: Data
        do { data = try Data(contentsOf: url) } catch { throw ProcessingPresetError.cannotRead(error.localizedDescription) }
        guard data.count <= Self.maximumFileBytes else { throw ProcessingPresetError.tooLarge }
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProcessingPresetError.invalid("预设 JSON 必须是对象") }
            let decoded = try JSONDecoder().decode(ProcessingPreset.self, from: data)
            let preset = ProcessingPreset(id: UUID(), name: decoded.name, mode: decoded.mode,
                                          options: decoded.options, reason: decoded.reason,
                                          schemaVersion: decoded.schemaVersion)
            guard preset.validationIssue == nil else { throw ProcessingPresetError.invalid(preset.validationIssue!) }
            var normalizedObject = object
            normalizedObject["id"] = preset.id.uuidString
            normalizedObject["name"] = preset.name
            try saveCustom(preset, replacingID: nil, rawOverride: normalizedObject)
            return preset
        } catch let error as ProcessingPresetError { throw error }
        catch { throw ProcessingPresetError.cannotRead(error.localizedDescription) }
    }

    public func preset(fromReference reference: String) throws -> ProcessingPreset {
        let candidate = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        let treatsAsFile = candidate.lowercased().hasSuffix(".json") || candidate.contains("/") || candidate.contains("\\")
        if treatsAsFile {
            let url = URL(fileURLWithPath: candidate)
            guard fileManager.fileExists(atPath: url.path) else { throw ProcessingPresetError.notFound }
            do {
                let attributes = try fileManager.attributesOfItem(atPath: url.path)
                guard let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumFileBytes else { throw ProcessingPresetError.tooLarge }
                let data = try Data(contentsOf: url)
                let preset = try JSONDecoder().decode(ProcessingPreset.self, from: data)
                guard preset.validationIssue == nil else { throw ProcessingPresetError.invalid(preset.validationIssue!) }
                return preset
            } catch let error as ProcessingPresetError { throw error }
            catch { throw ProcessingPresetError.cannotRead(error.localizedDescription) }
        }
        guard let preset = preset(named: candidate) else { throw ProcessingPresetError.notFound }
        return preset
    }

    private func rawName(_ raw: Any) -> String? {
        guard let dictionary = rawDictionary(raw), let name = dictionary["name"] as? String else { return nil }
        return ProcessingPreset.cleanName(name).folding(options: .caseInsensitive, locale: .current)
    }

    private func loadNames(in entries: [Any]) -> Set<String> {
        Set(entries.compactMap { rawName($0) })
    }

    private func rawObject(_ preset: ProcessingPreset) throws -> [String: Any] {
        let data = try JSONEncoder().encode(preset)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ProcessingPresetError.cannotWrite("预设编码失败") }
        return object
    }

    private func mergedRaw(original: Any, replacement: ProcessingPreset) throws -> [String: Any] {
        var dictionary = rawDictionary(original) ?? [:]
        let replacementObject = try rawObject(replacement)
        if let oldOptions = dictionary["options"] as? [String: Any],
           let newOptions = replacementObject["options"] as? [String: Any] {
            var mergedOptions = oldOptions
            for key in ProcessingOptions.CodingKeys.allCases { mergedOptions.removeValue(forKey: key.stringValue) }
            for (key, value) in newOptions { mergedOptions[key] = value }
            dictionary["options"] = mergedOptions
        } else {
            dictionary["options"] = replacementObject["options"]
        }
        for key in ["id", "name", "mode", "reason", "schemaVersion"] {
            if let value = replacementObject[key] { dictionary[key] = value } else { dictionary.removeValue(forKey: key) }
        }
        return dictionary
    }

    /// A change reads the whole file, edits it and replaces it. Without a lock
    /// two copies of the app would each keep only their own change.
    private func acquireWriteLock() throws -> AdvisoryFileLock {
        do { try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true) }
        catch { throw ProcessingPresetError.cannotWrite(error.localizedDescription) }
        let deadline = Date().addingTimeInterval(3)
        while true {
            do { return try AdvisoryFileLock.acquire(at: fileURL.appendingPathExtension("lock"), blocking: false) }
            catch AdvisoryFileLock.AcquisitionError.contended {
                guard Date() < deadline else {
                    throw ProcessingPresetError.cannotWrite("另一个 JiGuang Vision 正在保存预设，请稍后再试")
                }
                usleep(10_000)
            } catch let error as AdvisoryFileLock.AcquisitionError {
                throw ProcessingPresetError.cannotWrite(error.systemMessage)
            }
        }
    }

    private func backupCorruptFile() throws {
        guard fileManager.fileExists(atPath: fileURL.path) else { return }
        let suffix = Int(Date().timeIntervalSince1970 * 1_000).description
        let backup = fileURL.appendingPathExtension("corrupt-\(suffix)")
        do { try fileManager.moveItem(at: fileURL, to: backup) }
        catch { throw ProcessingPresetError.cannotWrite("无法备份损坏的预设文件：\(error.localizedDescription)") }
    }

    private func write(_ entries: [Any]) throws {
        guard let data = try? JSONSerialization.data(withJSONObject: entries, options: [.prettyPrinted, .sortedKeys]) else {
            throw ProcessingPresetError.cannotWrite("预设 JSON 编码失败")
        }
        guard data.count <= Self.maximumFileBytes else { throw ProcessingPresetError.tooLarge }
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        } catch { throw ProcessingPresetError.cannotWrite(error.localizedDescription) }
    }
}
