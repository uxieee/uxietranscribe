import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// A newer version is said in one quiet line with Download, in the menu bar window and in Settings under App.
/// With `UXIE_PICTURES=<folder>` both are kept as pictures.
@MainActor @Suite(.timeLimit(.minutes(5))) struct UpdateLineTests {
    /// The app with that newer version, and how often its page was opened.
    private func app(_ version: String?) -> (AppModel, () -> Int) {
        let model = MadeUp.model()
        model.newVersion = version
        var opened = 0
        model.openNewVersion = { opened += 1 }
        return (model, { opened })
    }

    private func settingsPage(_ model: AppModel, _ settings: SettingsStore) -> SettingsPage {
        SettingsPage(
            settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in }), app: model,
            section: .app)
    }

    @Test func theMenuBarWindowSaysItAndDownloadOpensThePage() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (model, opened) = app("1.2")
        // As the app shows it, with its own Settings behind the link.
        let parts = PanelSettingsParts(
            settings: settings, microphones: { [] }, recorder: ShortcutRecorder(onCapturing: { _ in }))
        let drawn = Drawn(
            PanelView(model: model, pages: Set(Page.allCases), settings: parts), width: PanelView.width, height: 420)
        defer { drawn.close() }
        try await drawn.read(until: "is available")
        try await drawn.settle()
        for words in ["Version 1.2 is available", "Open window", "Settings", "Quit"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        try drawn.keep("update-menu-bar")
        #expect(opened() == 0)
        try drawn.click("Download")
        await eventually { opened() == 1 }
        #expect(opened() == 1)
    }

    @Test(arguments: [820.0, 1_080.0])
    func settingsSaysItUnderAppAndDownloadOpensThePage(width: Double) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (model, opened) = app("1.2")
        let drawn = Drawn(settingsPage(model, settings).background(Color.page), width: width, height: 560)
        defer { drawn.close() }
        try await drawn.read(until: "is available")
        try await drawn.settle()
        for words in ["Version 1.2 is available", "Download", "Check for updates", "Open at login"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        #expect(drawn.shows("Nothing about you is sent"), "\(drawn.lines.map(\.text))")
        try drawn.keep("update-settings-\(Int(width))")
        try drawn.click("Download")
        await eventually { opened() == 1 }
        #expect(opened() == 1)
    }

    @Test func withoutANewerVersionNeitherSaysAnything() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (model, _) = app(nil)
        #expect(!PanelView(model: model).sections.contains(.update))
        model.newVersion = "1.2"
        #expect(PanelView(model: model).sections.suffix(2) == [.update, .links])
        model.newVersion = nil
        let page = Drawn(settingsPage(model, settings), width: 900, height: 560)
        defer { page.close() }
        try await page.read(until: "Check for updates")
        #expect(!page.shows("is available") && !page.shows("Download"), "\(page.lines.map(\.text))")
    }

    /// The menu bar window's own Settings has the switch too.
    @Test func theMenuBarWindowsSettingsHaveTheSwitch() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let drawn = Drawn(
            PanelSettings(
                parts: PanelSettingsParts(
                    settings: settings, microphones: { [] }, recorder: ShortcutRecorder(onCapturing: { _ in })),
                back: {}, clipboardBlocked: false
            )
            .padding(12).background(Color.page).font(.system(size: 14)),
            width: PanelView.width, height: 480)
        defer { drawn.close() }
        try await drawn.read(until: "Check for updates")
        #expect(drawn.shows("Check for updates"), "\(drawn.lines.map(\.text))")
        #expect(settings.value.checkForUpdates)
    }
}
