import Foundation

public struct SavedAppSettings: Codable, Sendable, Equatable {
    public let mode: TaskMode
    public let options: ProcessingOptions

    public init(mode: TaskMode, options: ProcessingOptions) {
        self.mode = mode
        self.options = options
    }
}

public final class AppSettingsStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let key: String
    private let legacyKey: String?

    public init(
        defaults: UserDefaults = .standard,
        key: String = "JiGuangVisionMac.savedSettings.v1",
        legacyKey: String? = "SnowLeopardVisionMac.savedSettings.v1"
    ) {
        self.defaults = defaults
        self.key = key
        self.legacyKey = legacyKey
    }

    public func load() -> SavedAppSettings? {
        if let data = defaults.data(forKey: key) {
            return try? JSONDecoder().decode(SavedAppSettings.self, from: data)
        }
        guard let legacyKey, let data = defaults.data(forKey: legacyKey),
              let settings = try? JSONDecoder().decode(SavedAppSettings.self, from: data) else {
            return nil
        }
        save(settings)
        defaults.removeObject(forKey: legacyKey)
        return settings
    }

    public func save(_ settings: SavedAppSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: key)
    }

    public func reset() {
        defaults.removeObject(forKey: key)
        if let legacyKey { defaults.removeObject(forKey: legacyKey) }
    }
}
