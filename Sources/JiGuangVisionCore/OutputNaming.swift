import Foundation

/// Output naming and post-commit file preservation settings.
/// The optional template keeps legacy output names byte-for-byte unchanged.
public struct OutputNaming: Codable, Sendable, Equatable, Hashable {
    public var nameTemplate: String?
    public var preserveFolderStructure: Bool
    public var preserveFileDates: Bool
    /// Roots recorded by a folder scan. They are part of a recovery recipe so
    /// a resumed task reconstructs the same relative output paths.
    public var folderRoots: [URL]
    /// Added to whatever name the settings give, to tell a sample apart.
    /// Belongs to one run and is not saved.
    public var suffix = ""

    private enum CodingKeys: String, CodingKey { case nameTemplate, preserveFolderStructure, preserveFileDates, folderRoots }

    public init(
        nameTemplate: String? = nil,
        preserveFolderStructure: Bool = false,
        preserveFileDates: Bool = false,
        folderRoots: [URL] = []
    ) {
        self.nameTemplate = nameTemplate
        self.preserveFolderStructure = preserveFolderStructure
        self.preserveFileDates = preserveFileDates
        self.folderRoots = folderRoots.map { $0.standardizedFileURL }
    }

    /// Reserve space for the distinguishing part even with a long custom template.
    func videoBase(_ base: String, position: VideoRangePosition?) -> String {
        var tail = suffix
        if let position {
            let range = position.range
            let start = VideoRange.marker(range.start).replacingOccurrences(of: ":", with: "-")
            let end = range.end.map { VideoRange.marker($0).replacingOccurrences(of: ":", with: "-") } ?? "片尾"
            tail += String(format: "-区间%02d-", position.index + 1) + start + "至" + end
        }
        if tail.isEmpty { return isTemplateEnabled ? Self.sanitize(base) : base }
        let safeTail = Self.sanitize(tail, maxUTF8Bytes: 96)
        return Self.sanitize(base, maxUTF8Bytes: 240 - safeTail.utf8.count) + safeTail
    }

    public var isTemplateEnabled: Bool {
        guard let nameTemplate else { return false }
        return !nameTemplate.isEmpty
    }

    public func renderedBaseName(
        input: URL,
        mode: TaskMode,
        model: UpscaleModel,
        scale: Int,
        width: Int?,
        height: Int?,
        fps: Double?,
        date: Date? = nil,
        scaleText: String? = nil,
        modelText: String? = nil,
        maxUTF8Bytes: Int = 240
    ) -> String? {
        guard let template = nameTemplate, !template.isEmpty else { return nil }
        let sourceDate = date ?? Date()
        let dateText = Self.dateFormatter.string(from: sourceDate)
        let timeText = Self.timeFormatter.string(from: sourceDate)
        let values: [String: String] = [
            "name": input.deletingPathExtension().lastPathComponent,
            "model": modelText ?? model.rawValue,
            "scale": scaleText ?? String(scale),
            "width": width.map(String.init) ?? "",
            "height": height.map(String.init) ?? "",
            "date": dateText,
            "time": timeText,
            "mode": mode.rawValue,
            "fps": fps.map { Self.fpsText($0) } ?? "",
        ]
        var rendered = ""
        var cursor = template.startIndex
        while cursor < template.endIndex {
            if template[cursor] == "{",
               let close = template[cursor...].firstIndex(of: "}"), close > cursor {
                let keyStart = template.index(after: cursor)
                let key = String(template[keyStart..<close])
                if let replacement = values[key] {
                    rendered += replacement
                    cursor = template.index(after: close)
                    continue
                }
            }
            rendered.append(template[cursor])
            cursor = template.index(after: cursor)
        }
        return Self.sanitize(rendered, maxUTF8Bytes: maxUTF8Bytes)
    }

