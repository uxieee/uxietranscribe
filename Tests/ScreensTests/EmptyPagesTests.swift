import AppKit
import Contracts
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// What someone sees on their first day: no texts, meetings, files, people or models, and no other app's totals.
/// With `UXIE_PICTURES=<folder>` every page is kept as a picture.
@MainActor @Suite(.timeLimit(.minutes(5))) struct EmptyPagesTests {
    @Test(arguments: [(820.0, 560.0), (1_080.0, 700.0)])
    func everyEmptyPageSaysWhatToDo(width: Double, height: Double) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-empty-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let store = try Store(url: data.appending(path: "data.sqlite"), calendar: { .current })
        let main = MainWindow(
            model: AppModel(), store: store, models: ModelStore(root: data), settings: settings,
            microphones: { [] }, pages: Set(Page.allCases))
        main.window.setContentSize(CGSize(width: width, height: height))
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        func says(_ words: [String], as name: String) async throws {
            try await drawn.read(until: words[0])
            try await drawn.settle()
            for word in words { #expect(drawn.shows(word), "\(name): \(word) in \(drawn.lines.map(\.text))") }
            try drawn.keep("empty-\(name)-\(Int(width))")
        }
        try await says(["Nothing here yet", "start talking", "Last 5 texts", "See stats", "Record meeting"], as: "home")
        #expect(!drawn.shows("Delete all"))
        try drawn.click("See stats")
        try await says(["Your words", "words today", "this week", "typing saved", "0 min"], as: "stats")
        main.show(.meetings)
        try await says(["No meetings yet", "Record one, and its transcript shows here", "Record meeting"], as: "meetings")
        main.show(.files)
        try await says(["Drop a video or audio file here", "Choose a file", "mp4, mov, mp3"], as: "files")
        main.show(.models)
        try await says(["Parakeet Ultra", "Download"], as: "models")
        main.show(.settings)
        try await says(["Shortcut", "Mac's default"], as: "settings")
    }

    @Test func nobodyIsNamedYet() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        let people = SpeakersSettingsTests.People([])
        let model = SpeakersModel(SpeakerActions(people: people, model: { AsyncStream { $0.yield(.absent); $0.finish() } }))
        let drawn = Drawn(
            SettingsPage(
                settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in }),
                speakers: model, section: .speakers
            ).background(Color.page), width: 1_080, height: 620)
        defer { drawn.close() }
        try await drawn.read(until: "Nobody yet")
        try await drawn.settle()
        #expect(drawn.shows("Nobody yet. Name a speaker"), "\(drawn.lines.map(\.text))")
        #expect(!drawn.shows("Forget everyone"))
        try drawn.keep("empty-speakers")
    }

    @Test func theMenuBarWindowOnTheFirstDay() async throws {
        let model = AppModel()
        model.problem = .modelMissing
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let parts = PanelSettingsParts(
            settings: settings, microphones: { [] }, recorder: ShortcutRecorder(onCapturing: { _ in }))
        let drawn = Drawn(
            PanelView(model: model, pages: Set(Page.allCases), settings: parts), width: PanelView.width, height: 290)
        defer { drawn.close() }
        try await drawn.read(until: "start talking")
        try await drawn.settle()
        for word in ["speech model", "Download", "Record meeting", "start talking", "Settings", "Quit"] {
            #expect(drawn.shows(word), "\(word): \(drawn.lines.map(\.text))")
        }
        try drawn.keep("empty-menu-bar")
    }
}
