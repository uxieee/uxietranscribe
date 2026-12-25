import Contracts
import Foundation
import Observation

/// Settings, saved on every change. Missing or unreadable ones become the defaults.
@MainActor @Observable public final class SettingsStore {
    private static let key = "settings"
    @ObservationIgnored private let defaults: UserDefaults

    public var value: AppSettings {
        didSet {
            if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: Self.key) }
        }
    }

    public init(defaults: UserDefaults) {
        self.defaults = defaults
        value =
            defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
            ?? AppSettings()
    }
}