    public static func sanitize(_ value: String, maxUTF8Bytes: Int = 240) -> String {
        // A filename cannot contain path separators, NUL, or control characters.
        let replaced = value.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == "\\" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7f {
                return "-"
            }
            return Character(String(scalar))
        }
        var result = String(replaced).trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix(".") { result.removeLast() }
        if result.isEmpty { result = "output" }
        if result.hasPrefix(".") { result = "_" + result }
        if result == "." || result == ".." { result = "output" }
        result = truncateUTF8(result, maximumBytes: max(1, maxUTF8Bytes))
        result = result.trimmingCharacters(in: .whitespacesAndNewlines)
        while result.hasSuffix(".") { result.removeLast() }
        if result.isEmpty || result == "." || result == ".." { return "output" }
        return result
    }

    public static func truncateUTF8(_ value: String, maximumBytes: Int) -> String {
        guard value.utf8.count > maximumBytes else { return value }
        var result = ""
        var bytes = 0
        for character in value {
            let count = String(character).utf8.count
            guard bytes + count <= maximumBytes else { break }
            result.append(character)
            bytes += count
        }
        return result.isEmpty ? "output" : result
    }

    /// Returns a safe output directory below `override`, or the default sibling
    /// directory when no custom destination was selected.
    public func outputDirectory(for input: URL, override: URL?) -> URL {
        let base = (override ?? input.deletingLastPathComponent()
            .appendingPathComponent("JiGuang Vision Output", isDirectory: true)).standardizedFileURL
        guard preserveFolderStructure, override != nil, !folderRoots.isEmpty else { return base }
        let canonicalInput = input.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoots = folderRoots.map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        let matches = canonicalRoots.enumerated().compactMap { index, root -> (Int, URL, [String])? in
            let inputComponents = canonicalInput.pathComponents
            let rootComponents = root.pathComponents
            guard inputComponents.count > rootComponents.count,
                  inputComponents.prefix(rootComponents.count).elementsEqual(rootComponents) else { return nil }
            return (index, root, Array(inputComponents.dropFirst(rootComponents.count)))
        }
        guard let match = matches.sorted(by: { $0.2.count < $1.2.count }).first else { return base }
        var relative = Array(match.2.dropLast())
        // Always below the scanned folder's own name, so the layout does not
        // depend on how many folders are still in the queue after a resume.
        relative.insert(Self.rootDisplayNames(for: folderRoots)[match.0], at: 0)
        guard relative.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else { return base }
        let candidate = relative.reduce(base) { $0.appendingPathComponent($1, isDirectory: true) }.standardizedFileURL
        let canonicalBase = base.resolvingSymlinksInPath()
        let canonicalCandidate = candidate.resolvingSymlinksInPath()
        guard Self.isDescendant(canonicalCandidate, of: canonicalBase) else { return base }
        return candidate
    }

    public static func fileDate(for input: URL) -> Date? {
        let values = try? input.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return values?.contentModificationDate ?? values?.creationDate
    }

    public static func fpsText(_ fps: Double) -> String {
        guard fps.isFinite else { return "" }
        var text = String(format: "%.3f", fps)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "HH-mm-ss"
        return formatter
    }()

    private static func rootDisplayNames(for roots: [URL]) -> [String] {
        var used = Set<String>()
        return roots.map { root in
            let base = sanitize(root.lastPathComponent.isEmpty ? "root" : root.lastPathComponent, maxUTF8Bytes: 180)
            var name = base
            var suffix = 2
            // Most Mac volumes ignore case, so "Photos" and "photos" collide.
            while !used.insert(name.lowercased()).inserted {
                name = "\(base)-\(suffix)"
                suffix += 1
            }
            return name
        }
    }

    private static func isDescendant(_ candidate: URL, of root: URL) -> Bool {
        let a = candidate.standardizedFileURL.pathComponents
        let b = root.standardizedFileURL.pathComponents
        return a.count >= b.count && a.prefix(b.count).elementsEqual(b)
    }
}

extension MediaProcessor {
    func outputDirectory(for input: URL, options: ProcessingOptions) -> URL {
        options.outputNaming.outputDirectory(for: input, override: options.outputDirectory)
    }

