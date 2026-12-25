import AppKit
import Contracts
import SwiftUI
import Speech
import Foundation
import Storage
import Synchronization
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct SpeakersSettingsTests {
    final class People: PeopleStore {
        let kept: Mutex<[Person]>
        init(_ names: [String]) { kept = Mutex(names.map { Person(id: UUID(), name: $0, prints: []) }) }
        var names: [String] { kept.withLock { $0.map(\.name) } }
        func people() throws -> [Person] { kept.withLock { $0 } }
        func save(_ p: Person) throws {
            kept.withLock { all in
                if let i = all.firstIndex(where: { $0.id == p.id }) { all[i] = p } else { all.append(p) }
            }
        }
        func forget(_ id: UUID) throws { kept.withLock { $0.removeAll { $0.id == id } } }
        func forgetAll() throws { kept.withLock { $0.removeAll() } }
    }

    @Test func forgetEveryoneAsksFirst() throws {
        let people = People(["Anna", "Ben"])
        let model = SpeakersModel(SpeakerActions(people: people))
        model.load()
        #expect(model.people.map(\.name) == ["Anna", "Ben"])
        model.asking = .everyone
        #expect(people.names == ["Anna", "Ben"])
        model.asking = nil
        #expect(people.names == ["Anna", "Ben"])
        model.asking = .everyone
        model.forget()
        #expect(people.names.isEmpty)
        #expect(model.people.isEmpty)
        #expect(model.asking == nil)
    }

    /// A list that can't be read is set aside by the store, with its voices. It must still be possible to remove.
    @Test func anUnreadableListCanStillBeForgotten() throws {
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-aside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let folder = data.appending(path: "People")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("made-up broken list".utf8).write(to: folder.appending(path: "people.json"))
        let model = SpeakersModel(SpeakerActions(people: PeopleFile(data: data, library: nil)))
        model.load()
        #expect(model.people.isEmpty)
        #expect(model.hasSetAside)
        #expect(model.offersForgetEveryone)
        // Also the next time, when there is no list file left to fail on.
        model.load()
        #expect(model.offersForgetEveryone)
        // Only now does forgetting one say that the whole unreadable list goes.
        let anna = SpeakersModel.Asking.one(Person(id: UUID(), name: "Anna", prints: []))
        #expect(anna.detail(withSetAside: model.hasSetAside).contains("other people's voices"))
        #expect(!anna.detail(withSetAside: false).contains("list"))
        model.asking = .everyone
        model.forget()
        #expect(!model.hasSetAside)
        #expect(!model.offersForgetEveryone)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func forgettingOneLeavesTheOthers() throws {
        let people = People(["Anna", "Ben"])
        let model = SpeakersModel(SpeakerActions(people: people))
        model.load()
        model.asking = .one(model.people[0])
        model.forget()
        #expect(people.names == ["Ben"])
    }

    @Test func aPersonCanBeRenamed() throws {
        let people = People(["Anna"])
        let model = SpeakersModel(SpeakerActions(people: people))
        model.load()
        model.startRenaming(model.people[0])
        model.newName = "  "
        model.rename()
        #expect(people.names == ["Anna"])
        model.startRenaming(model.people[0])
        model.newName = " Anne "
        model.rename()
        #expect(people.names == ["Anne"])
        #expect(model.renaming == nil)
    }

    @Test func turningSpeakersOnFetchesTheModelOnce() {
        var downloads = 0
        let model = SpeakersModel(SpeakerActions(download: { downloads += 1 }))
        model.status = .absent
        model.turned(on: true)
        #expect(downloads == 1)
        model.status = .ready
        model.turned(on: true)
        model.turned(on: false)
        #expect(downloads == 1)
    }

    /// The section as it is drawn, with that model and those voices.
    private func section(_ status: ModelStatus, remembering: Bool, people: [String]) async throws -> (Drawn, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        settings.value.findSpeakers = true
        settings.value.rememberVoices = remembering
        let model = SpeakersModel(SpeakerActions(people: People(people), model: { AsyncStream { $0.yield(status); $0.finish() } }))
        let view = SettingsPage(
            settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in }),
            speakers: model, section: .speakers)
        let drawn = Drawn(view, width: 880, height: 620)
        try await drawn.read(until: "Remember voices")
        try await drawn.settle()
        return (drawn, {
            drawn.close()
            clean()
        })
    }

    @Test func theDownloadNoteGoesOnceTheModelIsThere() async throws {
        let (absent, done) = try await section(.absent, remembering: true, people: [])
        defer { done() }
        #expect(absent.shows("22 MB"), "\(absent.lines.map(\.text))")
        let (ready, doneToo) = try await section(.ready, remembering: true, people: [])
        defer { doneToo() }
        #expect(ready.shows("In meetings and files"), "\(ready.lines.map(\.text))")
        #expect(!ready.shows("22 MB"))
    }

    @Test func keptPeopleAreSaidToWaitWhileVoicesAreNotRemembered() async throws {
        for (remembering, people, says) in [(false, ["Anna"], true), (true, ["Anna"], false), (false, [], false)] {
            let (drawn, done) = try await section(.ready, remembering: remembering, people: people)
            defer { done() }
            #expect(drawn.shows("aren't recognised") == says, "\(remembering) \(people): \(drawn.lines.map(\.text))")
        }
    }

    /// The window's Speakers section, and the question over the whole window.
    @Test(.keyWindow) func theSectionShowsThePeopleAndAsksBeforeForgetting() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let people = People(["Anna"])
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases),
            speakers: SpeakerActions(people: people))
        main.place.page = .settings
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        try await drawn.read(until: "Speakers")
        try drawn.click("Speakers")
        try await drawn.read(untilGone: "Remove filler words")
        try await drawn.settle()
        for words in ["Tell speakers apart", "Remember voices", "Anna", "Forget everyone"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        // Nothing stands under the people.
        #expect(!drawn.shows("personal"), "\(drawn.lines.map(\.text))")
        try drawn.click("Forget everyone")
        try await drawn.read(until: "Forget everyone?")
        try await drawn.settle()
        try drawn.click("Cancel")
        try await drawn.read(untilGone: "Forget everyone?")
        #expect(people.names == ["Anna"])
    }

    @Test func noSpeakersLooksAsBefore() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases))
        main.place.page = .settings
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        try await drawn.read(until: "Dictation")
        #expect(!drawn.shows("Speakers"))
    }
}

