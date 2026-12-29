import Foundation

/// A lock is a value snapshot. Updating or deleting the named preset afterwards
/// cannot change a queued or interrupted job.
public struct QueuePresetLocks: Codable, Equatable, Sendable {
    private var byPath: [String: ProcessingPreset] = [:]

    public init() {}
    public var isEmpty: Bool { byPath.isEmpty }

    public subscript(_ input: URL) -> ProcessingPreset? {
        byPath.isEmpty ? nil : byPath[input.standardizedFileURL.path]
    }

    public mutating func assign(_ preset: ProcessingPreset?, to inputs: [URL]) {
        let snapshot = preset.map {
            ProcessingPreset(id: $0.id, name: $0.name, mode: $0.mode, options: $0.options,
                             schemaVersion: $0.schemaVersion)
        }
        for input in inputs { byPath[input.standardizedFileURL.path] = snapshot }
    }

    public func keeping(_ inputs: [URL]) -> Self {
        guard !isEmpty else { return self }
        var result = Self()
        for input in inputs {
            let path = input.standardizedFileURL.path
            result.byPath[path] = byPath[path]
        }
        return result
    }

    public func recipe(for input: URL, mode: TaskMode, options: ProcessingOptions) -> QueueRecipe {
        let preset = self[input]
        return QueueRecipe(mode: preset?.mode ?? mode, options: preset?.applying(to: options) ?? options)
    }

    /// Validate only the recipes actually used, including file-specific ranges
    /// and protection boxes. Equal recipes need just one environment check.
    public func recipes(for inputs: [URL], mode: TaskMode, options: ProcessingOptions) throws -> [QueueRecipe] {
        guard !inputs.isEmpty else { return [] }
        var groups: [(recipe: QueueRecipe, inputs: [URL])] = []
        if isEmpty {
            groups.append((QueueRecipe(mode: mode, options: options), inputs))
        } else {
            for input in inputs {
                let item = recipe(for: input, mode: mode, options: options)
                guard item.mode.expectsImages == mode.expectsImages else {
                    throw ProcessorError.invalidOptions("预设与素材类型不符，请重新选择预设")
                }
                if let preset = self[input], preset.schemaVersion != ProcessingPreset.currentSchemaVersion {
                    throw ProcessorError.invalidOptions("无法识别锁定预设的版本，请重新选择预设")
                }
                if let index = groups.firstIndex(where: { $0.recipe == item }) {
                    groups[index].inputs.append(input)
                    continue
                }
                if let preset = self[input], let issue = preset.validationIssue {
                    throw ProcessorError.invalidOptions("预设“\(preset.name)”无效，\(issue)")
                }
                groups.append((item, [input]))
            }
        }
        return try groups.map { group in
            try group.recipe.validate(inputs: group.inputs)
            return group.recipe
        }
    }
}

public struct QueueRecipe: Equatable, Sendable {
    public let mode: TaskMode
    public let options: ProcessingOptions

    func validate(inputs: [URL]) throws {
        if let issue = options.scopedToQueueInputs(inputs).validationIssue(for: mode, inputs: inputs) {
            let prefix = inputs.first.map { "《\($0.lastPathComponent)》" } ?? ""
            throw ProcessorError.invalidOptions(prefix + issue)
        }
    }

    /// Limit lookahead to a scheduler wave. Identity and name are irrelevant
    /// to batching, while every actual processing option participates.
    package func prefix(of waiting: [URL], limit: Int, locks: QueuePresetLocks,
                mode: TaskMode, options: ProcessingOptions) -> [URL] {
        let candidates = waiting.prefix(limit)
        guard !locks.isEmpty else { return Array(candidates) }
        return Array(candidates.prefix { locks.recipe(for: $0, mode: mode, options: options) == self })
    }
}

public extension ProcessingOptions {
    func scopedToQueueInputs(_ inputs: [URL]) -> Self {
        var copy = processingOptions(for: inputs)
        if !copy.imageProtectionSelections.isEmpty {
            let files = Set(inputs.map(\.standardizedFileURL))
            copy.imageProtectionSelections.removeAll { !files.contains($0.input.standardizedFileURL) }
        }
        return copy
    }
}
