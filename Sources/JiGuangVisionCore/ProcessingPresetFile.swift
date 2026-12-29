import Darwin
import Foundation

/// Standalone files have a stricter contract than the user's settings and
/// legacy JSON library. Decode with the shared model, then verify that no
/// unknown, missing or malformed field was silently discarded or defaulted.
enum ProcessingPresetFile {
    static let fileExtension = "jgvpreset"
    private static let invalid = ProcessingPresetError.invalid("预设结构或参数不符合当前版本，请重新导出预设")

    static func data(for preset: ProcessingPreset) throws -> Data {
        var safe = ProcessingPreset(id: preset.id, name: preset.name, mode: preset.mode, options: preset.options,
                                    reason: preset.reason, schemaVersion: preset.schemaVersion)
        // Only geometry is portable. The local display UUID and user-assigned
        // hardware name must not leave this Mac with a shared preset.
        if case .display(let target, let fit) = safe.options.imageOutputSizing, target.displayUUID != nil {
            safe.options.imageOutputSizing = .display(.init(width: target.width, height: target.height,
                                                            name: target.pixelSizeText), fit)
        }
        try validate(safe)
        guard var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(safe)) as? [String: Any],
              var options = object["options"] as? [String: Any] else { throw invalid }
        for key in ["outputDirectory", "outputNaming", "imageProtectionSelections", "videoRangeSelections"] {
            options.removeValue(forKey: key)
        }
        // Keep the canonical schema-1 representation for existing presets.
        if safe.options.imageCompression == .init() { options.removeValue(forKey: "imageCompression") }
        object["options"] = options
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func read(_ url: URL) throws -> ProcessingPreset {
        do {
            let bytes: Data
            do { bytes = try QueueLocalFile.read(url, limit: ProcessingPresetStore.maximumFileBytes) }
            catch CocoaError.fileReadTooLarge { throw ProcessingPresetError.tooLarge }
            catch CocoaError.fileReadCorruptFile { throw invalid }
            let strict = url.pathExtension.lowercased() == fileExtension
            if strict { try checkStructure(bytes) }
            let preset = try JSONDecoder().decode(ProcessingPreset.self, from: bytes)
            if strict {
                guard var original = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      var options = original["options"] as? [String: Any] else { throw invalid }
                // Earlier schema-1 exports predate photo adjustments. Admit
                // only the missing whole field, never a partial nested value.
                if options["photoAdjustments"] == nil {
                    options["photoAdjustments"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(PhotoAdjustments()))
                    original["options"] = options
                }
                let canonical = try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys, .withoutEscapingSlashes])
                guard try canonical == data(for: preset) else { throw invalid }
            } else {
                // v1.12 exported plain JSON and allowed partial options.
                try validate(preset)
            }
            return preset
        } catch let issue as ProcessingPresetError {
            throw issue
        } catch is DecodingError {
            throw invalid
        } catch {
            throw ProcessingPresetError.cannotRead(error.localizedDescription)
        }
    }

    private static func validate(_ preset: ProcessingPreset) throws {
        let options = preset.options
        if let name = options.customModelName {
            guard (try? CustomModelStore.cleanedName(name)) == name else { throw invalid }
        }
        if let issue = preset.validationIssue { throw ProcessingPresetError.invalid(issue) }
        if let issue = options.imageCompressionIssue {
            throw ProcessingPresetError.invalid(issue)
        }
        guard (1...4).contains(options.scale), [2, 4].contains(options.interpolationFactor),
              [1, 2, 4, 8].contains(options.interpolationSettings.slowMotionFactor),
              options.tileSize == 0 || (32...32_768).contains(options.tileSize),
              (1...64).contains(options.chunkStorageLimitGB), (0...1).contains(options.imageAIStrength),
              options.photoAdjustments.validationIssue == nil,
              (0...999_999).contains(options.generativeSeed) else { throw invalid }
    }

    /// Foundation accepts duplicate keys and trailing commas. Check just
    /// these ambiguities, leaving syntax and value parsing to JSONDecoder.
    private static func checkStructure(_ bytes: Data) throws {
        var scopes: [Set<String>] = []
        var previous: UInt8?
        var i = bytes.startIndex
        func whitespace(_ byte: UInt8) -> Bool { byte == 32 || byte == 9 || byte == 10 || byte == 13 }
        while i < bytes.endIndex {
            let byte = bytes[i]
            i += 1
            if whitespace(byte) { continue }
            switch byte {
            case 123, 91:
                guard scopes.count < 32 else { throw invalid }
                scopes.append([])
            case 125, 93:
                guard previous != 44, scopes.popLast() != nil else { throw invalid }
            case 34:
                let start = i - 1
                while i < bytes.endIndex, bytes[i] != 34 {
                    i += bytes[i] == 92 ? 2 : 1
                }
                guard i < bytes.endIndex else { throw invalid }
                i += 1
                let end = i
                while i < bytes.endIndex, whitespace(bytes[i]) { i += 1 }
                if i < bytes.endIndex, bytes[i] == 58 {
                    let key = try JSONDecoder().decode(String.self, from: bytes[start..<end])
                    guard !scopes.isEmpty, scopes[scopes.count - 1].insert(key).inserted else { throw invalid }
                }
            case 0: throw invalid
            default: break
            }
            previous = byte
        }
        guard scopes.isEmpty else { throw invalid }
    }
}

/// Check the opened descriptor itself. A FIFO, oversized file, or a file
/// which grows between the stat and read cannot block or exhaust the GUI.
enum QueueLocalFile {
    static func read(_ url: URL, limit: Int) throws -> Data {
        guard url.isFileURL else { throw CocoaError(.fileReadCorruptFile) }
        let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw DurableFileSystem.posixError(errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw CocoaError(.fileReadCorruptFile) }
        guard info.st_size <= limit else { throw CocoaError(.fileReadTooLarge) }
        var data = Data()
        while let chunk = try handle.read(upToCount: limit + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
        return data
    }
}
