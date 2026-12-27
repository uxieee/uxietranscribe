import AppKit
import Contracts
import Foundation
import Speech
import Storage
import Synchronization
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct PagesTests {
    // MARK: History

    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        return calendar
    }()

    static func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    /// The narrowest window.
    @Test func homeFitsTheNarrowestWindow() async throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        settings.value.mode = .hold
        settings.value.shortcut = .modifier(keyCode: 61)
        let model = MadeUp.model()
        // Far more than anyone says, so the totals row has to make room.
        model.stats = MadeUp.stats(
            [1, 1, 1, 1, 1, 1, 1], [999_999, 999_999, 999_999, 999_999, 999_999, 999_999, 999_999],
            total: 999_999_999, seconds: 99_999_999)
        let width: CGFloat = 820
        let page = HomePage(
            model: model, history: HistoryModel(store: nil, app: model), settings: settings, store: nil,
            pages: Set(Page.allCases))
        let taken = NSHostingController(rootView: page).sizeThatFits(in: CGSize(width: width, height: 2_000))
        #expect(taken.width <= width)
        let drawn = Drawn(page, width: width, height: 800)
        defer { drawn.close() }
        try await drawn.read()
        #expect(drawn.shows("right Option"), "\(drawn.lines.map(\.text))")
        try drawn.click("See stats")
        try await drawn.read(until: "typing saved")
        // Home's two views fade into each other: the words above can show while the texts are still drawn over them.
        try await drawn.settle()
        for words in ["in total", "this week", "words per minute", "spoken", "typing saved", "Back to texts"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
    }

    @Test func theTopBarSaysWhatReallyFailed() {
        for sentence in ["This model didn't load. Download it again.", "Download failed. Try again."] {
            #expect(TopBar.model("Parakeet Ultra", .failed(sentence)) == sentence)
        }
    }

    static func text(_ body: String, at date: Date = Date()) -> Dictation {
        Dictation(id: UUID(), createdAt: date, seconds: 2, words: 2, text: body)
    }

    /// The day stands where the time would, for a text that isn't from today.
    @Test func theDayStandsInPlaceOfTheTime() {
        let now = Self.date(22, 21)
        func stamp(_ day: Int, _ hour: Int) -> String {
            HistoryStamp.text(
                Self.date(day, hour), now: now, calendar: Self.calendar, locale: Locale(identifier: "en_US"))
        }
        #expect(stamp(22, 0).contains("12:00"))
        #expect(stamp(21, 23) == "Yesterday")
        #expect(stamp(20, 9) == "Dec 20")
    }

    /// Deletes like the real store. `blocked` throws after the text has gone; `broken` throws before.
    final class FakeStore: HistoryStore {
        enum Trouble { case none, blocked, broken }
        struct Failure: Error {}
        let items: Mutex<[Dictation]>
        let trouble: Trouble
        let readsFail = Mutex(false)

        init(_ items: [Dictation], _ trouble: Trouble) {
            self.items = Mutex(items)
            self.trouble = trouble
        }

        func save(_ d: Dictation) throws { items.withLock { $0.insert(d, at: 0) } }
        func recent(_ limit: Int) throws -> [Dictation] {
            if readsFail.withLock({ $0 }) { throw Failure() }
            return items.withLock { Array($0.prefix(limit)) }
        }
        func delete(_ id: UUID) throws { try remove { $0.id == id } }
        func deleteAllText() throws { try remove { _ in true } }

        private func remove(_ matches: (Dictation) -> Bool) throws {
            if trouble == .broken { throw Failure() }
            items.withLock { $0.removeAll(where: matches) }
            if trouble == .blocked { throw Failure() }
        }
    }

    @Test func deletingReloadsHistoryAndThePanel() {
        let (one, two) = (Self.text("one"), Self.text("two"))
        let model = AppModel()
        let history = HistoryModel(store: FakeStore([one, two], .none), app: model)
        history.load()
        #expect(history.items.map(\.text) == ["one", "two"])
        history.delete(one)
        #expect(history.items.map(\.text) == ["two"])
        #expect(model.recent.map(\.text) == ["two"])
        #expect(history.message == nil)
    }

    @Test func historyReloadsEvenWhenADeletionThrows() {
        let (one, two) = (Self.text("one"), Self.text("two"))
        let model = AppModel()
        let history = HistoryModel(store: FakeStore([one, two], .blocked), app: model)
        history.load()
        history.delete(one)
        #expect(history.items.map(\.text) == ["two"])
        #expect(model.recent.map(\.text) == ["two"])
        #expect(history.message == HistoryModel.notErasedYet)
        history.deleteAll()
        #expect(history.items.isEmpty)
        #expect(model.recent.isEmpty)
        #expect(history.message == HistoryModel.notErasedYet)
    }

    @Test func aDeletionThatDidNothingSaysSo() {
        let one = Self.text("one")
        let history = HistoryModel(store: FakeStore([one], .broken), app: AppModel())
        history.load()
        history.delete(one)
        #expect(history.items.map(\.text) == ["one"])
        #expect(history.message == HistoryModel.notDeleted)
    }

    @Test func aMessageIsGoneOnceHistoryWorksAgainOrIsReopened() {
        let one = Self.text("one")
        let flaky = FakeStore([one], .blocked)
        let history = HistoryModel(store: flaky, app: AppModel())
        flaky.readsFail.withLock { $0 = true }
        history.load()
        #expect(history.message == HistoryModel.cannotOpen)
        flaky.readsFail.withLock { $0 = false }
        history.load()
        #expect(history.items.count == 1)
        #expect(history.message == nil)

        history.delete(one)
        history.load()  // The list changed, so the open page loads again.
        #expect(history.message == HistoryModel.notErasedYet)
        history.open()
        #expect(history.message == nil)
    }

    @Test func withoutADatabaseHistorySaysSo() {
        let history = HistoryModel(store: nil, app: AppModel())
        history.load()
        #expect(history.items.isEmpty)
        #expect(history.message == HistoryModel.cannotOpen)
    }

    @Test func whatIsKeptIsSaid() {
        #expect(HomePage.kept == "Older texts are removed. Dictation audio is never saved.")
    }

    // MARK: Home

    @Test func onlyAvailablePagesShow() async throws {
        let now: Set<Page> = [.home, .models, .settings]
        #expect(TopBar.items(now) == [.home])
        #expect(PanelView(model: AppModel()).actions.isEmpty)
        #expect(TopBar.items(Set(Page.allCases)) == [.home, .meetings, .files])

        // And what is drawn.
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let model = MadeUp.model()
        for (pages, expected) in [(now, false), (Set(Page.allCases), true)] {
            let home = Drawn(
                HomePage(model: model, history: HistoryModel(store: nil, app: model), settings: settings, store: nil, pages: pages),
                width: 800, height: 700)
            let panel = Drawn(PanelView(model: model, pages: pages), width: PanelView.width, height: 560)
            let side = Drawn(
                TopBar(place: Place(), pages: pages, models: ModelsModel(store: nil, settings: settings), settings: settings),
                width: 900, height: TopBar.height)
            defer { [home, panel, side].forEach { $0.close() } }
            for drawn in [home, panel, side] { try await drawn.read() }
            #expect(side.shows("Parakeet Ultra"))
            #expect(side.shows("Meetings") == expected)
            #expect(side.shows("Files") == expected)
            for drawn in [home, panel] {
                #expect(drawn.shows("Record meeting") == expected)
                #expect(drawn.shows("Transcribe a file") == expected)
            }
        }
    }

    @Test func theDictateBoxFollowsSettings() {
        var settings = AppSettings()
        settings.mode = .toggle
        #expect(HomePage.dictateText(settings) == "Press fn and talk")
        settings.mode = .hold
        settings.shortcut = .modifier(keyCode: 61)
        #expect(HomePage.dictateText(settings) == "Hold right Option and talk")
    }

    @Test func homeShowsFiveTextsAndThePanelThree() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-five-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(url: folder.appending(path: "data.sqlite"), calendar: { .current })
        let words = ["apple", "banana", "cherry", "damson", "elder", "fig", "grape"]
        for (n, word) in words.enumerated() {
            try store.save(Self.text("Marker \(word)", at: Date(timeIntervalSinceNow: Double(n - 10) * 60)))
        }
        let model = AppModel()
        let history = HistoryModel(store: store, app: model)
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let home = Drawn(HomePage(model: model, history: history, settings: settings, store: store), width: 800, height: 800)
        defer { home.close() }
        try await home.read()
        for word in words.suffix(5) { #expect(home.shows("Marker \(word)"), "\(word)") }
        for word in words.prefix(2) { #expect(!home.shows("Marker \(word)"), "\(word)") }

        let panel = Drawn(PanelView(model: model), width: PanelView.width, height: 560)
        defer { panel.close() }
        try await panel.read()
        for word in words.suffix(3) { #expect(panel.shows("Marker \(word)"), "\(word)") }
        for word in words.prefix(4) { #expect(!panel.shows("Marker \(word)"), "\(word)") }
    }

    @Test func aTextOpensInFull() async throws {
        let long = Self.text(String(repeating: "A made-up sentence that goes on. ", count: 30))
        let model = AppModel()
        let history = HistoryModel(store: FakeStore([long], .none), app: model)
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let drawn = Drawn(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 900, height: 700)
        defer { drawn.close() }
        func lines() async throws -> Int {
            try await Task.sleep(for: .milliseconds(400))
            try await drawn.read()
            return drawn.lines.filter { $0.text.contains("sentence") }.count
        }
        #expect(try await lines() == 1)
        history.toggle(long.id)
        #expect(history.expanded == long.id)
        // One line becomes many.
        #expect(try await lines() >= 4)
        history.toggle(long.id)
        #expect(try await lines() == 1)
        history.toggle(long.id)
        history.open()
        #expect(history.expanded == nil)
    }

    /// The real button: nothing may go before the question is answered.
    @Test func deleteAllAsksFirst() async throws {
        let store = FakeStore([Self.text("one"), Self.text("two")], .none)
        let model = AppModel()
        let history = HistoryModel(store: store, app: model)
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let home = Drawn(HomePage(model: model, history: history, settings: settings, store: nil), width: 800, height: 700)
        defer {
            home.window.attachedSheet.map { home.window.endSheet($0) }
            home.close()
        }
        try await home.read()
        try home.click("Delete all")
        await eventually { history.asksToDeleteAll || history.items.isEmpty }
        try await Task.sleep(for: .milliseconds(200))
        #expect(history.asksToDeleteAll)
        #expect(try store.recent(5).count == 2)
    }

    /// Right-clicking the words of an open text offers Delete, not only the text's own menu.
    @Test func deleteIsOfferedOnTheWordsOfAnOpenText() async throws {
        let long = Self.text(String(repeating: "A made-up sentence that goes on. ", count: 8))
        let store = FakeStore([long], .none)
        let model = AppModel()
        let history = HistoryModel(store: store, app: model)
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let home = Drawn(HomePage(model: model, history: history, settings: settings, store: nil), width: 800, height: 700)
        defer { home.close() }
        try await home.read()
        history.toggle(long.id)
        try await home.read()
        let text = try #require(home.find(NSTextView.self).first)
        #expect(text.string == long.text)
        #expect(text.isSelectable)
        #expect(!text.isEditable)
        let click = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: text.convert(CGPoint(x: 20, y: 8), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: home.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
        // The words take the click, so theirs is the menu that opens.
        #expect(home.window.contentView?.hitTest(click.locationInWindow) === text)
        let menu = try #require(text.menu(for: click))
        #expect(menu.items.map(\.title) == ["Copy", "Delete"])
        menu.performActionForItem(at: 1)
        #expect(try store.recent(5).isEmpty)
        #expect(history.items.isEmpty)
    }

    // MARK: Settings

    /// Every setting is on its part of the page: its name is drawn, its choices too, and a switch works.
    @Test func noSettingIsLost() async throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let parts: [(SettingsSection, [String], [Int: WritableKeyPath<AppSettings, Bool>])] = [
            (
                .dictation,
                ["Shortcut", "Change", "Recording mode", "Hold to talk", "Toggle", "Microphone", "Mac's default"],
                [3: \.cleanText, 4: \.restoreClipboard]
            ),
            (.pill, ["Show", "While recording", "Always", "Position", "Top", "Bottom"], [:]),
            (.app, [], [7: \.openAtLogin, 8: \.checkForUpdates]),
        ]
        for (section, words, switches) in parts {
            let page = Drawn(
                SettingsPage(
                    settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in }),
                    section: section),
                width: 900, height: 700)
            defer { page.close() }
            try await page.read()
            for word in words { #expect(page.shows(word), "\(word): \(page.lines.map(\.text))") }
            for (index, key) in switches {
                let title = try #require(page.lines.first { $0.text.contains(SettingsPage.titles[index]) })
                let before = settings.value[keyPath: key]
                // The switch ends 44 short of the page's edge and is 42 wide; its row's middle is just under the name.
                try page.click(at: CGPoint(x: 900 - 14 - 30 - 21, y: title.at.y - 9))
                await eventually { settings.value[keyPath: key] != before }
                #expect(settings.value[keyPath: key] != before, "\(SettingsPage.titles[index])")
            }
        }
    }

    // MARK: Contrast

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func textIsReadable(appearance: NSAppearance.Name) throws {
        func luminance(_ color: Color) throws -> Double {
            var found: NSColor?
            try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                found = NSColor(color).usingColorSpace(.sRGB)
            }
            let c = try #require(found)
            func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
        }
        let surfaces: [(String, Color)] = [("page", .page), ("side", .side), ("fill", .softFill), ("voiceFill", .voiceFill)]
        // The words that lie on the sky and on the bar, and those that say something failed.
        let sky: [(String, Color)] = [("sky", .sky), ("sky2", .sky2), ("skyEnd", .skyEnd), ("bar", .bar)]
        var pairs: [(String, Color, Color)] = [("onVoice on voice", .onVoice, .voice), ("voice on page", .voice, .page), ("voice on voiceFill", .voice, .voiceFill), ("white on a chosen segment", .white, .chosen), ("onVoice on the green button under the pointer", .onVoice, .voiceActive), ("white on stop", .white, .stop), ("white on stop under the pointer", .white, .stopActive)]
        for (name, surface) in surfaces {
            pairs.append(("ink on \(name)", .ink, surface))
            pairs.append(("sub on \(name)", .sub, surface))
        }
        for (name, surface) in sky {
            pairs.append(("onSky on \(name)", .onSky, surface))
            pairs.append(("ink on \(name)", .ink, surface))
        }
        pairs.append(("error on page", .error, .page))
        for (name, text, surface) in pairs {
            let (a, b) = (try luminance(text), try luminance(surface))
            let ratio = (max(a, b) + 0.05) / (min(a, b) + 0.05)
            #expect(ratio >= 4.5, "\(name): \(ratio)")
        }
    }

    // MARK: Shortcut

    nonisolated static let control: UInt64 = 0x40000
    nonisolated static let option: UInt64 = 0x80000
    nonisolated static let command: UInt64 = 0x100000
    nonisolated static let shift: UInt64 = 0x20000
    nonisolated static let fn: UInt64 = 0x800000

    @Test(arguments: [
        (UInt16(63), fn), (61, option), (58, option), (59, control), (62, control), (55, command), (54, command),
        (56, shift), (60, shift),
    ] as [(UInt16, UInt64)])
    func aLoneModifierIsAcceptedWhenReleased(key: UInt16, flag: UInt64) {
        var capture = ShortcutCapture()
        #expect(capture.flagsChanged(key, flags: flag) == nil)
        #expect(capture.flagsChanged(key, flags: 0) == .accepted(.modifier(keyCode: key)))
    }

    @Test func functionKeysAreAccepted() {
        let keys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
        #expect(keys.count == 20)
        for (offset, key) in keys.enumerated() {
            var capture = ShortcutCapture()
            // macOS adds the fn flag to function keys by itself.
            #expect(capture.keyDown(key, flags: Self.fn) == .accepted(.key(keyCode: key)))
            #expect(ShortcutName.text(.key(keyCode: key)) == "F\(offset + 1)")
        }
    }

    @Test(arguments: [control, option, command, control | shift, option | command])
    func combinationsAreAccepted(flags: UInt64) {
        var capture = ShortcutCapture()
        #expect(capture.flagsChanged(59, flags: flags) == nil)
        // The low bits say which side was pressed. They must not end up in the shortcut.
        #expect(capture.keyDown(49, flags: flags | 0x101) == .accepted(.combo(keyCode: 49, modifiers: flags)))
        // Letting go afterwards is not a lone modifier.
        #expect(capture.flagsChanged(59, flags: 0) == nil)
    }

    @Test func plainKeysEscAndPasteAreRefused() {
        var capture = ShortcutCapture()
        #expect(capture.keyDown(0, flags: 0) == .refused(.needsModifier("A")))
        #expect(capture.keyDown(0, flags: Self.shift) == .refused(.needsModifier("A")))
        #expect(capture.keyDown(49, flags: 0) == .refused(.needsModifier("Space")))
        #expect(capture.keyDown(9, flags: Self.command) == .refused(.pasteIsTaken))  // ⌘V
        #expect(capture.keyDown(53, flags: 0) == .cancelled)  // Esc
        #expect(capture.keyDown(53, flags: Self.control) == .refused(.escIsTaken))
    }

    @Test func twoModifiersTogetherAreNotALoneModifier() {
        var capture = ShortcutCapture()
        #expect(capture.flagsChanged(59, flags: Self.control) == nil)
        #expect(capture.flagsChanged(58, flags: Self.control | Self.option) == nil)
        #expect(capture.flagsChanged(58, flags: Self.control) == nil)
        #expect(capture.flagsChanged(59, flags: 0) == nil)
    }

    @Test func choosingAShortcutPausesTheRealOneUntilItIsDone() {
        var pauses: [Bool] = []
        var chosen: [Shortcut] = []
        let recorder = ShortcutRecorder(onCapturing: { pauses.append($0) })
        recorder.start { chosen.append($0) }
        #expect(recorder.isCapturing)
        #expect(pauses == [true])
        recorder.handle(0, 0, isKey: true)  // A
        #expect(recorder.message == .needsModifier("A"))
        #expect(recorder.isCapturing)
        recorder.handle(96, Self.fn, isKey: true)  // F5
        #expect(chosen == [.key(keyCode: 96)])
        #expect(pauses == [true, false])
        #expect(recorder.message == nil)

        recorder.start { chosen.append($0) }
        recorder.handle(53, 0, isKey: true)  // Esc keeps the old shortcut
        #expect(chosen.count == 1)
        #expect(pauses == [true, false, true, false])
    }

    @Test func shortcutNames() {
        #expect(ShortcutName.text(.modifier(keyCode: 63)) == "fn")
        #expect(ShortcutName.text(.modifier(keyCode: 61)) == "right Option")
        #expect(ShortcutName.text(.combo(keyCode: 49, modifiers: Self.control)) == "Control+Space")
        #expect(ShortcutName.text(.combo(keyCode: 96, modifiers: Self.option | Self.command)) == "Option+Command+F5")
    }

    // MARK: Models

    static let everyStatus: [ModelStatus] = [
        .absent, .downloading(0.4), .preparing, .ready, .failed("Download failed. Try again."),
    ]

    @Test func theModelInUseHasNoDelete() {
        for status in Self.everyStatus {
            #expect(!ModelRow.actions(status, inUse: true).contains(.delete), "\(status)")
        }
        #expect(ModelRow.actions(.ready, inUse: true).isEmpty)
        #expect(ModelRow.actions(.ready, inUse: false) == [.use, .delete])
    }

    @Test func modelsCanBeDownloadedCancelledAndTriedAgain() {
        for inUse in [true, false] {
            #expect(ModelRow.actions(.absent, inUse: inUse) == [.download])
            #expect(ModelRow.actions(.downloading(0.4), inUse: inUse) == [.cancel])
            #expect(ModelRow.actions(.preparing, inUse: inUse) == [.cancel])
            #expect(ModelRow.actions(.failed("x"), inUse: inUse) == [.retry])
        }
    }

    @Test func modelStatusAndSpeedText() {
        #expect(ModelRow.statusText(.preparing, inUse: false) == "Getting ready")
        #expect(ModelRow.statusText(.downloading(0.4), inUse: false) == "Downloading")
        #expect(ModelRow.failure("Download failed. Try again.") == "Download failed")
        #expect(ModelRow.failure("This model didn't load. Download it again.") == "This model didn't load")
        #expect(ModelRow.statusText(.ready, inUse: true) == "In use")
        #expect(ModelRow.statusText(.ready, inUse: false) == nil)
        #expect(ModelRow.speedText(nil) == "Not tried yet")
        #expect(ModelRow.speedText(151.4) == "151x")
        #expect(ModelRow.speedText(4.26) == "4.3x")
    }

    @Test func aModelWithoutAPublishedFigureShowsNone() throws {
        let v2 = try #require(ModelCatalog.all.first { $0.id == .v2 })
        #expect(!ModelRow.detail(v2, speed: nil).contains("errors"))
        #expect(ModelRow.detail(v2, speed: nil).contains("460 MB"))
        let redux = try #require(ModelCatalog.all.first { $0.id == .redux })
        #expect(ModelRow.detail(redux, speed: nil).contains("2.71% errors, 220 MB"))
        #expect(ModelRow.errors(v2) == "Not given")
        #expect(ModelRow.errors(redux) == "2.71%")
    }

    @Test func theModelsPageSaysWhatLanguageTheModelsWrite() {
        #expect(ModelsPage.footnote.contains("writes English"))
    }

    @Test func modelsPageFollowsTheRealStore() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "uxie-models-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = ModelStore(root: root)
        await store.recordSpeed(.v3, audio: 10, took: 0.1)
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let models = ModelsModel(store: store, settings: settings)
        let watching = Task { await models.watch() }
        await eventually { models.statuses.count == ModelID.allCases.count && models.speeds[.v3] != nil }
        watching.cancel()
        #expect(models.statuses == [.ultra: .absent, .phonon2: .absent, .v3: .absent, .v2: .absent, .redux: .absent])
        #expect(models.speeds[.v3] == 100)
        #expect(models.speeds[.ultra] == nil)
        models.perform(.use, on: .v3)
        #expect(settings.value.model == .v3)
    }

    static func settings() throws -> (SettingsStore, () -> Void) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = folder.appending(path: "settings").path(percentEncoded: false)
        let defaults = try #require(UserDefaults(suiteName: name))
        return (
            SettingsStore(defaults: defaults),
            {
                defaults.removePersistentDomain(forName: name)
                try? FileManager.default.removeItem(at: folder)
            }
        )
    }

    // MARK: Stats and settings

    @Test func durations() {
        #expect(HomePage.duration(205_900) == "57 h")
        #expect(HomePage.duration(3_600) == "1 h")
        #expect(HomePage.duration(1_500) == "25 min")
        #expect(HomePage.duration(0) == "0 min")
    }

    @Test func aMicrophoneThatIsNotConnectedStaysInTheList() {
        let connected = [(uid: "usb", name: "USB Podcast Microphone")]
        let all = SettingsPage.microphoneChoices(connected, chosen: "gone")
        #expect(all.map(\.uid) == [nil, "usb", "gone"])
        #expect(all.map(\.name) == ["Mac's default", "USB Podcast Microphone", "Not connected"])
        #expect(SettingsPage.microphoneChoices(connected, chosen: "usb").count == 2)
        #expect(SettingsPage.microphoneChoices(connected, chosen: nil).count == 2)
    }

    /// Another USB port gave the chosen microphone another identifier. Its name still finds it.
    @Test func aMicrophoneOnAnotherPortShowsAsConnectedAndChosen() async throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        settings.value.microphoneUID = "old port"
        settings.value.microphoneName = "USB Podcast Microphone"
        let page = SettingsPage(
            settings: settings, microphones: [(uid: "new port", name: "USB Podcast Microphone")],
            recorder: ShortcutRecorder(onCapturing: { _ in }))
        let drawn = Drawn(page, width: 790, height: 900)
        defer { drawn.close() }
        try await drawn.read()
        #expect(drawn.shows("USB Podcast Microphone"), "\(drawn.lines.map(\.text))")
        #expect(!drawn.shows("Not connected"))
        #expect(settings.value.microphoneUID == "old port")
    }

    @Test func onlyTheChosenMicrophonesNameStandsInForIt() {
        let other = [(uid: "usb", name: "Desk Microphone")]
        let gone = SettingsPage.microphoneChoices(other, chosen: "old port", name: "USB Podcast Microphone")
        #expect(gone.map(\.name) == ["Mac's default", "Desk Microphone", "Not connected"])
        // Two alike: one stands in, and the list still has both once.
        let two = [(uid: "a", name: "USB Microphone"), (uid: "b", name: "USB Microphone")]
        let both = SettingsPage.microphoneChoices(two, chosen: "old port", name: "USB Microphone")
        #expect(both.map(\.uid) == [nil, "old port", "b"])
        // With no choice, a stored name changes nothing.
        #expect(SettingsPage.microphoneChoices(two, chosen: nil, name: "USB Microphone").map(\.uid) == [nil, "a", "b"])
    }

    /// The window's Settings page, read back. Far off the screen.
    private func settingsWindow(
        showsVideo: Bool, on: Bool = true, access: ScreenAccess = .unknown,
        opened: @escaping @MainActor () -> Void = {}
    ) async throws -> (Drawn, () -> Void) {
        let (settings, clean) = try Self.settings()
        settings.value.recordScreen = on
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-screen-\(UUID().uuidString)")
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: folder), settings: settings, microphones: { [] },
            pages: Set(Page.allCases), meetings: MeetingActions(openScreenSettings: opened),
            screenAccess: { access }, showsVideo: showsVideo)
        main.place.page = .settings
        let drawn = Drawn(main.window)
        try await drawn.read(until: "Dictation")
        if showsVideo {
            try drawn.click("Screen recording")
            // The section that leaves is drawn over the new one while they cross-fade.
            try await drawn.read(untilGone: "Remove filler words")
            try await drawn.settle()
        }
        return (drawn, {
            drawn.close()
            clean()
        })
    }

    @Test func theSwitchShowsOnlyWithVideo() async throws {
        let (without, done) = try await settingsWindow(showsVideo: false, access: .refused)
        defer { done() }
        #expect(without.shows("Login and updates"))
        #expect(!without.shows("Screen recording"))
        #expect(!without.shows("Record the screen"))
        let (with, doneToo) = try await settingsWindow(showsVideo: true)
        defer { doneToo() }
        #expect(with.shows("Record the screen in meetings"), "\(with.lines.map(\.text))")
        #expect(with.shows("Films the screen your pointer is on"), "\(with.lines.map(\.text))")
        #expect(with.shows("an hour"), "\(with.lines.map(\.text))")
        #expect(!with.shows("allowing"))
        #expect(!with.shows("again"))
    }

    /// The menu bar window's Settings, as tall as they are.
    private func menuBarSettings(
        access: ScreenAccess, opened: @escaping @MainActor () -> Void = {}
    ) async throws -> (Drawn, () -> Void) {
        let (settings, clean) = try Self.settings()
        settings.value.recordScreen = true
        let parts = PanelSettingsParts(
            settings: settings, microphones: { [] }, recorder: ShortcutRecorder(onCapturing: { _ in }),
            showsScreenSwitch: true, screenAccess: { access }, openScreenSettings: opened)
        let view = PanelSettings(parts: parts, back: {}).padding(14)
        let height = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: PanelView.width, height: 2_000)).height
        let drawn = Drawn(view, width: PanelView.width, height: height.rounded(.up))
        try await drawn.read(until: "Record the screen")
        return (drawn, { drawn.close(); clean() })
    }

    @Test func theMenuBarSettingsHaveOnlyTheSwitch() async throws {
        let (drawn, done) = try await menuBarSettings(access: .allowed)
        defer { done() }
        #expect(drawn.shows("Record the screen in meetings"), "\(drawn.lines.map(\.text))")
        #expect(!drawn.shows("Films"))
        #expect(!drawn.shows("allowing"))
    }

    @Test func theMenuBarSaysOnOneLineThatMacOSRefuses() async throws {
        var opened = 0
        let (drawn, done) = try await menuBarSettings(access: .refused) { opened += 1 }
        defer { done() }
        let words = try #require(drawn.lines.first { $0.text.contains("allowing it yet") }, "\(drawn.lines.map(\.text))")
        let button = try #require(drawn.lines.first { $0.text.contains("Turn it on") }, "\(drawn.lines.map(\.text))")
        #expect(abs(words.at.y - button.at.y) < 4, "on one line")
        try drawn.click("Turn it on")
        await eventually { opened == 1 }
        #expect(opened == 1)
    }

    /// The window's line, to the letter.
    @Test func theLineUnderTheScreenSwitchSays() {
        #expect(
            SettingsPage.screenNote.replacingOccurrences(of: "\u{a0}", with: " ")
                == "Films the screen your pointer is on, or what you chose last. "
                + "Ask the others first. Up to 1 GB an hour. One window narrows the picture, not the sound.")
    }

    @Test func aRefusedPermissionIsExplained() async throws {
        var opened = 0
        let (drawn, done) = try await settingsWindow(showsVideo: true, access: .refused) { opened += 1 }
        defer { done() }
        #expect(drawn.shows("allowing it yet"), "\(drawn.lines.map(\.text))")
        try drawn.click("Turn it on")
        await eventually { opened == 1 }
        #expect(opened == 1)
    }

    /// Someone who never wants video is not asked for anything.
    @Test(arguments: [ScreenAccess.refused, .needsRestart])
    func withTheSwitchOffNothingIsAskedFor(access: ScreenAccess) async throws {
        let (drawn, done) = try await settingsWindow(showsVideo: true, on: false, access: access)
        defer { done() }
        #expect(drawn.shows("Record the screen in meetings"))
        #expect(!drawn.shows("allowing"))
        #expect(!drawn.shows("again"))
    }

    @Test func aNeededRestartIsExplained() async throws {
        let (drawn, done) = try await settingsWindow(showsVideo: true, access: .needsRestart)
        defer { done() }
        #expect(drawn.shows("Quit and open uxietranscribe again"), "\(drawn.lines.map(\.text))")
        #expect(!drawn.shows("Turn it on"))
    }

    @Test func settingsSayWhenTheClipboardCannotBeRestored() {
        #expect(SettingsPage.clipboardNote(blocked: false) == nil)
        #expect(
            SettingsPage.clipboardNote(blocked: true)
                == "macOS won't let the app read your clipboard, so it can't be restored.")
    }

    // MARK: Window

    @Test(.keyWindow) func oneWindowIsReusedForAllPages() throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] })
        defer { main.window.close() }
        let before = NSApp?.windows.count ?? 0
        var titles: [String] = []
        for page in [Page.home, .models, .settings] {
            main.show(page)
            #expect(main.window.isVisible)
            #expect(main.page == page)
            titles.append(main.window.title)
        }
        #expect(titles == ["Home", "Models", "Settings"])
        #expect(NSApp?.windows.count ?? 0 <= before + 1)
        // "Open window" keeps the page that was last shown.
        main.window.close()
        main.show()
        #expect(main.window.isVisible)
        #expect(main.page == .settings)
        // A page that isn't built yet can't be opened.
        main.show(.files)
        #expect(main.page == .settings)
    }

    /// Choosing a page in the sidebar names the app's own window, whichever window has the keyboard.
    @Test func theWindowIsNamedAfterThePageChosenInIt() throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] })
        defer { main.window.close() }
        #expect(main.window.title == "Home")
        main.place.page = .models
        #expect(main.window.title == "Models")
    }

    @Test(.keyWindow) func theWindowIsTheMockupsSize() throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] })
        defer { main.window.close() }
        #expect(main.window.contentLayoutRect.width == 1080)
        #expect(main.window.contentView?.frame.size == CGSize(width: 1080, height: 700))
        #expect(main.window.contentMinSize == CGSize(width: 820, height: 560))
        #expect(main.page == .home)
    }

    @Test(.keyWindow) func showingAPageAgainRefreshesIt() async throws {
        let (settings, clean) = try Self.settings()
        defer { clean() }
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-window-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try Store(url: folder.appending(path: "data.sqlite"), calendar: { .current })
        let modelStore = ModelStore(root: folder)
        let model = AppModel()
        var asked = 0
        let main = MainWindow(
            model: model, store: store, models: modelStore, settings: settings,
            microphones: {
                asked += 1
                return []
            })
        defer { main.window.close() }

        main.show(.settings)
        await eventually { asked > 0 }
        main.window.close()
        let before = asked
        main.show(.settings)
        await eventually { asked > before }
        #expect(asked > before)

        main.show(.models)
        await eventually { main.models.statuses.count == ModelID.allCases.count }
        main.window.close()
        await modelStore.recordSpeed(.v3, audio: 10, took: 0.1)
        main.models.message = "Old message"
        main.show(.models)
        await eventually { main.models.speeds[.v3] != nil }
        #expect(main.models.speeds[.v3] == 100)
        #expect(main.models.message == nil)

        main.show(.home)
        await settle()
        main.window.close()
        try store.save(Self.text("Made-up text"))
        main.show(.home)
        await eventually { !main.history.items.isEmpty }
        #expect(main.history.items.map(\.text) == ["Made-up text"])

        main.show(.home)
        await eventually { model.stats?.wordsTotal == 2 }
        main.window.close()
        try store.save(Self.text("Made-up text"))
        main.show(.home)
        await eventually { model.stats?.wordsTotal == 4 }
        #expect(model.stats?.wordsTotal == 4)
    }
}
