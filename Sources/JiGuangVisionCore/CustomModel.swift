import CryptoKit
import CoreGraphics
import Foundation
import ImageIO

/// Metadata and integrity information for an imported ncnn model pair.
public struct CustomModelRecord: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var nativeScale: Int
    public var paramBytes: Int64
    public var binBytes: Int64
    public var paramSHA256: String
    public var binSHA256: String
    public var importedAt: Date
    public var displayName: String?
    /// Optional frontend compatibility alias inferred from graph structure.
    public var engineModelName: String?
    public var metadata: [String: String]

    public init(
        id: String,
        name: String,
        nativeScale: Int,
        paramBytes: Int64,
        binBytes: Int64,
        paramSHA256: String,
        binSHA256: String,
        importedAt: Date,
        displayName: String? = nil,
        engineModelName: String? = nil,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.name = name
        self.nativeScale = nativeScale
        self.paramBytes = paramBytes
        self.binBytes = binBytes
        self.paramSHA256 = paramSHA256
        self.binSHA256 = binSHA256
        self.importedAt = importedAt
        self.displayName = displayName
        self.engineModelName = engineModelName
        self.metadata = metadata
    }

    public var totalBytes: Int64 { max(0, paramBytes) + max(0, binBytes) }
    public var title: String { "\(displayName ?? name)（\(nativeScale)×）" }
}

public enum CustomModelError: LocalizedError, Sendable {
    case invalidName
    case tooManyModels
    case unsupportedFormat(String)
    case invalidParam(String)
    case missingPair(String)
    case duplicate(String)
    case unsafePath(String)
    case integrity(String)
    case unavailable(String)
    case inferenceFailed(String)
    case batchFailed([String])
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidName: return "模型名称无效或过长"
        case .tooManyModels: return "自定义模型最多保留 64 个，请先删除不用的模型"
        case .unsupportedFormat(let name): return "“\(name)”不是 ncnn 文本 .param 文件。请先转换为 ncnn（.param + .bin）"
        case .invalidParam(let message): return "ncnn 参数图无效：模型参数文件无效：\(message)"
        case .missingPair(let name): return "ncnn 模型“\(name)”缺少同名 .bin 文件"
        case .duplicate(let name): return "已存在同名模型“\(name)”，如需替换请使用 --replace"
        case .unsafePath(let message): return "模型路径不安全：\(message)"
        case .integrity(let message): return "模型完整性校验失败：\(message)"
        case .unavailable(let message): return message
        case .inferenceFailed(let message): return "模型推理验证失败：\(message)"
        case .batchFailed(let messages): return "以下模型导入失败：\n" + messages.joined(separator: "\n")
        case .cancelled: return "模型导入已取消"
        }
    }
}

/// A model selected by processing settings. Keeping the custom and built-in
/// cases here prevents model-specific conditionals from spreading through the
/// media pipeline.
public struct CurrentUpscaleModel: Sendable, Equatable {
    public enum Source: Sendable, Equatable {
        case builtin(UpscaleModel)
        case custom(CustomModelRecord)
    }

    public let source: Source
    public var name: String {
        switch source {
        case .builtin(let model): return model.rawValue
        case .custom(let record): return record.engineModelName ?? record.name
        }
    }
    public var title: String {
        switch source {
        case .builtin(let model): return model.title
        case .custom(let record): return record.title
        }
    }
    public var summary: String {
        switch source {
        case .builtin(let model): return model.summary
        case .custom(let record): return "第三方 ncnn 模型 · 原生 \(record.nativeScale)×"
        }
    }
    public var inferenceScale: Int {
        switch source {
        case .builtin(let model): return model.inferenceScale(for: 2)
        case .custom(let record): return record.nativeScale
        }
    }
    public func inferenceScale(for requestedScale: Int) -> Int {
        switch source {
        case .builtin(let model): return model.inferenceScale(for: requestedScale)
        case .custom(let record): return record.nativeScale
        }
    }
    public func engineModelName(forInferenceScale scale: Int) -> String {
        switch source {
        case .builtin(let model): return model.engineModelName(forInferenceScale: scale)
        case .custom(let record): return record.engineModelName ?? record.name
        }
    }
    public var requiredModelFilenames: [String] {
        switch source {
        case .builtin(let model): return model.requiredModelFilenames
        case .custom(let record): return ["\(record.name).param", "\(record.name).bin"]
        }
    }
    /// Says which network made a picture, down to the contents of its files.
    var taskIdentifier: String {
        switch source {
        case .builtin(let model): return model.rawValue
        case .custom(let record): return "custom:\(record.name):\(record.paramSHA256):\(record.binSHA256)"
        }
    }
    public var isCustom: Bool {
        if case .custom = source { return true }
        return false
    }
}

