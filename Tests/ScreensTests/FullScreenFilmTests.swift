import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens
@testable import Speech

/// What is in the full screen window, and the window of the app that opens it. macOS is stood in for, and every
/// window stands far off every screen.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct FullScreenFilmTests {
    @MainActor private final class Asked {
        var played = 0
        var jumps: [Double] = []
        var exits = 0
        var toggled = 0
        var gone = false
        let player = MeetingPlayer()

        var watching: Watching {
            Watching(
                player: player,
                subtitles: [Subtitle(start: 0, end: 4, side: .them, speaker: 1, text: "The price page first.")],
                names: [1: SpeakerName(name: "Maya", person: nil, isGuess: false)], isFile: false, showsSubtitles: true,
                toggleSubtitles: { [self] in toggled += 1 }, play: { [self] in played += 1 }, jump: { [self] in jumps.append($0) }, enter: {})
        }
    }

    @Test func theControlsAndThePointerGoAndComeBackAtAMove() async {
        var hidden = 0
        let stillness = FilmStillness(after: .milliseconds(20)) { hidden += 1 }
        stillness.pointer(at: CGPoint(x: 10, y: 10))
        #expect(!stillness.isHidden)
        await stillness.wait()
        #expect(stillness.isHidden && hidden == 1)
        // The same place again is no move.
        let stirs = stillness.stirs
        stillness.pointer(at: CGPoint(x: 10, y: 10))
        #expect(stillness.isHidden && stillness.stirs == stirs)
        stillness.pointer(at: CGPoint(x: 11, y: 10))
        #expect(!stillness.isHidden && stillness.stirs > stirs)
    }

    @Test func nothingGoesWhileThePointerRestsOnAControl() async {
        var hidden = 0
        let stillness = FilmStillness(after: .milliseconds(20)) { hidden += 1 }
        stillness.pointer(at: CGPoint(x: 10, y: 10))
        stillness.isOnControls = true
        await stillness.wait()
        #expect(!stillness.isHidden && hidden == 0)
        // Off them again, the wait starts over, also when the pointer went to the other display.
        let stirs = stillness.stirs
        stillness.isOnControls = false
        #expect(stillness.stirs > stirs)
        stillness.pointer(at: nil)
        await stillness.wait()
        #expect(stillness.isHidden)
        #expect(hidden == 0, "never the pointer on the other display")
    }

    @Test func nothingGoesWhileSomethingInTheBarHasTheKeyboard() async {
        var hidden = 0
        let stillness = FilmStillness(after: .milliseconds(20)) { hidden += 1 }
        stillness.pointer(at: CGPoint(x: 10, y: 10))
        for held in [FilmStillness.Keyboard.line, .button] {
            stillness.keyboard = held
            await stillness.wait()
            #expect(!stillness.isHidden && hidden == 0, "\(held)")
        }
        stillness.keyboard = .nowhere
        await stillness.wait()
        #expect(stillness.isHidden && hidden == 1)
    }

    @Test func spaceAndTheArrowsPlayAndMove() {
        let asked = Asked()
        asked.player.prepare(seconds: 60)
        asked.player.seek(to: 20)
        #expect(FullScreenFilm.press(49, asked.watching))
        #expect(asked.played == 1)
        #expect(FullScreenFilm.press(123, asked.watching))
        #expect(FullScreenFilm.press(124, asked.watching))
        #expect(asked.jumps == [15, 25])
        #expect(!FullScreenFilm.press(0, asked.watching))
        // Space is macOS's where a button has the keyboard, to press it; on the line it plays.
        #expect(!FullScreenFilm.press(49, asked.watching, keyboard: .button))
        #expect(FullScreenFilm.press(49, asked.watching, keyboard: .line))
        #expect(asked.played == 2)
    }

    private func drawn(_ asked: Asked, _ stillness: FilmStillness) async throws -> Drawn {
        let drawn = Drawn(
            FullScreenFilm(
                film: { [asked] in asked.gone ? nil : asked.watching }, exit: { asked.exits += 1 },
                stillness: stillness),
            width: 1_200, height: 675)
        try await drawn.read()
        return drawn
    }

    @Test func theScreenHasTheControlsAndWhatIsSaid() async throws {
        let asked = Asked()
        asked.player.prepare(seconds: 1_080)
        let drawn = try await drawn(asked, FilmStillness(after: .seconds(60)) {})
        defer { drawn.close() }
        #expect(drawn.shows("The price page first."), "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("18:00"))
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let found = WatchingTests.buttons(try #require(drawn.window.contentView))
        for name in ["Play", "Subtitles off", "Exit full screen"] {
            #expect(found.contains { $0.name == name }, "\(found.map(\.name))")
        }
        found.first { $0.name == "Exit full screen" }?.press()
        await eventually { asked.exits == 1 }
        #expect(asked.exits == 1)
    }

    /// The pointer is on the film nearly all the time there: nothing is laid over the picture for it.
    @Test func thePointerOnTheFilmDoesNotWashItOut() async throws {
        let asked = Asked()
        let stillness = FilmStillness(after: .seconds(60)) {}
        let shown = try await HoverTests.Pointing(
            FullScreenFilm(film: { [asked] in asked.watching }, exit: {}, stillness: stillness), width: 800, height: 450)
        defer { shown.close() }
        let resting = try shown.colour(40, 40)
        try await shown.point(400, 200)
        #expect(try shown.colour(40, 40) == resting, "\(String(resting, radix: 16))")
    }

    @Test func aFilmThatIsGoneEndsIt() async throws {
        let asked = Asked()
        asked.gone = true
        let drawn = try await drawn(asked, FilmStillness(after: .seconds(60)) {})
        defer { drawn.close() }
        await eventually { asked.exits > 0 }
        #expect(asked.exits > 0)
    }

    // MARK: The keyboard

    /// The real window with the keyboard, far off the screen. A test's window gets the keyboard only in an app that
    /// may be active, and after a small panel has taken it.
    @MainActor private final class Typed {
        let asked = Asked()
        let mac = FullScreenTests.Mac()
        let full: FullScreen
        let stillness: FilmStillness
        private let apps: NSWindow
        private let opener: Opener

        init(after: Duration = .seconds(60)) async throws {
            _ = NSApplication.shared.setActivationPolicy(.accessory)
            opener = Opener(
                contentRect: CGRect(x: 40, y: 40, width: 2, height: 2), styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: false)
            opener.isReleasedWhenClosed = false
            opener.alphaValue = 0.01
            opener.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            stillness = FilmStillness(after: after) {}
            full = FullScreen(system: mac.system)
            apps = NSWindow(
                contentRect: CGRect(x: -20_000, y: 200, width: 400, height: 300), styleMask: .borderless,
                backing: .buffered, defer: true)
            apps.isReleasedWhenClosed = false
            asked.player.prepare(seconds: 60)
            full.open(
                FullScreenFilm(
                    film: { [asked] in asked.watching }, exit: { [asked] in asked.exits += 1 }, stillness: stillness),
                over: apps
            ) { [asked, stillness] in FullScreenFilm.press($0, asked.watching, keyboard: stillness.keyboard) }
            let window = try #require(full.window)
            window.makeKey()
            await eventually { window.isKeyWindow }
            // Without the keyboard the keys below go nowhere and say nothing.
            try #require(window.isKeyWindow)
            try await Task.sleep(for: .milliseconds(500))
        }

        var ringShows: Bool { (full.window as? RingWindow)?.ring.shows == true }

        func press(_ code: UInt16, _ characters: String) async throws {
            let window = try #require(full.window)
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.sendEvent(
                    try #require(
                        NSEvent.keyEvent(
                            with: type, location: .zero, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, characters: characters, charactersIgnoringModifiers: characters,
                            isARepeat: false, keyCode: code)))
            }
            try await Task.sleep(for: .milliseconds(200))
        }

        func tab(_ times: Int) async throws { for _ in 0..<times { try await press(48, "\t") } }
        func space() async throws { try await press(49, " ") }

        /// A click on the black at the top left, clear of the bar.
        func click() async throws {
            let window = try #require(full.window)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(
                    try #require(
                        NSEvent.mouseEvent(
                            with: type, location: CGPoint(x: 40, y: window.frame.height - 40), modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(200))
        }

        /// What one press of Space did.
        var done: [Int] { [asked.played, asked.toggled, asked.exits] }

        func close() {
            full.close()
            opener.close()
        }
    }

    private final class Opener: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    /// Play, the line, subtitles, the way back, and round again. What has the ring is what Space presses; the line is
    /// no button, so there it plays.
    @Test(
        .keyWindow, .enabled(if: NSApplication.shared.isFullKeyboardAccessEnabled),
        arguments: [(0, [1, 0, 0]), (1, [1, 0, 0]), (2, [1, 0, 0]), (3, [0, 1, 0]), (4, [0, 0, 1]), (5, [1, 0, 0])])
    func tabGoesThroughTheBarAndSpacePressesWhatHasTheRing(presses: Int, done: [Int]) async throws {
        let typed = try await Typed()
        defer { typed.close() }
        #expect(!typed.ringShows, "nothing has a ring as it opens")
        try await typed.tab(presses)
        #expect(typed.ringShows == (presses > 0))
        try await typed.space()
        #expect(typed.done == done, "after \(presses) of Tab")
    }

    @Test(.keyWindow, .enabled(if: NSApplication.shared.isFullKeyboardAccessEnabled))
    func aClickTakesTheRingAndSpacePlaysAgain() async throws {
        let typed = try await Typed()
        defer { typed.close() }
        try await typed.tab(3)
        #expect(typed.ringShows)
        try await typed.click()
        #expect(!typed.ringShows)
        let before = typed.asked.played
        try await typed.space()
        #expect(typed.done == [before + 1, 0, 0])
    }

    /// The arrows move in the film: they bring no ring, which would hold the bar on the screen.
    @Test(.keyWindow) func theArrowsMoveInTheFilmAndBringNoRing() async throws {
        let typed = try await Typed()
        defer { typed.close() }
        try await typed.press(124, "\u{F703}")
        try await typed.press(123, "\u{F702}")
        #expect(typed.asked.jumps == [5, -5])
        #expect(!typed.ringShows)
    }

    @Test(.keyWindow, .enabled(if: NSApplication.shared.isFullKeyboardAccessEnabled), arguments: [0, 1, 2, 3, 4])
    func escapeAlwaysGoesBack(presses: Int) async throws {
        let typed = try await Typed()
        defer { typed.close() }
        try await typed.tab(presses)
        try await typed.press(53, "\u{1B}")
        #expect(!typed.full.isUp)
    }

    @Test(.keyWindow, .enabled(if: NSApplication.shared.isFullKeyboardAccessEnabled))
    func theBarStaysWhileSomethingInItHasTheKeyboard() async throws {
        let typed = try await Typed(after: .milliseconds(300))
        defer { typed.close() }
        await eventually { typed.stillness.isHidden }
        try await typed.tab(3)
        try await Task.sleep(for: .seconds(1))
        #expect(!typed.stillness.isHidden)
        // Without the ring nothing holds it any more.
        try await typed.click()
        await eventually { typed.stillness.isHidden }
        #expect(typed.stillness.isHidden)
    }

    // MARK: From the app's window

    /// The app's window on Files with a kept video, far off the screen.
    @MainActor private final class Shown {
        let mac = FullScreenTests.Mac()
        let full: FullScreen
        let main: MainWindow
        let library = Library()
        let dictation = AppModel()
        let file: FileText
        let drawn: Drawn
        private let folder: URL
        private let clean: () -> Void

        init() async throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "uxie-full-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let film = try await FilesVideoTests.film(in: folder)
            file = FilesVideoTests.file()
            library.files = [file]
            library.videos[file.id] = FilesVideoTests.video(.kept, copy: film)
            let (settings, clean) = try PagesTests.settings()
            self.clean = clean
            full = FullScreen(system: mac.system)
            main = MainWindow(
                model: dictation, store: nil, models: .init(root: folder), settings: settings, microphones: { [] },
                pages: Set(Page.allCases), library: library)
            main.fullScreen = full
            main.files.player.player.isMuted = true
            main.place.page = .files
            main.window.setContentSize(CGSize(width: 1_080, height: 700))
            // A titled window put far off the screen is moved back onto one as it comes to the front.
            main.window.styleMask = .borderless
            drawn = Drawn(main.window)
        }

        var player: MeetingPlayer { main.files.player }

        /// The pictures that show the film in a window.
        func pictures(in window: NSWindow?) -> Int {
            func count(_ view: NSView) -> Int {
                let own = (view as? PictureView)?.layerPlayer === player.player ? 1 : 0
                return view.subviews.reduce(own) { $0 + count($1) }
            }
            return window?.contentView.map(count) ?? 0
        }

        func enter() async {
            await eventually { player.hasPicture && pictures(in: main.window) == 1 }
            main.files.watching(file).enter()
        }

        func key(_ code: UInt16) throws {
            let window = try #require(full.window)
            let event = try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                    context: nil, characters: code == 49 ? " " : "", charactersIgnoringModifiers: code == 49 ? " " : "",
                    isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }

        func close() {
            full.close()
            drawn.close()
            clean()
            try? FileManager.default.removeItem(at: folder)
        }
    }

    @Test func fullScreenTakesTheFilmAndGivesItBack() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        await shown.enter()
        #expect(shown.full.isUp)
        // Only the newest picture of a player is drawn, so the page lets go of its own and makes one afterwards.
        await eventually { shown.pictures(in: shown.full.window) == 1 && shown.pictures(in: shown.main.window) == 0 }
        #expect(shown.pictures(in: shown.full.window) == 1)
        #expect(shown.pictures(in: shown.main.window) == 0)
        try shown.key(49)
        #expect(shown.player.isPlaying)
        // Escape.
        try shown.key(53)
        #expect(!shown.full.isUp)
        #expect(shown.player.isPlaying, "playing or paused as it was")
        await eventually { shown.pictures(in: shown.main.window) == 1 }
        #expect(shown.pictures(in: shown.main.window) == 1)
    }

    @Test(arguments: ["another page", "the window shown", "the film deleted"])
    func thePageComesBack(_ way: String) async throws {
        let shown = try await Shown()
        defer { shown.close() }
        await shown.enter()
        #expect(shown.full.isUp)
        await eventually { shown.pictures(in: shown.full.window) == 1 }
        switch way {
        case "another page": shown.main.place.page = .settings
        case "the window shown": shown.main.show()
        default: shown.library.files = []
        }
        await eventually { !shown.full.isUp }
        #expect(!shown.full.isUp)
        #expect(!shown.player.isInFullScreen)
        #expect(shown.mac.inForce == [])
    }

    /// Full screen covers the page; what stops the sound there stops it here too.
    @Test(arguments: ["a dictation", "a new recording", "the window closed", "the text deleted"])
    func playbackStopsFromFullScreenToo(_ what: String) async throws {
        let shown = try await Shown()
        defer { shown.close() }
        await shown.enter()
        await eventually { shown.pictures(in: shown.full.window) == 1 }
        try shown.key(49)
        #expect(shown.player.isPlaying)
        switch what {
        case "a dictation": shown.dictation.isRecording = true
        case "a new recording": shown.library.live = MeetingPillTests.live()
        case "the window closed":
            NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: shown.main.window)
        default: shown.library.files = []
        }
        await eventually { !shown.player.isPlaying && shown.player.player.rate == 0 }
        #expect(!shown.player.isPlaying)
        #expect(shown.player.player.rate == 0)
    }
}
