import AppKit
import Contracts
import Foundation
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// The app's look: its colours, sizes and motion. A click in the app's real window gives it the keyboard,
/// so a test that clicks there takes its turn with `.keyWindow`, or it would close another test's open panel.
@MainActor @Suite(.timeLimit(.minutes(5))) struct OpenLookTests {
    /// The app's window with made-up texts, far off the screen.
    private func window(
        _ page: Page = .home, width: CGFloat = 1_080, height: CGFloat = 700, showsVideo: Bool = false
    ) async throws -> (MainWindow, Drawn, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-look-\(UUID().uuidString)")
        let store = try Store(url: data.appending(path: "data.sqlite"), calendar: { .current })
        for (n, text) in MadeUp.texts.enumerated().reversed() {
            try store.save(PagesTests.text(text, at: Date(timeIntervalSinceNow: -60 * Double(n))))
        }
        let main = MainWindow(
            model: MadeUp.model(), store: store, models: ModelStore(root: data), settings: settings,
            microphones: { [] }, pages: Set(Page.allCases), showsVideo: showsVideo)
        main.place.page = page
        main.window.setContentSize(CGSize(width: width, height: height))
        let drawn = Drawn(main.window)
        let first: [Page: String] = [.home: "Last 5 texts", .models: "errors", .settings: "Shortcut"]
        try await drawn.read(until: first[page] ?? "Home")
        return (main, drawn, {
            drawn.close()
            try? FileManager.default.removeItem(at: data)
            clean()
        })
    }

    private func again(_ drawn: Drawn) async throws {
        try await Task.sleep(for: .milliseconds(900))
        try await drawn.read()
    }

    private func said(_ drawn: Drawn) -> Comment { "\(drawn.lines.map(\.text))" }

    @Test(arguments: [
        (RecordingMode.toggle, Shortcut.modifier(keyCode: 63), "Press", "fn"),
        (.hold, .modifier(keyCode: 61), "Hold", "right Option"),
        (.toggle, .key(keyCode: 96), "Press", "F5"),
        (.hold, .combo(keyCode: 49, modifiers: 0x40000 | 0x80000), "Hold", "Control+Option+Space"),
    ])
    func homeShowsTheKeyThatIsSet(mode: RecordingMode, shortcut: Shortcut, verb: String, key: String) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = AppModel()
        let page = HomePage(model: model, history: HistoryModel(store: nil, app: model), settings: settings, store: nil)
        let drawn = Drawn(page, width: 1_080, height: 636)
        defer { drawn.close() }
        try await drawn.read()
        #expect(drawn.shows("fn"), said(drawn))
        // Changed while Home is open.
        settings.value.mode = mode
        settings.value.shortcut = shortcut
        try await again(drawn)
        #expect(drawn.shows(verb), said(drawn))
        #expect(drawn.shows(key), said(drawn))
        #expect(drawn.shows("and talk"), said(drawn))
    }

    /// 400 to read, 500 for names of things, 600 for titles: nothing else, anywhere in the screens.
    @Test func threeWeightsOnly() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var read = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            read += 1
            let code = try String(contentsOf: file, encoding: .utf8)
            for weight in [
                ".bold)", ".heavy)", "weight: .black", "Weight(.black", ".thin)", ".ultraLight", "weight: .light",
                "fontWeight(.light)", ".bold()", "boldSystemFont",
            ] { #expect(!code.contains(weight), "\(file.lastPathComponent): \(weight)") }
        }
        #expect(read > 15)
    }

    @Test(.keyWindow) func everyPageOpensFromTheTopBar() async throws {
        let (main, drawn, done) = try await window()
        defer { done() }
        // A made-up folder holds no model, so the model's button says that instead of the name, sooner or later.
        for (words, page) in [
            (["Meetings"], Page.meetings), (["Files"], .files), (["Parakeet Ultra", "Not downloaded"], .models),
            (["Home"], .home),
        ] {
            // The bar's own word is the highest one that says it.
            let line = try #require(
                drawn.lines.filter { line in words.contains { line.text.contains($0) } }.max { $0.at.y < $1.at.y },
                said(drawn))
            try drawn.click(at: line.at)
            await eventually { main.page == page }
            #expect(main.page == page, "\(words)")
            try await again(drawn)
        }
        // Settings is a symbol at the right end of the bar.
        let size = try #require(main.window.contentView).bounds.size
        try drawn.click(at: CGPoint(x: size.width - 14 - 3 - 20, y: size.height - 32))
        await eventually { main.page == .settings }
        #expect(main.page == .settings)
        for (key, page) in [("1", Page.home), ("2", .meetings), ("3", .files), (",", .settings)] {
            let press = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                    windowNumber: main.window.windowNumber, context: nil, characters: key,
                    charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
            #expect(main.window.performKeyEquivalent(with: press), "⌘\(key)")
            #expect(main.page == page, "⌘\(key)")
        }
    }

    @Test(.keyWindow) func statisticsOpenAndClose() async throws {
        let (_, drawn, done) = try await window()
        defer { done() }
        #expect(drawn.shows("Last 5 texts"), said(drawn))
        #expect(!drawn.shows("this week"))
        try drawn.click("See stats")
        try await drawn.read(until: "this week")
        try await drawn.read(untilGone: "Last 5 texts")
        #expect(drawn.shows("this week"), said(drawn))
        #expect(!drawn.shows("Last 5 texts"))
        try drawn.click("Back to texts")
        try await drawn.read(until: "Last 5 texts")
        try await drawn.read(untilGone: "this week")
        #expect(drawn.shows("Last 5 texts"), said(drawn))
        #expect(!drawn.shows("this week"))
    }

    /// The second click of each pair lands while the first one's page is still on its way in.
    @Test(.keyWindow) func clicksWorkWhileThingsMove() async throws {
        let (main, drawn, done) = try await window()
        defer { done() }
        func place(_ words: String) throws -> CGPoint {
            try #require(drawn.lines.filter { $0.text.contains(words) }.max { $0.at.y < $1.at.y }, said(drawn)).at
        }
        let (home, meetings, files, stats) = (
            try place("Home"), try place("Meetings"), try place("Files"), try place("See stats"))
        for (point, page) in [(meetings, Page.meetings), (files, .files), (meetings, .meetings), (home, .home)] {
            try drawn.click(at: point)
            // A few turns of the run loop, far less than a page takes.
            try await Task.sleep(for: .milliseconds(40))
            #expect(main.page == page)
        }
        try drawn.click(at: stats)
        try await drawn.read(until: "typing saved")
        #expect(drawn.shows("typing saved"), said(drawn))
    }

    /// With the statistics open at the window's own size, all of them are in it.
    @Test(.keyWindow) func theWholeChartIsVisible() async throws {
        let (main, drawn, done) = try await window()
        defer { done() }
        try drawn.click("See stats")
        try await drawn.read(until: "typing saved")
        let height = try #require(main.window.contentView).bounds.height
        for words in [
            "Your words", "words today", "Today", "this week", "in total", "words per minute", "spoken",
            "typing saved",
        ] {
            let line = try #require(drawn.lines.first { $0.text.contains(words) }, "\(words): \(drawn.lines.map(\.text))")
            // Clear of the window's bottom, where the card ends 24 above it.
            #expect(line.at.y > 24 && line.at.y < height, "\(words)")
        }
    }

    /// macOS lays its title bar out again when the window's title changes, which puts its buttons back up.
    @Test func theWindowButtonsStayOnTheBarsLine() async throws {
        let (main, drawn, done) = try await window()
        defer { done() }
        let close = try #require(main.window.standardWindowButton(.closeButton))
        for page in [Page.models, .settings, .meetings, .files, .home] {
            main.place.page = page
            try await again(drawn)
            main.window.layoutIfNeeded()
            let fromTop = main.window.frame.height - close.convert(close.bounds, to: nil).midY
            #expect(fromTop == 32, "\(page)")
        }
    }

    /// The veil covers the bar, so a click there answers "no" and goes nowhere.
    @Test(.keyWindow) func theQuestionLiesOverTheBar() async throws {
        let (main, drawn, done) = try await window()
        defer { done() }
        let meetings = try #require(drawn.lines.filter { $0.text.contains("Meetings") }.max { $0.at.y < $1.at.y }).at
        try drawn.click("Delete all")
        try await drawn.read(until: "Delete all texts?")
        try await drawn.settle()
        // The dark area counts a click only once it has stood a moment.
        try await Task.sleep(for: Question.deaf)
        try drawn.click(at: meetings)
        await eventually { !main.history.asksToDeleteAll || main.page != .home }
        #expect(main.page == .home)
        #expect(!main.history.asksToDeleteAll)
        #expect(!main.history.items.isEmpty)
    }

    @Test(.keyWindow) func deletingAMeetingAsksOverTheWholeWindow() async throws {
        let (main, drawn, done) = try await window(.meetings)
        defer { done() }
        main.meetings.askToDelete(UUID())
        try await drawn.read(until: "Delete this meeting?")
        try await drawn.settle()
        #expect(drawn.shows("The recording and its text are removed."), said(drawn))
        try drawn.click("Cancel")
        await eventually { main.meetings.deleting == nil }
        #expect(main.meetings.deleting == nil)
    }

    /// The next row moves up under the pointer, and the second click of a double click must not reach its Delete.
    @Test(.keyWindow, arguments: [80, 250, 450]) func aDoubleClickOnATextsDeleteTakesOneText(apart: Int) async throws {
        let (main, drawn, done) = try await window()
        defer { done() }
        let before = main.history.items.count
        try drawn.click(at: try #require(drawn.lines.first { $0.text.contains(MadeUp.texts[0].prefix(12)) }).at)
        try await drawn.read(until: "Delete")
        try await drawn.settle()
        let spot = try #require(drawn.lines.first { $0.text == "Delete" || $0.text.hasSuffix(" Delete") || $0.text.contains("Delete Copy") }, said(drawn)).at
        try drawn.click(at: spot)
        try await Task.sleep(for: .milliseconds(apart))
        try drawn.click(at: spot, count: 2)
        try await Task.sleep(for: .milliseconds(400))
        #expect(main.history.items.count == before - 1)
    }

    @Test func anOpenedTextReadsLikeItsRow() async throws {
        let long = String(repeating: "A made-up sentence that goes on. ", count: 12)
        let drawn = Drawn(SelectableText(text: long, onDelete: {}), width: 500, height: 200)
        defer { drawn.close() }
        try await drawn.read()
        let view = try #require(drawn.find(MenuTextView.self).first)
        #expect((view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 14)
        let layout = try #require(view.layoutManager)
        // 14 points at the mockup's 1.55.
        let first = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
        #expect(first.height == 22)
    }

    /// Whatever slides goes through `Chosen`, which fades instead when Reduce Motion is on. A switch's knob
    /// and the preview's pill are drawn in both places, so there they only fade too.
    @Test func nothingSlidesOutsideTheMotionFile() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "Motion.swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("matchedGeometryEffect"), "\(file.lastPathComponent)")
        }
    }

    @Test func anOpenTextThatGoesIsNoLongerOpen() throws {
        let texts = (0..<5).map { PagesTests.text("made-up \($0)") }
        let store = PagesTests.FakeStore(texts, .none)
        let history = HistoryModel(store: store, app: AppModel())
        history.load()
        history.toggle(texts[0].id)
        history.delete(texts[0])
        #expect(history.expanded == nil)
        // Pushed out by newer ones.
        history.toggle(texts[4].id)
        for n in 5..<10 { try store.save(PagesTests.text("made-up \(n)")) }
        history.load()
        #expect(history.expanded == nil)
    }

    @Test func theChosenModelInEveryState() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let models = ModelsModel(store: nil, settings: settings)
        let chosen = try #require(ModelCatalog.all.first { $0.id == settings.value.model })
        for info in ModelCatalog.all { models.statuses[info.id] = .ready }
        let drawn = Drawn(ModelsPage(models: models, settings: settings), width: 1_000, height: 640)
        defer { drawn.close() }
        for (status, words) in [
            (ModelStatus.absent, ["Download"]), (.downloading(0.5), ["Downloading", "of \(chosen.downloadMB) MB"]),
            (.preparing, ["Getting ready"]), (.failed("Download failed. Try again."), ["Download failed", "Try again"]),
            (.ready, ["In use"]),
        ] {
            models.statuses[chosen.id] = status
            try await drawn.read(until: words[0])
            try await drawn.settle()
            for word in words { #expect(drawn.shows(word), "\(word): \(drawn.lines.map(\.text))") }
            // Always on the ink card: inside it, left of the name, the pixel is painted and dark.
            let name = try #require(drawn.lines.first { $0.text.contains(chosen.name) }, said(drawn))
            let view = try #require(drawn.window.contentView)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            let scale = CGFloat(image.pixelsWide) / view.bounds.width
            // The card's left edge is at 70 here, and its own margin is 28.
            let spot = try #require(
                image.colorAt(x: Int(84 * scale), y: Int((view.bounds.height - name.at.y) * scale)))
            #expect(spot.alphaComponent == 1, "\(words)")
            #expect(spot.redComponent < 0.2 && spot.blueComponent < 0.3, "\(words): \(spot)")
        }
    }

    @Test func olderTextsShowTheirDay() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let noon = Calendar.current.date(bySettingHour: 12, minute: 34, second: 0, of: Date())!
        let day = { (back: Int) in Calendar.current.date(byAdding: .day, value: -back, to: noon)! }
        let old = [PagesTests.text("made-up apples", at: day(1)), PagesTests.text("made-up pears", at: day(9))]
        let model = AppModel()
        let history = HistoryModel(store: PagesTests.FakeStore(old, .none), app: model)
        let drawn = Drawn(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 1_080, height: 636)
        defer { drawn.close() }
        try await drawn.read(until: "apples")
        let date = day(9).formatted(.dateTime.day().month(.abbreviated))
        #expect(drawn.shows("Yesterday"), said(drawn))
        #expect(drawn.shows(date), said(drawn))
        #expect(!drawn.shows("12:34"))
        // Opened, it says its time too.
        history.toggle(old[0].id)
        try await drawn.read(until: "12:34")
        #expect(drawn.shows("12:34"), said(drawn))
    }

    /// A device names itself, at any length. The page keeps its width in the smallest window.
    @Test func aLongMicrophoneNameIsCut() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let name = "Made-up Conference Room Speakerphone Pro Max (2nd Generation) USB Audio"
        settings.value.microphoneUID = "made-up"
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-mic-\(UUID().uuidString)")
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: data), settings: settings,
            microphones: { [("made-up", name)] }, pages: Set(Page.allCases))
        main.place.page = .settings
        main.window.setContentSize(CGSize(width: 820, height: 560))
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        try await drawn.read(until: "Restore clipboard")
        try await drawn.settle()
        for words in ["Change", "Toggle", "Made-up Conference", "Remove filler words", "Restore clipboard"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        #expect(!drawn.shows("USB Audio"), said(drawn))
    }

    /// With its five texts, Home has nothing to scroll, also in the smallest window.
    @Test(arguments: [(820.0, 560.0), (1_080, 700)])
    func homeHasNothingToScroll(width: Double, height: Double) async throws {
        let (_, drawn, done) = try await window(width: width, height: height)
        defer { done() }
        try await drawn.settle()
        let scroll = try #require(drawn.find(NSScrollView.self).first)
        let page = try #require(scroll.documentView)
        #expect(page.frame.height <= scroll.contentView.bounds.height)
    }

    @Test func theChosenModelsStateShowsInTheTopBar() async throws {
        #expect(TopBar.model("Parakeet Ultra", .ready) == "Parakeet Ultra")
        #expect(TopBar.model("Parakeet Ultra", nil) == "Parakeet Ultra")
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let models = ModelsModel(store: nil, settings: settings)
        let drawn = Drawn(
            TopBar(place: Place(), pages: Set(Page.allCases), models: models, settings: settings), width: 820,
            height: TopBar.height)
        defer { drawn.close() }
        for (status, words) in [
            (ModelStatus.ready, "Parakeet Ultra"), (.downloading(0.38), "Downloading, 38%"), (.preparing, "Preparing"),
            (.absent, "Not downloaded yet"), (.failed("Download failed. Try again."), "Download failed"),
        ] {
            models.statuses[settings.value.model] = status
            try await again(drawn)
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
            // The pages in the middle stay whole beside it.
            for page in ["Home", "Meetings", "Files"] { #expect(drawn.shows(page), "\(words): \(page)") }
        }
    }

    /// With macOS in dark mode.
    @Test(.keyWindow) func alwaysLight() async throws {
        let before = NSApp?.appearance
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer { NSApplication.shared.appearance = before }
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        // Not through `Drawn`, which sets a look of its own.
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] })
        defer { main.window.close() }
        #expect(main.window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua)
        for colour in [Color.page, .ink, .sub, .sky, .softFill, .line] {
            func in_(_ name: NSAppearance.Name) throws -> NSColor? {
                var found: NSColor?
                try #require(NSAppearance(named: name)).performAsCurrentDrawingAppearance {
                    found = NSColor(colour).usingColorSpace(.sRGB)
                }
                return found
            }
            #expect(try in_(.darkAqua) == in_(.aqua))
        }
    }

    @Test func reduceMotionOnlyFades() {
        let fade = Motion.when(true, Motion.page)
        for moving in [Motion.page, Motion.row, Motion.stats, Motion.pill, Motion.wave, Motion.copy, Motion.bar(3)] {
            #expect(Motion.when(true, moving) == fade)
            #expect(Motion.when(false, moving) == moving)
            #expect(moving != fade)
        }
    }

    /// Nothing is recording or loading: a second after a page opened, nothing on it moves.
    @Test(arguments: [Page.home, .models, .settings])
    func nothingMovesByItself(page: Page) async throws {
        let (main, drawn, done) = try await window(page)
        defer { done() }
        // Until the store has said the model isn't there, which changes the model's button once.
        try await drawn.read(until: "Not downloaded")
        // On the screen, behind every window, so what would move does.
        main.window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        main.window.setFrameOrigin(NSPoint(x: 40, y: 40))
        try await Task.sleep(for: .seconds(2))
        let view = try #require(main.window.contentView)
        // Home's picture of a voice opens once, whenever a busy Mac gets to it, so its place is left out: under
        // the title, 440 wide and 100 high.
        var wave = CGRect.null
        if page == .home {
            try await drawn.read(until: "and talk")
            let title = try #require(drawn.lines.first { $0.text.contains("and talk") }, "\(drawn.lines.map(\.text))")
            wave = CGRect(x: view.bounds.midX - 220, y: title.at.y - 125, width: 440, height: 100)
        }
        func picture() throws -> Data {
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            if !wave.isNull {
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
                NSColor.black.setFill()
                wave.fill()
            }
            return try #require(image.tiffRepresentation)
        }
        // What opens once may start late in a window behind others, or on a busy Mac. What matters is that it comes to
        // rest: three pictures alike, and then still alike.
        var last = try picture()
        var alike = 0
        for _ in 0..<14 where alike < 2 {
            try await Task.sleep(for: .milliseconds(700))
            let next = try picture()
            alike = next == last ? alike + 1 : 0
            last = next
        }
        let isAtRest = alike == 2
        #expect(isAtRest, "still moving after ten seconds")
        try await Task.sleep(for: .milliseconds(700))
        let after = try picture()
        // With `UXIE_MOVED=<folder>` both are kept, to see what moved.
        if after != last, let folder = ProcessInfo.processInfo.environment["UXIE_MOVED"] {
            for (name, data) in [("before", last), ("after", after)] {
                let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
                try png?.write(to: URL(filePath: folder).appending(path: "\(page)-\(name).png"))
            }
        }
        #expect(after == last)
    }

    @Test(arguments: [(820.0, 560.0), (1_080.0, 700.0), (1_512.0, 950.0)])
    func nothingIsCutOff(width: Double, height: Double) async throws {
        for (page, words) in [
            (Page.home, ["Press", "and talk", "Record meeting", "Transcribe a file", "Last 5 texts", "See stats", "Copy"]),
            (.models, ["Models", "Parakeet Ultra", "Phonon-2", "Parakeet v3", "errors", "size", "Download"]),
            (.settings, ["Shortcut", "Change", "Recording mode", "Hold to talk", "Toggle", "Microphone", "Restore clipboard"]),
        ] {
            let (_, drawn, done) = try await window(page, width: width, height: height)
            defer { done() }
            for word in words { #expect(drawn.shows(word), "\(page) \(width): \(word) in \(drawn.lines.map(\.text))") }
        }
    }
}