public extension ProcessingOptions {
    /// Resolves and verifies the selected model once at task start.
    func resolvedModelForTask() throws -> CurrentUpscaleModel {
        guard let customName = customModelName, !customName.isEmpty else {
            return CurrentUpscaleModel(source: .builtin(model))
        }
        let record = try CustomModelStore().validateIntegrity(named: customName)
        return CurrentUpscaleModel(source: .custom(record))
    }

    /// Filled by the application immediately before a task starts. It is
    /// deliberately excluded from settings and recovery files, so a resumed
    /// task resolves and verifies the model once for that run.
    var resolvedCurrentModel: CurrentUpscaleModel? {
        get { resolvedCurrentModelStorage }
        set { resolvedCurrentModelStorage = newValue }
    }

    /// Resolves the selected model once from settings and the model registry.
    /// A missing custom record remains represented as a custom selection so the
    /// caller can report the missing name instead of silently falling back.
    var currentModel: CurrentUpscaleModel {
        if let resolved = resolvedCurrentModel { return resolved }
        guard let customModelName, !customModelName.isEmpty,
              let record = try? CustomModelStore().record(named: customModelName) else {
            if let customModelName, !customModelName.isEmpty {
                return CurrentUpscaleModel(source: .custom(CustomModelRecord(
                    id: customModelName, name: customModelName, nativeScale: 0,
                    paramBytes: 0, binBytes: 0, paramSHA256: "", binSHA256: "", importedAt: .distantPast)))
            }
            return CurrentUpscaleModel(source: .builtin(model))
        }
        return CurrentUpscaleModel(source: .custom(record))
    }
}

/// Isolated registry and atomic importer for user supplied ncnn models.
public final class CustomModelStore: @unchecked Sendable {
    public static let maximumModels = 64
    public static let maximumParamBytes: Int64 = 64 * 1_024 * 1_024
    public static let maximumModelBytes: Int64 = 8 * 1_024 * 1_024 * 1_024

    public let rootURL: URL
    private let fileManager = FileManager.default
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var recordCache: [String: [CustomModelRecord]] = [:]

    public init(rootURL: URL? = nil, environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let rootURL {
            self.rootURL = rootURL.standardizedFileURL
        } else if let override = environment["JGV_CUSTOM_MODELS_DIR"], !override.isEmpty {
            self.rootURL = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        } else if environment["JGV_ISOLATED_TOOL_DISCOVERY"] == "1" || !(environment["JGV_UI_SMOKE_TEST_ROOT"] ?? "").isEmpty {
            // Isolated CLI/selftests must never resolve the user's Library.
            self.rootURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("JiGuang Vision Isolated Custom Models", isDirectory: true)
        } else {
            let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.rootURL = support.appendingPathComponent("JiGuang Vision Mac/custom-models", isDirectory: true)
        }
    }

