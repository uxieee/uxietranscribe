import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// What is chosen to be filmed: what the pill and the menu bar panel say of it, and the list it is chosen from.
/// Every screen, app and window title here is made up.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct FilmTests {
    // MARK: The words

    @Test(arguments: [
        (FilmState(target: .screen), "Filming screen"),
        (FilmState(target: .screen, name: "Studio Display"), "Filming Studio Display"),
        (FilmState(target: .screen, name: "Built-in screen"), "Filming built-in screen"),
        (FilmState(target: .window, name: "Safari"), "Filming Safari"),
        (FilmState(target: .nothing), "Not filming"),
        (FilmState(target: .window, name: "Safari", black: .windowClosed), "Not filming"),
    ])
    func thePillsButtonSaysWhatIsFilmed(film: FilmState, words: String) {
        #expect(FilmWords.button(film, keeping: true) == words)
    }

    /// Before the first picture, and while a dictation holds the picture still, nothing is kept and it isn't said.
    @Test(arguments: [
        (FilmState(target: .screen), "Full screen"),
        (FilmState(target: .screen, name: "Studio Display"), "Studio Display"),
        (FilmState(target: .window, name: "Safari"), "Safari"),
        (FilmState(target: .nothing), "Not filming"),
    ])
    func nothingKeptIsNeverCalledFilming(film: FilmState, words: String) {
        #expect(FilmWords.button(film, keeping: false) == words)
    }

    @Test func thePanelsRow() {
        let screen = FilmState(target: .screen)
        #expect(FilmWords.row(screen, keeping: false) == (label: "Film", value: "Full screen"))
        #expect(FilmWords.row(screen, keeping: true) == (label: "Filming", value: "Full screen"))
        let builtIn = FilmState(target: .screen, name: "Built-in screen")
        #expect(FilmWords.row(builtIn, keeping: true) == (label: "Filming", value: "Built-in screen"))
        let closed = FilmState(target: .window, name: "Safari", black: .windowClosed)
        #expect(FilmWords.row(closed, keeping: false) == (label: "Film", value: "Not filming"))
    }

    @Test func theIconSaysScreenWindowOrNothing() {
        #expect(FilmWords.icon(FilmState(target: .screen)) == "display")
        #expect(FilmWords.icon(FilmState(target: .window, name: "Safari")) == "macwindow")
        #expect(FilmWords.icon(FilmState(target: .nothing)) == "video.slash")
        #expect(FilmWords.icon(FilmState(target: .window, black: .windowHidden)) == "video.slash")
    }

    @Test(arguments: [
        (FilmBlack.windowHidden, "The window is hidden"),
        (.windowClosed, "The window was closed"),
        (.screenUnplugged, "The screen was unplugged"),
        (.chooseWindow, "Which window should be filmed?"),
        // It may have been the user's own press on macOS' control.
        (.stoppedByMacOS, "Filming was stopped"),
        (.refused, "macOS didn't allow it"),
        (.failed, "That couldn't be filmed"),
    ])
    func whyTheFilmIsBlack(black: FilmBlack, words: String) {
        #expect(FilmWords.why(black) == words)
    }

    // MARK: Opening and choosing

    /// What macOS has open, made up, and what the screens asked of it.
    @MainActor final class Mac {
        var read = 0
        var chosen: [FilmChoice] = []
        var filmable = FilmTests.filmable()
        var actions: FilmActions {
            FilmActions(list: { [self] in read += 1; return filmable }, choose: { [self] in chosen.append($0) })
        }
    }

    static func filmable(chosen: FilmChoice? = .screen(1), titles: [String] = ["Price page", "Booking form"]) -> Filmable {
        Filmable(
            screens: [
                FilmScreen(id: 1, name: "Built-in screen", isBuiltIn: true),
                FilmScreen(id: 2, name: "Studio Display", isBuiltIn: false),
            ],
            apps: [
                FilmApp(id: 10, name: "Safari", windows: titles.enumerated().map { FilmWindow(id: UInt32(100 + $0.offset), title: $0.element) }),
                FilmApp(id: 11, name: "Notes", windows: [FilmWindow(id: 200, title: "Call notes")]),
            ],
            chosen: chosen)
    }

    @Test func theListIsReadEachTimeItOpens() async {
        let mac = Mac()
        let chooser = FilmChooser(actions: mac.actions)
        #expect(mac.read == 0)
        chooser.open()
        await eventually { chooser.filmable != nil }
        #expect(mac.read == 1)
        #expect(chooser.filmable?.apps.first?.windows.map(\.title) == ["Price page", "Booking form"])
        chooser.close()
        // A window that has gone meanwhile isn't shown, not even for a moment.
        mac.filmable = Self.filmable(titles: ["Booking form"])
        chooser.open()
        #expect(chooser.filmable == nil)
        await eventually { chooser.filmable != nil }
        #expect(mac.read == 2)
        #expect(chooser.filmable?.apps.first?.windows.map(\.title) == ["Booking form"])
    }

    @Test func aChoiceIsPassedOnOnceAndClosesTheList() async {
        let mac = Mac()
        let chooser = FilmChooser(actions: mac.actions)
        chooser.open()
        await eventually { chooser.filmable != nil }
        chooser.choose(.window(100))
        // The second click of a double click.
        chooser.choose(.window(100))
        #expect(mac.chosen == [.window(100)])
        #expect(!chooser.isOpen)
    }

    @Test func aListClosedBeforeItWasReadStaysClosed() async {
        let mac = Mac()
        let chooser = FilmChooser(actions: mac.actions)
        chooser.open()
        chooser.close()
        await eventually { mac.read == 1 }
        #expect(mac.read == 1)
        await settle()
        #expect(!chooser.isOpen)
        #expect(chooser.filmable == nil)
    }

    // MARK: The list

    private func drawn(_ filmable: Filmable, canStop: Bool = true, choose: @escaping (FilmChoice) -> Void = { _ in }) async throws -> Drawn {
        let list = FilmList(filmable: filmable, canStop: canStop, choose: choose)
        let height = NSHostingController(rootView: list).sizeThatFits(in: CGSize(width: 300, height: 2_000)).height
        let drawn = Drawn(list.background(Color.page), width: 300, height: max(height, 40))
        try await drawn.read()
        return drawn
    }

    @Test(arguments: [true, false]) func theListShowsScreensAndWindowsByApp(canStop: Bool) async throws {
        let drawn = try await drawn(Self.filmable(), canStop: canStop)
        defer { drawn.close() }
        for words in ["Built-in screen", "Studio Display", "Safari", "Price page", "Booking form", "Notes", "Call notes"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        // Before a meeting there is no filming to stop.
        #expect(drawn.shows("Stop filming") == canStop)
    }

    @Test(arguments: [
        ("Studio Display", FilmChoice.screen(2)), ("Price page", .window(100)), ("Call notes", .window(200)),
        ("Stop filming", .stop),
    ])
    func eachRowChoosesItsOwn(words: String, choice: FilmChoice) async throws {
        var chosen: [FilmChoice] = []
        let drawn = try await drawn(Self.filmable()) { chosen.append($0) }
        defer { drawn.close() }
        try drawn.click(words)
        await eventually { !chosen.isEmpty }
        #expect(chosen == [choice])
    }

    @Test func aLongTitleIsCutAndALongListScrolls() async throws {
        let long = "Booking form, the longer version for the new site and the old one as well"
        let few = try await drawn(Self.filmable(titles: [long]))
        defer { few.close() }
        #expect(!few.shows("as well"), "\(few.lines.map(\.text))")
        #expect(few.shows("Booking form, the longer"))
        #expect(few.find(NSScrollView.self).isEmpty, "a short list stands as it is")
        let many = try await drawn(Self.filmable(titles: (1...40).map { "Made up window \($0)" }))
        defer { many.close() }
        #expect(!many.find(NSScrollView.self).isEmpty)
        #expect(many.window.frame.height <= FilmList.tallest + 60, "\(many.window.frame.height)")
        // It stays at hand under the scrolling part.
        #expect(many.shows("Stop filming"))
    }

    /// The names VoiceOver says for the rows, and whether each is said to be chosen.
    private func rows(_ element: NSObject, depth: Int = 0) -> [(name: String, isChosen: Bool)] {
        func ask(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
        let below = children.flatMap { rows($0, depth: depth + 1) }
        guard ask("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue else { return below }
        let name = ask("accessibilityLabel") as? String ?? ask("accessibilityTitle") as? String ?? ""
        let chosen = element.responds(to: NSSelectorFromString("isAccessibilitySelected"))
            && (element.value(forKey: "accessibilitySelected") as? Bool ?? false)
        return [(name, chosen)] + below
    }

    @Test func theChosenOneIsMarkedAndEachRowIsNamed() async throws {
        let drawn = try await drawn(Self.filmable(chosen: .window(100)))
        defer { drawn.close() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let said = rows(try #require(drawn.window.contentView))
        #expect(
            said.map(\.name) == [
                "Built-in screen", "Studio Display", "Price page, Safari", "Booking form, Safari", "Call notes, Notes",
                "Stop filming",
            ])
        #expect(said.filter(\.isChosen).map(\.name) == ["Price page, Safari"])
    }

    /// Black is no filming, also while pictures are being kept: the panel's row doesn't say "Filming" over it.
    @Test func thePanelNeverSaysFilmingOverBlack() {
        for film in [FilmState(target: .window, name: "Safari", black: .windowClosed), FilmState(target: .nothing)] {
            #expect(FilmWords.row(film, keeping: true) == (label: "Film", value: "Not filming"), "\(film)")
        }
    }

    /// The check mark at the end of the chosen row, and of no other.
    @Test func onlyTheChosenRowHasACheckMark() async throws {
        let shown = try await HoverTests.Pointing(
            FilmList(filmable: Self.filmable(chosen: .window(100)), canStop: true, choose: { _ in }), width: 300, height: 320)
        defer { shown.close() }
        let paper = try shown.colour(298, 2)
        /// Anything drawn where a row's mark stands, past the longest of these names.
        func isMarked(_ words: String) async throws -> Bool {
            let row = try await shown.find(words)
            return try stride(from: 262.0, through: 296, by: 1).contains { x in
                try stride(from: -5.0, through: 5, by: 1).contains { try shown.colour(x, row.midY + $0) != paper }
            }
        }
        #expect(try await isMarked("Price page"))
        for other in ["Built-in screen", "Studio Display", "Booking form", "Call notes", "Stop filming"] {
            #expect(try await !isMarked(other), "\(other)")
        }
    }

    @Test func aRowAnswersThePointer() async throws {
        let swatch = try await HoverTests.Pointing(Color.menuHover, width: 20, height: 20)
        defer { swatch.close() }
        let hover = try swatch.colour(10, 10)
        let shown = try await HoverTests.Pointing(
            FilmList(filmable: Self.filmable(), canStop: true, choose: { _ in }).background(Color.page), width: 300,
            height: 300)
        defer { shown.close() }
        let words = try await shown.find("Price page")
        // Well right of the words, on the row.
        let (x, y) = (CGFloat(260), words.midY)
        try await shown.away()
        #expect(try shown.colour(x, y) != hover)
        try await shown.settle(at: CGPoint(x: x, y: y)) { try shown.colour(x, y) == hover }
        #expect(try shown.colour(x, y) == hover)
    }

    // MARK: The pill

    private func pill(_ film: FilmState?, keeping: Bool = true, choose: @escaping () -> Void = {}) async throws -> Drawn {
        var live = MeetingPillTests.live()
        live.filming = keeping
        let view = MeetingPillView(live: live, actions: MeetingActions(), film: film, chooseFilm: choose)
        let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2_000, height: 2_000))
        let drawn = Drawn(view, width: size.width, height: size.height)
        try await drawn.read()
        return drawn
    }

    @Test func thePillsButtonOpensTheList() async throws {
        var opened = 0
        let drawn = try await pill(FilmState(target: .window, name: "Safari")) { opened += 1 }
        defer { drawn.close() }
        try drawn.click("Filming Safari")
        await eventually { opened == 1 }
        #expect(opened == 1)
        #expect(!drawn.shows("Choose"))
    }

    @Test func aBlackFilmIsSaidWithTheWayToChoose() async throws {
        var opened = 0
        let drawn = try await pill(FilmState(target: .window, name: "Safari", black: .windowClosed), keeping: false) {
            opened += 1
        }
        defer { drawn.close() }
        for words in ["Not filming", "The window was closed", "Choose", "Stop"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        try drawn.click("Choose")
        await eventually { opened == 1 }
        #expect(opened == 1)
    }

    @Test func withNothingKeptTheButtonDoesNotSayFilming() async throws {
        let drawn = try await pill(FilmState(target: .screen), keeping: false)
        defer { drawn.close() }
        #expect(drawn.shows("Full screen"))
        #expect(!drawn.shows("Filming"), "\(drawn.lines.map(\.text))")
    }

    @Test func withNothingToChooseThePillHasNoButton() async throws {
        let drawn = try await pill(nil, keeping: false)
        defer { drawn.close() }
        #expect(!drawn.shows("Filming"))
        #expect(!drawn.shows("screen"))
        #expect(drawn.shows("Stop"))
    }

    @Test func aLongAppNameDoesNotWidenThePillWithoutEnd() async throws {
        let short = try await pill(FilmState(target: .window, name: "Safari"))
        defer { short.close() }
        let long = try await pill(FilmState(target: .window, name: String(repeating: "Long Application Name ", count: 4)))
        defer { long.close() }
        #expect(long.window.frame.width < short.window.frame.width + 220, "\(long.window.frame.width)")
        #expect(long.shows("Stop"))
    }

    // MARK: The list's window by the pill

    /// Far off every screen: the pill would otherwise show on the one with the pointer.
    static let farAway = CGRect(x: -20_000, y: 200, width: 1_440, height: 900)

    private func recording(_ mac: Mac) -> (MeetingPillPanel, Library) {
        let library = Library()
        library.film = FilmState(target: .screen)
        var live = MeetingPillTests.live()
        live.filming = true
        library.live = live
        let pill = MeetingPillPanel(library: library, actions: MeetingActions(), film: mac.actions)
        pill.screenArea = { Self.farAway }
        return (pill, library)
    }

    @Test func thePillsListNeverTakesTheKeyboard() {
        let window = MeetingPillPanel(library: Library(), actions: MeetingActions()).list.window
        #expect(!window.canBecomeKey)
        #expect(!window.canBecomeMain)
        #expect(window.styleMask.contains(.nonactivatingPanel))
        #expect(window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @Test func theListOpensFromThePillAndGoesWithTheChoice() async {
        let mac = Mac()
        let (pill, _) = recording(mac)
        await eventually { pill.window.isVisible }
        #expect(!pill.list.window.isVisible)
        pill.toggleFilmList()
        await eventually { pill.list.window.isVisible }
        #expect(pill.list.window.isVisible)
        #expect(mac.read == 1)
        pill.chooser.choose(.stop)
        await eventually { !pill.list.window.isVisible }
        #expect(!pill.list.window.isVisible)
        #expect(mac.chosen == [.stop])
        pill.close()
    }

    @Test(arguments: ["the button again", "the meeting ends", "filming is switched off", "a click elsewhere"])
    func theListGoes(when what: String) async {
        let mac = Mac()
        let (pill, library) = recording(mac)
        await eventually { pill.window.isVisible }
        pill.toggleFilmList()
        await eventually { pill.list.window.isVisible }
        // A click on the list or on the pill is theirs to answer.
        pill.clicked(at: CGPoint(x: pill.list.window.frame.midX, y: pill.list.window.frame.midY))
        pill.clicked(at: CGPoint(x: pill.window.frame.midX, y: pill.window.frame.midY))
        await settle()
        #expect(pill.chooser.isOpen)
        switch what {
        case "the button again": pill.toggleFilmList()
        case "the meeting ends": library.live = nil
        case "filming is switched off": library.film = nil
        default: pill.clicked(at: CGPoint(x: -20_000, y: -20_000))
        }
        await eventually { !pill.list.window.isVisible }
        #expect(!pill.list.window.isVisible)
        #expect(!pill.chooser.isOpen)
        #expect(mac.chosen.isEmpty)
        pill.close()
    }

    /// On the real windows: over the middle of the film button, not of the pill.
    @Test(arguments: [PillPlacement.bottom, .top]) func theListOpensOverItsButton(placement: PillPlacement) async throws {
        let (pill, _) = recording(Mac())
        pill.update(placement: placement)
        await eventually { pill.window.isVisible }
        pill.toggleFilmList()
        await eventually { pill.list.window.isVisible }
        // Where the button's words are drawn in the pill's window.
        let content = try #require(pill.window.contentView)
        content.layoutSubtreeIfNeeded()
        let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: image)
        let lines = try await TextReader.read(try #require(image.cgImage))
        let words = try #require(lines.first { $0.0.contains("Filming") }, "\(lines.map(\.0))")
        // The line read may run on to "Stop": only where the words start is sure. The button begins 30 before them.
        let buttonStart = pill.window.frame.minX + words.1.minX * content.bounds.width - 30
        let middle = pill.window.frame.midX
        let card = pill.list.card
        #expect(card.midX > buttonStart + 40, "\(card.midX) \(buttonStart) \(middle)")
        #expect(card.midX < buttonStart + 110, "\(card.midX) \(buttonStart) \(middle)")
        let pillCard = pill.window.frame.insetBy(dx: Floating.margin, dy: Floating.margin)
        #expect(placement == .bottom ? card.minY > pillCard.maxY : card.maxY < pillCard.minY)
        pill.close()
    }

    /// A pill with a second line is taller: the list stands past it all the same, however tall it is.
    @Test(arguments: [PillPlacement.bottom, .top], [false, true])
    func theListNeverLiesOverThePill(placement: PillPlacement, growsUnderTheList: Bool) async {
        let black = FilmState(target: .window, name: "Safari", black: .windowClosed)
        let (pill, library) = recording(Mac())
        defer { pill.close() }
        if !growsUnderTheList { library.film = black }
        pill.update(placement: placement)
        await eventually { pill.window.isVisible }
        func pillCard() -> CGRect { pill.window.frame.insetBy(dx: Floating.margin, dy: Floating.margin) }
        func gap() -> CGFloat {
            placement == .bottom ? pill.list.card.minY - pillCard().maxY : pillCard().minY - pill.list.card.maxY
        }
        if !growsUnderTheList { await eventually { pillCard().height > PillView.height + 20 } }
        pill.toggleFilmList()
        await eventually { pill.list.window.isVisible }
        if growsUnderTheList {
            library.film = black
            await eventually { pillCard().height > PillView.height + 20 }
        }
        await eventually { gap() == 8 }
        #expect(gap() == 8, "\(pillCard()) \(pill.list.card)")
        // And back to one line.
        library.film = FilmState(target: .window, name: "Safari")
        await eventually { pillCard().height < PillView.height + 10 && gap() == 8 }
        #expect(gap() == 8, "\(pillCard()) \(pill.list.card)")
    }

    @Test func theLineAndChooseGoWhenTheWindowIsBack() async {
        let (pill, library) = recording(Mac())
        library.film = FilmState(target: .window, name: "Safari", black: .windowHidden)
        await eventually { pill.window.isVisible }
        let plain = PillView.height + 2 * Floating.margin
        await eventually { pill.window.frame.height > plain + 20 }
        #expect(pill.window.frame.height > plain + 20, "\(pill.window.frame.height)")
        library.film = FilmState(target: .window, name: "Safari")
        await eventually { pill.window.frame.height < plain + 10 }
        #expect(pill.window.frame.height < plain + 10, "\(pill.window.frame.height)")
        pill.close()
    }

    @Test(arguments: [PillPlacement.bottom, .top])
    func theListStandsByTheButtonAndOnTheScreen(placement: PillPlacement) {
        let area = CGRect(x: -1_440, y: 100, width: 1_440, height: 900)
        let y = placement == .bottom ? area.minY + 60 : area.maxY - 90
        let size = CGSize(width: 312, height: 420)
        for x in [area.midX, area.minX + 4, area.maxX - 80] {
            let button = CGRect(x: x, y: y, width: 70, height: 28)
            let pill = CGRect(x: x - 100, y: y - 9, width: 420, height: 46)
            let card = CGRect(
                origin: FilmListPanel.origin(size: size, by: button, past: pill, in: area, placement: placement), size: size)
            #expect(area.contains(card), "\(card)")
            #expect(placement == .bottom ? card.minY > pill.maxY : card.maxY < pill.minY)
            if x == area.midX { #expect(abs(card.midX - button.midX) < 1) }
        }
    }

    // MARK: The menu bar panel

    private func panel(_ mac: Mac, _ film: FilmState?, recording: Bool = false) async throws -> (Drawn, PanelPlace, Library) {
        let library = Library()
        library.film = film
        if recording {
            var live = MeetingPillTests.live()
            live.filming = true
            library.live = live
        }
        let place = PanelPlace(film: mac.actions)
        place.isShown = true
        let view = PanelView(model: AppModel(), pages: Set(Page.allCases), library: library, place: place)
        let drawn = Drawn(view, width: PanelView.width, height: 640)
        try await drawn.read()
        return (drawn, place, library)
    }

    @Test(arguments: [false, true]) func thePanelSaysWhatWillBeOrIsFilmed(recording: Bool) async throws {
        let film = FilmState(target: .screen, name: recording ? "Built-in screen" : nil)
        let (drawn, _, _) = try await panel(Mac(), film, recording: recording)
        defer { drawn.close() }
        #expect(drawn.shows(recording ? "Filming" : "Film"), "\(drawn.lines.map(\.text))")
        #expect(drawn.shows(recording ? "Built-in screen" : "Full screen"))
        #expect(drawn.shows("Filming") == recording)
    }

    @Test func withNothingToChooseThePanelHasNoRow() async throws {
        let (drawn, _, _) = try await panel(Mac(), nil)
        defer { drawn.close() }
        #expect(drawn.shows("Record meeting"))
        #expect(!drawn.shows("Full screen"), "\(drawn.lines.map(\.text))")
    }

    @Test(arguments: [false, true]) func theRowOpensTheListInThePanel(recording: Bool) async throws {
        let mac = Mac()
        let (drawn, place, _) = try await panel(mac, FilmState(target: .screen), recording: recording)
        defer { drawn.close() }
        try drawn.click("Full screen")
        try await drawn.read(until: "Price page")
        #expect(place.film.isOpen)
        #expect(mac.read == 1)
        #expect(drawn.shows("What to film"), "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("Stop filming") == recording)
        try drawn.click("Studio Display")
        await eventually { !mac.chosen.isEmpty }
        #expect(mac.chosen == [.screen(2)])
        #expect(!place.film.isOpen)
        try await drawn.read(until: "Record meeting")
        #expect(!drawn.shows("Price page"))
    }

    @Test func theListGoesBackWithItsArrow() async throws {
        let mac = Mac()
        let (drawn, place, _) = try await panel(mac, FilmState(target: .screen))
        defer { drawn.close() }
        try drawn.click("Full screen")
        try await drawn.read(until: "What to film")
        let title = try #require(drawn.lines.first { $0.text.contains("What to film") })
        // The arrow stands left of the words.
        try drawn.click(at: CGPoint(x: 26, y: title.at.y))
        await eventually { !place.film.isOpen }
        #expect(!place.film.isOpen)
        #expect(mac.chosen.isEmpty)
    }

    /// Closing the panel starts it over. Its menu bar item isn't made here: it would show on the Mac.
    @Test func aClosedPanelForgetsTheList() throws {
        let place = PanelPlace(film: Mac().actions)
        place.film.open()
        place.showsSettings = true
        place.startOver()
        #expect(!place.film.isOpen)
        #expect(!place.showsSettings)
        let source = try NoticeTests.source("Sources/Screens/MenuBar/StatusItem.swift")
        let close = try #require(source.components(separatedBy: "func closePanel()").dropFirst().first)
        #expect(try #require(close.components(separatedBy: "\n    }\n").first).contains("place.startOver()"))
    }

    // MARK: The pointer

    /// The fill under the pointer on the pill's button and the panel's row, and the hand on each new button.
    @Test func thePillsButtonAndThePanelsRowAnswerThePointer() async throws {
        func changes(_ view: some View, width: CGFloat, height: CGFloat, at words: String) async throws -> Bool {
            let shown = try await HoverTests.Pointing(view, width: width, height: height)
            defer { shown.close() }
            let box = try await shown.find(words)
            try await shown.away()
            let before = try shown.pixels()
            try await shown.settle(at: CGPoint(x: box.midX, y: box.midY)) { try shown.pixels() != before }
            return try shown.pixels() != before
        }
        var live = MeetingPillTests.live()
        live.filming = true
        let pill = MeetingPillView(live: live, actions: MeetingActions(), film: FilmState(target: .screen))
        #expect(try await changes(pill, width: 520, height: 60, at: "Filming screen"), "the pill's button")
        let library = Library()
        library.film = FilmState(target: .screen)
        let panel = PanelView(model: AppModel(), pages: Set(Page.allCases), library: library)
        #expect(try await changes(panel, width: PanelView.width, height: 400, at: "Full screen"), "the panel's row")
        for (file, buttons) in [("Sources/Screens/Parts/FilmList.swift", 1)] {
            let source = try NoticeTests.source(file)
            #expect(source.components(separatedBy: "return Button").count - 1 == buttons)
            #expect(source.components(separatedBy: ".buttonStyle(.bare)").count - 1 == buttons)
        }
        let panelSource = try NoticeTests.source("Sources/Screens/MenuBar/PanelView.swift")
        let row = try #require(panelSource.components(separatedBy: "private var filmRow").dropFirst().first)
        #expect(try #require(row.components(separatedBy: "\n    }\n").first).contains(".buttonStyle(.bare)"))
        let pillSource = try NoticeTests.source("Sources/Screens/Pill/MeetingPill.swift")
        let button = try #require(pillSource.components(separatedBy: "private func filmButton").dropFirst().first)
        #expect(try #require(button.components(separatedBy: "\n    }\n").first).contains(".buttonStyle(.bare)"))
    }

    // MARK: Pictures to look at

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), arguments: [false, true])
    func drawTheChoosing(dark: Bool) async throws {
        func pill(_ film: FilmState, keeping: Bool = true) -> some View {
            var live = MeetingPillTests.live()
            live.filming = keeping
            return MeetingPillView(live: live, actions: MeetingActions(), film: film)
        }
        func captioned(_ words: String, _ view: some View) -> some View {
            VStack(spacing: 8) {
                Text(words).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.sub)
                view
            }
        }
        func card(_ filmable: Filmable) -> some View {
            FilmList(filmable: filmable, canStop: true, choose: { _ in })
                .padding(6).frame(width: FilmListPanel.width)
                .background {
                    RoundedRectangle(cornerRadius: 16).fill(Color.page).shadow(color: .black.opacity(0.25), radius: 14, y: 8)
                }
                .environment(\.colorScheme, .light)
        }
        func keep(_ name: String, _ view: some View, width: CGFloat) async throws {
            let page = view.padding(30).frame(width: width).background(Color(white: 0.85))
            let height = NSHostingController(rootView: page).sizeThatFits(in: CGSize(width: width, height: 4_000)).height
            let drawn = Drawn(page, width: width, height: height)
            defer { drawn.close() }
            drawn.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            try await drawn.settle()
            try drawn.keep(name + (dark ? "-dark" : ""))
        }
        try await keep(
            "4-pill",
            VStack(spacing: 22) {
                captioned("The whole screen", pill(FilmState(target: .screen)))
                captioned("With two screens it names the one", pill(FilmState(target: .screen, name: "Studio Display")))
                captioned("One app's window", pill(FilmState(target: .window, name: "Safari")))
                captioned("A dictation holds the picture: nothing is kept just now", pill(FilmState(target: .screen), keeping: false))
                captioned("After \"Stop filming\"", pill(FilmState(target: .nothing), keeping: false))
            }, width: 660)
        var many = Self.filmable(titles: ["Price page", "Booking form, the longer version for the new site and the old one"])
        many.apps.append(FilmApp(id: 12, name: "Zoom", windows: [FilmWindow(id: 300, title: "Zoom Meeting")]))
        var long = Self.filmable(titles: (1...30).map { "Made up page \($0)" })
        long.chosen = .window(102)
        // The pill's window and the list's, far off the screen, put together as their frames stand.
        let real = Mac()
        real.filmable = many
        let (panels, shared) = recording(real)
        shared.film = FilmState(target: .screen, name: "Built-in screen")
        await eventually { panels.window.isVisible }
        panels.toggleFilmList()
        await eventually { panels.list.window.isVisible }
        try await Task.sleep(for: .milliseconds(500))
        let both = panels.window.frame.union(panels.list.window.frame)
        let shots = try [panels.window, panels.list.window].map { window in
            let view = try #require(window.contentView)
            view.layoutSubtreeIfNeeded()
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return (try #require(image.cgImage), window.frame.offsetBy(dx: -both.minX, dy: -both.minY))
        }
        panels.close()
        let together = NSImage(size: both.size, flipped: false) { _ in
            for (image, frame) in shots { NSImage(cgImage: image, size: frame.size).draw(in: frame) }
            return true
        }
        try await keep(
            "5-list",
            HStack(alignment: .bottom, spacing: 30) {
                captioned("Open, over its button", Image(nsImage: together))
                captioned("More than fit: it scrolls", card(long))
            }, width: 960)
        let film = Mac()
        film.filmable = many
        func panel(_ recording: Bool, open: Bool) async -> some View {
            let library = Library()
            library.film = FilmState(target: .screen, name: recording ? "Built-in screen" : nil)
            if recording {
                var live = MeetingPillTests.live()
                live.filming = true
                library.live = live
            }
            let model = MadeUp.model()
            let place = PanelPlace(film: film.actions)
            if open {
                place.film.open()
                await eventually { place.film.filmable != nil }
            }
            return PanelView(model: model, pages: Set(Page.allCases), library: library, place: place)
                .clipShape(.rect(cornerRadius: 24))
        }
        let before = await panel(false, open: false)
        let during = await panel(true, open: false)
        let list = await panel(true, open: true)
        try await keep(
            "6-panel",
            HStack(alignment: .top, spacing: 26) {
                captioned("Before a meeting", before)
                captioned("While it records", during)
                captioned("After a click on that row", list)
            }, width: 1_160)
        try await keep(
            "7-black",
            VStack(spacing: 18) {
                ForEach(
                    [
                        FilmBlack.windowClosed, .windowHidden, .screenUnplugged, .chooseWindow, .stoppedByMacOS,
                        .refused, .failed,
                    ], id: \.self
                ) { black in
                    pill(FilmState(target: .window, name: "Safari", black: black), keeping: false)
                }
            }, width: 620)
    }
}