    func outputBaseName(
        for input: URL,
        mode: TaskMode,
        options: ProcessingOptions,
        width: Int? = nil,
        height: Int? = nil,
        fps: Double? = nil,
        date: Date? = nil,
        interpolationSuffix: String? = nil
    ) -> String {
        let interpolationSuffix = interpolationSuffix ?? options.interpolationOutputSuffix
        let modelText = mode == .imageUpscale && options.imageEngine == .generative
            ? "VOSR"
            : (mode == .videoInterpolate
                ? (options.interpolationSettings.engine == .system ? "System" : "RIFE")
                : options.currentModel.name)
        let scaleText: String
        if options.usesGenerativeImageEngine(for: mode) {
            scaleText = "4"
        } else if mode == .imageUpscale, options.imageOutputSizing != .scale {
            scaleText = options.imageOutputSizing.fileSuffix(scale: options.scale)
        } else {
            scaleText = String(mode.performsUpscale ? options.scale : 1)
        }
        // The inspector passes the entire selection. Each real pass carries
        // only its own range, with its ordinal supplied by the range runner.
        if !mode.expectsImages {
            let ranges = options.videoRanges(for: input)
            if let first = ranges.first, ranges.count > 1 {
                var single = options
                single.setVideoRange(first, for: input)
                let base = outputBaseName(for: input, mode: mode, options: single, width: width, height: height,
                                          fps: fps, date: date, interpolationSuffix: interpolationSuffix)
                return options.outputNaming.videoBase(base, position: .init(range: first, index: 0, count: ranges.count))
            }
        }
        let cropSuffix = mode == .imageUpscale ? options.photoAdjustments.crop.fileSuffix : ""
        func croppedName(_ name: String) -> String {
            guard !cropSuffix.isEmpty else { return name }
            return OutputNaming.sanitize(name, maxUTF8Bytes: 240 - cropSuffix.utf8.count) + cropSuffix
        }
        if let custom = options.outputNaming.renderedBaseName(
            input: input, mode: mode, model: options.model, scale: options.scale,
            width: width, height: height, fps: fps, date: date ?? Date(), scaleText: scaleText, modelText: modelText
        ) { return croppedName(custom) }
        switch mode {
        case .imageUpscale where options.usesGenerativeImageEngine(for: mode): return "\(input.deletingPathExtension().lastPathComponent)-GenAI-4x"
        case .imageUpscale:
            let suffix = "-\(options.requiresPhotoFidelityProcessing(for: input) ? "Natural" : "AI")-\(options.imageOutputSizing.fileSuffix(scale: options.scale))"
            let name = input.deletingPathExtension().lastPathComponent
            guard !cropSuffix.isEmpty else { return name + suffix }
            return OutputNaming.sanitize(name, maxUTF8Bytes: 240 - suffix.utf8.count - cropSuffix.utf8.count) + suffix + cropSuffix
        case .videoUpscale: return "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x"
        case .videoInterpolate: return "\(input.deletingPathExtension().lastPathComponent)-\(interpolationSuffix)"
        case .videoEnhance: return "\(input.deletingPathExtension().lastPathComponent)-AI-\(options.scale)x-\(interpolationSuffix)"
        }
    }

    func applyPreservedFileDates(output: URL, input: URL, options: ProcessingOptions, progress: ProgressHandler? = nil) {
        guard options.outputNaming.preserveFileDates else { return }
        guard let values = try? input.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]) else { return }
        var outputValues = URLResourceValues()
        outputValues.creationDate = values.creationDate
        outputValues.contentModificationDate = values.contentModificationDate
        do {
            var destination = output
            try destination.setResourceValues(outputValues)
        } catch {
            progress?(ProgressUpdate(fraction: 1, stage: "文件日期", detail: "无法写入原文件日期：\(error.localizedDescription)", kind: .log, input: input))
        }
    }
}