    public func list() throws -> [CustomModelRecord] {
        let cacheKey = rootURL.path
        Self.cacheLock.lock()
        if let cached = Self.recordCache[cacheKey] {
            Self.cacheLock.unlock()
            return cached
        }
        Self.cacheLock.unlock()
        guard fileManager.fileExists(atPath: rootURL.path) else { return [] }
        let modelsRoot = rootURL.appendingPathComponent("models", isDirectory: true)
        guard fileManager.fileExists(atPath: modelsRoot.path) else { return [] }
        let children = try fileManager.contentsOfDirectory(at: modelsRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        let records: [CustomModelRecord] = children.compactMap { child in
            guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
            let metadataURL = child.appendingPathComponent("model.json")
            guard fileManager.fileExists(atPath: metadataURL.path) else { return nil }
            // One damaged or hand-copied folder must not hide the other models.
            guard let data = try? Data(contentsOf: metadataURL),
                  let record = try? JSONDecoder.customModelDecoder.decode(CustomModelRecord.self, from: data),
                  record.name == child.lastPathComponent else { return nil }
            return record
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        Self.cacheLock.lock()
        Self.recordCache[cacheKey] = records
        Self.cacheLock.unlock()
        return records
    }

    private func invalidateCache() {
        Self.cacheLock.lock()
        Self.recordCache.removeValue(forKey: rootURL.path)
        Self.cacheLock.unlock()
    }

    public func record(named name: String) throws -> CustomModelRecord? {
        try list().first { $0.name == name }
    }

    public func directory(for record: CustomModelRecord) -> URL {
        rootURL.appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(record.name, isDirectory: true)
    }

    public func validateIntegrity(named name: String) throws -> CustomModelRecord {
        guard let record = try record(named: name) else { throw CustomModelError.unavailable("缺少自定义模型“\(name)”") }
        let directory = directory(for: record)
        let param = directory.appendingPathComponent("\(record.name).param")
        let bin = directory.appendingPathComponent("\(record.name).bin")
        guard fileManager.fileExists(atPath: param.path), fileManager.fileExists(atPath: bin.path) else {
            throw CustomModelError.integrity("“\(record.name)”的模型文件不完整，请重新导入")
        }
        let paramBytes = Int64((try fileManager.attributesOfItem(atPath: param.path)[.size] as? NSNumber)?.int64Value ?? -1)
        let binBytes = Int64((try fileManager.attributesOfItem(atPath: bin.path)[.size] as? NSNumber)?.int64Value ?? -1)
        guard paramBytes == record.paramBytes, binBytes == record.binBytes else {
            throw CustomModelError.integrity("“\(record.name)”文件大小已改变，请重新导入")
        }
        guard try sha256(param) == record.paramSHA256, try sha256(bin) == record.binSHA256 else {
            throw CustomModelError.integrity("“\(record.name)”文件内容已改变，请重新导入")
        }
        return record
    }


    public func remove(named name: String) throws {
        guard fileManager.fileExists(atPath: rootURL.path) else { throw CustomModelError.unavailable("找不到自定义模型“\(name)”") }
        let lock = try acquireLock()
        defer { lock.release() }
        guard let record = try record(named: name) else { throw CustomModelError.unavailable("找不到自定义模型“\(name)”") }
        let url = directory(for: record)
        guard url.standardizedFileURL.path.hasPrefix(rootURL.standardizedFileURL.path + "/") else {
            throw CustomModelError.unsafePath(url.path)
        }
        try fileManager.trashItem(at: url, resultingItemURL: nil)
        try? DurableFileSystem.synchronizeDirectory(rootURL)
        invalidateCache()
    }

    public func rename(named name: String, to newName: String) throws -> CustomModelRecord {
        let cleaned = try Self.cleanedName(newName)
        guard fileManager.fileExists(atPath: rootURL.path) else { throw CustomModelError.unavailable("找不到自定义模型“\(name)”") }
        let lock = try acquireLock()
        defer { lock.release() }
        guard let old = try record(named: name) else { throw CustomModelError.unavailable("找不到自定义模型“\(name)”") }
        guard cleaned != old.name else { return old }
        if try record(named: cleaned) != nil { throw CustomModelError.duplicate(cleaned) }
        let oldURL = directory(for: old)
        let newURL = rootURL.appendingPathComponent("models", isDirectory: true).appendingPathComponent(cleaned, isDirectory: true)
        try DurableFileSystem.renameExclusively(oldURL, to: newURL)
        let oldParam = newURL.appendingPathComponent("\(old.name).param")
        let oldBin = newURL.appendingPathComponent("\(old.name).bin")
        let newParam = newURL.appendingPathComponent("\(cleaned).param")
        let newBin = newURL.appendingPathComponent("\(cleaned).bin")
        if fileManager.fileExists(atPath: oldParam.path) { try DurableFileSystem.renameExclusively(oldParam, to: newParam) }
        if fileManager.fileExists(atPath: oldBin.path) { try DurableFileSystem.renameExclusively(oldBin, to: newBin) }
        var updated = old
        updated.id = cleaned
        updated.name = cleaned
        let data = try JSONEncoder.customModelEncoder.encode(updated)
        try DurableFileSystem.writeAtomically(data, to: newURL.appendingPathComponent("model.json"))
        try DurableFileSystem.synchronizeDirectory(newURL)
        invalidateCache()
        return updated
    }

    public struct ImportProgress: Sendable {
        public let completed: Int
        public let total: Int
        public let detail: String
        public init(completed: Int, total: Int, detail: String) { self.completed = completed; self.total = total; self.detail = detail }
        public var fraction: Double { total > 0 ? Double(completed) / Double(total) : 0 }
    }

    public func importModels(
        from inputs: [URL],
        replace: Bool = false,
        validateInference: Bool = true,
        progress: @escaping @Sendable (ImportProgress) -> Void = { _ in }
    ) async throws -> [CustomModelRecord] {
        guard !inputs.isEmpty else { throw CustomModelError.unavailable("请指定 .param 文件或模型文件夹") }
        try Task.checkCancellation()
        let pairs = try collectPairs(inputs)
        guard !pairs.isEmpty else { throw CustomModelError.missingPair("未找到成对的 ncnn .param 和 .bin 文件") }
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        let lock = try acquireLock()
        defer { lock.release() }
        try fileManager.createDirectory(at: rootURL.appendingPathComponent("models", isDirectory: true), withIntermediateDirectories: true)
        let existing = try list()
        let incomingNames = Set(pairs.map(\.name))
        let replacedCount = existing.filter { incomingNames.contains($0.name) }.count
        let projectedCount = existing.count - (replace ? replacedCount : 0) + pairs.count
        guard projectedCount <= Self.maximumModels else {
            throw CustomModelError.tooManyModels
        }
        var results: [CustomModelRecord] = []
        var failures: [String] = []
        for (index, pair) in pairs.enumerated() {
            try Task.checkCancellation()
            progress(ImportProgress(completed: index, total: pairs.count, detail: "正在检查 \(pair.name)"))
            do {
                let parsed = try parseParam(pair.param)
                let nativeScale = parsed.inferredScale
                guard (1...4).contains(nativeScale) else { throw CustomModelError.invalidParam("推算倍率为 \(nativeScale)×，只支持 1×–4×") }
                let cleanedName = try Self.cleanedName(pair.name)
                if !replace, existing.contains(where: { $0.name == cleanedName }) { throw CustomModelError.duplicate(cleanedName) }
                let record = try await importOne(pair: pair, parsed: parsed, name: cleanedName, nativeScale: nativeScale, replace: replace, validateInference: validateInference)
                results.append(record)
                progress(ImportProgress(completed: index + 1, total: pairs.count, detail: "已导入 \(record.title)"))
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CustomModelError {
                if case .duplicate = error { throw error }
                failures.append("\(pair.name)：\(error.localizedDescription)")
                progress(ImportProgress(completed: index + 1, total: pairs.count, detail: "\(pair.name)：\(error.localizedDescription)"))
            } catch {
                failures.append("\(pair.name)：\(error.localizedDescription)")
                progress(ImportProgress(completed: index + 1, total: pairs.count, detail: "\(pair.name)：\(error.localizedDescription)"))
            }
        }
        invalidateCache()
        if !failures.isEmpty { throw CustomModelError.batchFailed(failures) }
        return results
    }

    private struct Pair { let name: String; let param: URL; let bin: URL }
    private struct ParsedParam {
        var text: String
        var inputBlob: String
        var outputBlob: String
        var inferredScale: Int
        var engineModelName: String?
    }

    private func collectPairs(_ inputs: [URL]) throws -> [Pair] {
        var files: [URL] = []
        for input in inputs {
            let url = input.standardizedFileURL
            var directory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &directory) else {
                throw CustomModelError.unavailable("找不到输入：\(url.path)")
            }
            if directory.boolValue {
                let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])
                while let child = enumerator?.nextObject() as? URL {
                    guard child.pathExtension.lowercased() == "param" || child.pathExtension.lowercased() == "bin" else { continue }
                    files.append(try sourceFileURL(child))
                }
            } else {
                files.append(try sourceFileURL(url))
            }
        }
        // Selecting one .param automatically finds its sibling .bin.
        var extraFiles: [URL] = []
        for file in files where file.pathExtension.lowercased() == "param" {
            let sibling = file.deletingPathExtension().appendingPathExtension("bin")
            if !files.contains(where: { $0.standardizedFileURL == sibling.standardizedFileURL }),
               !extraFiles.contains(where: { $0.standardizedFileURL == sibling.standardizedFileURL }),
               fileManager.fileExists(atPath: sibling.path) {
                extraFiles.append(try sourceFileURL(sibling))
            }
        }
        files.append(contentsOf: extraFiles)
        var params: [String: URL] = [:]
        var bins: [String: URL] = [:]
        for file in files {
            let ext = file.pathExtension.lowercased()
            guard ["param", "bin"].contains(ext) else {
                throw CustomModelError.unsupportedFormat(file.lastPathComponent)
            }
            let stem = file.deletingPathExtension().lastPathComponent
            if ext == "param" { params[stem] = file } else { bins[stem] = file }
        }
        return params.keys.sorted().map { name in
            guard let param = params[name], let bin = bins[name] else { return nil }
            return Pair(name: name, param: param, bin: bin)
        }.compactMap { $0 }
    }