/// `UXIE_PICTURES=<folder>`. Made-up people only.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), .serialized)
struct SpeakersPictureTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_PICTURES"] ?? "/")

    @Test func drawSpeakersSettings() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        for (name, people, status) in [
            ("speakers", ["Anna", "Ben"], ModelStatus.ready),
            ("speakers-empty", [], .downloading(0.38)),
            ("speakers-failed", ["Anna"], .failed("Download failed. Check your connection.")),
            ("speakers-off", ["Anna", "Ben"], .ready),
        ] {
            settings.value.rememberVoices = name != "speakers-off"
            let model = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(people)))
            model.load()
            model.status = status
            let view = SettingsPage(
                settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in }),
                speakers: model, section: .speakers
            ).background(Sky())
            let drawn = Drawn(view, width: 880, height: 620)
            defer { drawn.close() }
            try await Task.sleep(for: .milliseconds(700))
            let content = try #require(drawn.window.contentView)
            content.layoutSubtreeIfNeeded()
            let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: image)
            try #require(image.representation(using: .png, properties: [:])).write(to: folder.appending(path: "\(name).png"))
        }
        let anna = Person(id: UUID(), name: "Anna", prints: [])
        for (name, asking) in [("forget-one", SpeakersModel.Asking.one(anna)), ("forget-everyone", .everyone)] {
            let question = Question(title: asking.title, detail: asking.detail(withSetAside: false), answer: asking.answer, yes: {}, no: {})
                .font(.system(size: 14))
                .background(Sky())
            let drawn = Drawn(question, width: 520, height: 320)
            defer { drawn.close() }
            try await Task.sleep(for: .milliseconds(500))
            let content = try #require(drawn.window.contentView)
            content.layoutSubtreeIfNeeded()
            let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: image)
            try #require(image.representation(using: .png, properties: [:])).write(to: folder.appending(path: "\(name).png"))
        }
    }
}
