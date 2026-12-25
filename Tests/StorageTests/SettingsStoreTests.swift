import Contracts
import Foundation
import Testing

@testable import Storage

@MainActor @Suite struct SettingsStoreTests {
    func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        // A full path keeps the file in the temporary folder instead of ~/Library/Preferences.
        let folder = try TempFolder()
        let name = folder.url.appending(path: "settings").path(percentEncoded: false)
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try body(defaults)
    }

    @Test func firstUseGivesTheDefaults() throws {
        try withDefaults { #expect(SettingsStore(defaults: $0).value == AppSettings()) }
    }

    @Test func changesAreKept() throws {
        try withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            settings.value.mode = .hold
            settings.value.shortcut = .combo(keyCode: 49, modifiers: 0x40000)
            settings.value.microphoneUID = "usb-1"
            settings.value.model = .v3
            let again = SettingsStore(defaults: defaults)
            #expect(again.value == settings.value)
            #expect(again.value.mode == .hold)
        }
    }

    @Test func unreadableSettingsFallBackToDefaults() throws {
        try withDefaults { defaults in
            SettingsStore(defaults: defaults).value.mode = .hold
            // Break whatever was stored, without knowing its key.
            let stored = defaults.dictionaryRepresentation().filter { $0.value is Data }
            #expect(!stored.isEmpty)
            for key in stored.keys { defaults.set(Data("{broken".utf8), forKey: key) }
            #expect(SettingsStore(defaults: defaults).value == AppSettings())
        }
    }
}