    private func parseParam(_ url: URL) throws -> ParsedParam {
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= Self.maximumParamBytes else { throw CustomModelError.invalidParam("文件大小超过 64 MiB 限制") }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        guard data.first != 0 else { throw CustomModelError.unsupportedFormat(url.lastPathComponent) }
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "7767517" else {
            throw CustomModelError.unsupportedFormat(url.lastPathComponent)
        }
        guard lines.count >= 2 else { throw CustomModelError.invalidParam("缺少层数和 blob 数") }
        let counts = lines[1].split(whereSeparator: { $0 == " " || $0 == "\t" }).compactMap { Int($0) }
        guard counts.count == 2, counts[0] > 0, counts[0] <= 100_000, counts[1] > 0, counts[1] <= 1_000_000 else {
            throw CustomModelError.invalidParam("层数或 blob 数无效")
        }
        guard lines.count >= counts[0] + 2 else { throw CustomModelError.invalidParam("层定义不完整") }
        var inputBlob: String?
        var scales: [Double] = []
        var blobScales: [String: Double] = ["data": 1]
        var produced = Set<String>()
        var consumed = Set<String>()
        for line in lines.dropFirst(2).prefix(counts[0]) {
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard tokens.count >= 4, let inputCount = Int(tokens[2]), let outputCount = Int(tokens[3]), inputCount >= 0, outputCount >= 0,
                  tokens.count >= 4 + inputCount + outputCount else { throw CustomModelError.invalidParam("层定义格式无效") }
            let start = 4
            let inputs = Array(tokens[start..<(start + inputCount)])
            let outputs = Array(tokens[(start + inputCount)..<(start + inputCount + outputCount)])
            consumed.formUnion(inputs); produced.formUnion(outputs)
            var layerFactor = 1.0
            if tokens[0].lowercased() == "interp" {
                let parameters = tokens.dropFirst(4 + inputCount + outputCount)
                if let token = parameters.first(where: { $0.hasPrefix("1=") }),
                   let value = Double(token.dropFirst(2)), value.isFinite, value > 0 {
                    layerFactor = value
                    scales.append(value)
                }
            } else if tokens[0].lowercased() == "pixelshuffle" {
                for token in tokens.dropFirst(4 + inputCount + outputCount) where token.hasPrefix("0=") {
                    if let value = Int(token.dropFirst(2)), value > 0 {
                        let root = Int(Double(value).squareRoot().rounded())
                        if root * root == value { layerFactor = Double(root); scales.append(Double(root)) }
                    }
                }
            } else if ["convolution", "deconvolution"].contains(tokens[0].lowercased()) {
                if let token = tokens.dropFirst(4 + inputCount + outputCount).first(where: { $0.hasPrefix("3=") }),
                   let stride = Double(token.dropFirst(2)), stride.isFinite, stride > 1 {
                    layerFactor = 1 / stride
                }
            }
            let inputScale = inputs.compactMap { blobScales[$0] }.max() ?? 1
            for output in outputs { blobScales[output] = inputScale * layerFactor }
            if tokens[0].lowercased() == "input" {
                guard inputCount == 0, outputCount == 1 else { throw CustomModelError.invalidParam("Input 层必须只有一个输出") }
                if inputBlob != nil { throw CustomModelError.invalidParam("模型包含多个输入") }
                inputBlob = outputs[0]
            }
        }
        guard let inputBlob else { throw CustomModelError.invalidParam("缺少 Input 层") }
        let externalOutputs = produced.subtracting(consumed)
        guard externalOutputs.count == 1, let outputBlob = externalOutputs.first else {
            throw CustomModelError.invalidParam("模型必须恰好一个输出")
        }
        // A final convolution can emit RGB directly. Some ncnn graphs use
        // PixelShuffle branches followed by a binary merge, which also keeps
        // three channels and is valid for image output.
        let hasRGBConvolution = lines.dropFirst(2).prefix(counts[0]).contains(where: { line in
            let t = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            return t.first?.lowercased().contains("convolution") == true && t.dropFirst(4).contains(where: { $0 == "0=3" })
        })
        let hasThreeChannelUpsampleGraph = lines.dropFirst(2).prefix(counts[0]).contains(where: { $0.lowercased().hasPrefix("pixelshuffle") }) &&
            lines.dropFirst(2).prefix(counts[0]).contains(where: { $0.lowercased().hasPrefix("binaryop") || $0.lowercased().hasPrefix("eltwise") })
        guard hasRGBConvolution || hasThreeChannelUpsampleGraph else { throw CustomModelError.invalidParam("输出必须是 3 通道 RGB") }
        let positive = scales.filter { $0 > 1.0001 }
        guard positive.allSatisfy({ $0 <= 4.0001 }) else { throw CustomModelError.invalidParam("网络推算倍率超过 4×，暂不支持") }
        let product = positive.reduce(1.0) { $0 * $1 }
        guard product <= 16.0001 else { throw CustomModelError.invalidParam("网络推算倍率超过 4×，暂不支持") }
        let candidate = Int((blobScales[outputBlob] ?? 1).rounded())
        let nativeScale = [1, 2, 3, 4].contains(candidate) ? candidate : 1
        let rewritten = rewriteBlobNames(lines: lines, layerCount: counts[0], input: inputBlob, output: outputBlob)
        let engineModelName = (candidate == 2 && lines.dropFirst(2).prefix(counts[0]).contains(where: { $0.lowercased().hasPrefix("convolution") && $0.contains("3=2") })) ? "realesrgan-x2plus" : nil
        return ParsedParam(text: rewritten, inputBlob: inputBlob, outputBlob: outputBlob, inferredScale: nativeScale, engineModelName: engineModelName)
    }

