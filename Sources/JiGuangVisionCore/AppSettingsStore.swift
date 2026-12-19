import Foundation

public struct SavedAppSettings: Codable, Sendable, Equatable {
    public let mode: TaskMode
    public let options: ProcessingOptions

    public init(mode: TaskMode, options: ProcessingOptions) {
        self.mode = mode
        self.options = options
    }
}

package protocol SettingsBackend: Sendable {
    func data(forKey key: String) -> Data?
    func doubles(forKey key: String) -> [String: Double]?
    func set(_ value: Data, forKey key: String)
    func set(_ value: [String: Double], forKey key: String)
    func removeObject(forKey key: String)
}

// UserDefaults is thread-safe. Keep the same property-list types on disk.
struct UserDefaultsBackend: SettingsBackend, @unchecked Sendable {
    let defaults: UserDefaults

    func data(forKey key: String) -> Data? { defaults.data(forKey: key) }
    func doubles(forKey key: String) -> [String: Double]? {
        defaults.dictionary(forKey: key) as? [String: Double]
    }
    func set(_ value: Data, forKey key: String) { defaults.set(value, forKey: key) }
    func set(_ value: [String: Double], forKey key: String) { defaults.set(value, forKey: key) }
    func removeObject(forKey key: String) { defaults.removeObject(forKey: key) }
}

public final class AppSettingsStore: Sendable {
    private let defaults: any SettingsBackend
    private let key: String
    private let legacyKey: String?

    public convenience init(
        defaults: UserDefaults = .standard,
        key: String = "JiGuangVisionMac.savedSettings.v1",
        legacyKey: String? = "SnowLeopardVisionMac.savedSettings.v1"
    ) {
        self.init(backend: UserDefaultsBackend(defaults: defaults), key: key, legacyKey: legacyKey)
    }

    package init(backend: any SettingsBackend, key: String, legacyKey: String?) {
        self.defaults = backend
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