    private func rewriteBlobNames(lines: [String], layerCount: Int, input: String, output: String) -> String {
        var result = ["7767517", lines[1]]
        for line in lines.dropFirst(2).prefix(layerCount) {
            var tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            if tokens.count >= 4, let inputCount = Int(tokens[2]), let outputCount = Int(tokens[3]), tokens.count >= 4 + inputCount + outputCount {
                let first = 4
                for index in first..<(first + inputCount + outputCount) {
                    if tokens[index] == input { tokens[index] = "data" }
                    if tokens[index] == output { tokens[index] = "output" }
                }
            }
            result.append(tokens.joined(separator: " "))
        }
        return result.joined(separator: "\n") + "\n"
    }

    private func importOne(pair: Pair, parsed: ParsedParam, name: String, nativeScale: Int, replace: Bool, validateInference: Bool) async throws -> CustomModelRecord {
        let binAttrs = try fileManager.attributesOfItem(atPath: pair.bin.path)
        let binBytes = (binAttrs[.size] as? NSNumber)?.int64Value ?? 0
        guard binBytes > 0, binBytes <= Self.maximumModelBytes else { throw CustomModelError.integrity(".bin 大小无效或超过 8 GiB") }
        let modelsRoot = rootURL.appendingPathComponent("models", isDirectory: true)
        let staging = modelsRoot.appendingPathComponent(".jgv-import-\(UUID().uuidString)", isDirectory: true)
        let destination = modelsRoot.appendingPathComponent(name, isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        let resolvedBin = pair.bin.resolvingSymlinksInPath().standardizedFileURL
        let sourceRoot = resolvedBin.deletingLastPathComponent()
        let relativeBin = resolvedBin.lastPathComponent
        try DurableFileSystem.copyRegularFiles([relativeBin], from: sourceRoot, into: staging, cancellationCheck: { try Task.checkCancellation() })
        try DurableFileSystem.writeAtomically(Data(parsed.text.utf8), to: staging.appendingPathComponent("\(name).param"))
        let copiedBin = staging.appendingPathComponent(relativeBin)
        let targetBin = staging.appendingPathComponent("\(name).bin")
        if copiedBin.path != targetBin.path { try DurableFileSystem.rename(copiedBin, to: targetBin) }
        let paramURL = staging.appendingPathComponent("\(name).param")
        if let alias = parsed.engineModelName, alias != name {
            try fileManager.copyItem(at: paramURL, to: staging.appendingPathComponent("\(alias).param"))
            try fileManager.copyItem(at: targetBin, to: staging.appendingPathComponent("\(alias).bin"))
        }
        let paramHash = try sha256(paramURL)
        let binHash = try sha256(targetBin)
        let paramSize = Int64((try fileManager.attributesOfItem(atPath: paramURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        let record = CustomModelRecord(id: name, name: name, nativeScale: nativeScale, paramBytes: paramSize, binBytes: binBytes, paramSHA256: paramHash, binSHA256: binHash, importedAt: Date(), engineModelName: parsed.engineModelName)
        try DurableFileSystem.writeAtomically(try JSONEncoder.customModelEncoder.encode(record), to: staging.appendingPathComponent("model.json"))
        if validateInference { try await validateImportedModel(staging: staging, record: record) }
        try DurableFileSystem.synchronizeDirectory(staging)
        if fileManager.fileExists(atPath: destination.path) {
            guard replace else { throw CustomModelError.duplicate(name) }
            try DurableFileSystem.swap(staging, destination)
            try? fileManager.removeItem(at: staging)
        } else {
            try DurableFileSystem.renameExclusively(staging, to: destination)
        }
        try DurableFileSystem.synchronizeDirectory(rootURL)
        return record
    }

    private func validateImportedModel(staging: URL, record: CustomModelRecord) async throws {
        guard let executable = ToolLocator.discover().realESRGAN else { return }
        let fixture = staging.appendingPathComponent(".validation-input.png")
        let output = staging.appendingPathComponent(".validation-output.png")
        defer { try? fileManager.removeItem(at: fixture); try? fileManager.removeItem(at: output) }
        try writeValidationImage(to: fixture)
        let runner = ProcessRunner()
        let task = Task { try await runner.run(executable: executable, arguments: ["-i", fixture.path, "-o", output.path, "-s", String(record.nativeScale), "-n", record.name, "-m", staging.path, "-t", "32", "-g", "0", "-f", "png"], maximumCapturedOutputBytes: ProcessRunner.maximumDiagnosticOutputBytes) }
        do {
            let diagnostic = try await withThrowingTaskGroup(of: String.self) { group -> String in
                group.addTask { try await task.value }
                group.addTask {
                    try await Task.sleep(for: .seconds(45))
                    throw CustomModelError.inferenceFailed("推理验证超时（45 秒）")
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
            if let issue = MediaProcessor.realESRGANDiagnosticIssue(in: diagnostic) {
                throw CustomModelError.inferenceFailed("模型文件损坏或不完整，无法加载。\(issue)")
            }
        } catch is CancellationError {
            await runner.cancelAndWait()
            throw CustomModelError.cancelled
        } catch let error as CustomModelError {
            await runner.cancelAndWait()
            throw error
        } catch {
            await runner.cancelAndWait()
            throw CustomModelError.inferenceFailed("模型文件损坏或不完整，无法加载：\(error.localizedDescription)")
        }
        guard fileManager.fileExists(atPath: output.path), let size = try? ImageQualityAuditor.orientedPixelSize(at: output), size.width == 17 * record.nativeScale, size.height == 19 * record.nativeScale else {
            throw CustomModelError.inferenceFailed("输出尺寸与推算的 \(record.nativeScale)× 不符")
        }
        let inputMeans = try rgbMeans(at: fixture)
        let outputMeans = try rgbMeans(at: output)
        guard (outputMeans.max() ?? 0) > 0.015 else { throw CustomModelError.inferenceFailed("输出是全黑或空白画面") }
        let originalError = zip(outputMeans, inputMeans).reduce(0) { $0 + abs($1.0 - $1.1) }
        let swappedError = abs(outputMeans[0] - inputMeans[2]) + abs(outputMeans[1] - inputMeans[1]) + abs(outputMeans[2] - inputMeans[0])
        if swappedError + 0.04 < originalError { throw CustomModelError.inferenceFailed("输出颜色疑似红蓝颠倒") }
        guard outputMeans.allSatisfy(\.isFinite) else { throw CustomModelError.inferenceFailed("输出含无效数值") }
    }

    private func rgbMeans(at url: URL) throws -> [Double] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil), let provider = image.dataProvider, let data = provider.data as Data? else { throw CustomModelError.inferenceFailed("无法读取验证输出") }
        let bytes = [UInt8](data); let channels = image.bitsPerPixel / 8
        guard channels >= 3 else { throw CustomModelError.inferenceFailed("验证输出不是 RGB 图片") }
        var sums = [Double](repeating: 0, count: 3); var count = 0.0
        for index in stride(from: 0, to: bytes.count - channels + 1, by: channels) { sums[0] += Double(bytes[index]) / 255; sums[1] += Double(bytes[index + 1]) / 255; sums[2] += Double(bytes[index + 2]) / 255; count += 1 }
        return count > 0 ? sums.map { $0 / count } : [0, 0, 0]
    }

    private func writeValidationImage(to url: URL) throws {
        let width = 17, height = 19
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let image = context.makeImage() else { throw CustomModelError.inferenceFailed("无法创建验证图片") }
        context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 0.1, blue: 0.2, alpha: 1)); context.fill(CGRect(x: 1, y: 2, width: 7, height: 8))
        context.setFillColor(CGColor(red: 0.1, green: 1, blue: 0.2, alpha: 1)); context.fill(CGRect(x: 8, y: 9, width: 8, height: 9))
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw CustomModelError.inferenceFailed("无法写入验证图片") }
        CGImageDestinationAddImage(destination, context.makeImage() ?? image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CustomModelError.inferenceFailed("无法写入验证图片") }
    }

    private func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }; var hash = SHA256()
        while true { let data = try handle.read(upToCount: 4 * 1_024 * 1_024) ?? Data(); if data.isEmpty { break }; hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func acquireLock() throws -> AdvisoryFileLock {
        try AdvisoryFileLock.acquire(at: rootURL.appendingPathComponent(".lock"), blocking: true)
    }

    private func sourceFileURL(_ url: URL) throws -> URL {
        let info = try fileManager.attributesOfItem(atPath: url.path)
        if let type = info[.type] as? FileAttributeType, type == .typeSymbolicLink {
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL; var directory: ObjCBool = false
            guard fileManager.fileExists(atPath: resolved.path, isDirectory: &directory), !directory.boolValue else { throw CustomModelError.unsafePath(url.path) }
        }
        return url
    }

    public static func cleanedName(_ name: String) throws -> String {
        let filtered = name.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7f && scalar.value != 0x202e && scalar.value != 0x202d && scalar.value != 0x202c && scalar != "/" && scalar != "\\"
        }
        let cleaned = String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != "..", cleaned.utf8.count <= 80 else { throw CustomModelError.invalidName }
        return cleaned
    }
}

private extension JSONEncoder {
    static var customModelEncoder: JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]; return encoder
    }
}
private extension JSONDecoder {
    static var customModelDecoder: JSONDecoder { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }
}
