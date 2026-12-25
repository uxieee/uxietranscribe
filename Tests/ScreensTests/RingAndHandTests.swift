import AppKit
import Contracts
import Speech
import Storage
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct RingAndHandTests {
    private func main(_ page: Page = .home) throws -> (MainWindow, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases))
        main.place.page = page
        return (main, {
            main.window.close()
            clean()
        })
    }

    private func key(_ code: UInt16, _ characters: String, _ window: NSWindow) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    private func click(_ window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: CGPoint(x: 2, y: 2), modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }

    /// In the main window, the menu bar window and the setup.
    @Test func noRingUntilAKeyMovesAndNoneAfterAClick() throws {
        let (main, done) = try main()
        defer { done() }
        let item = StatusItem(model: AppModel(), open: { _ in }, fix: { _ in }, stop: {})
        defer { NSStatusBar.system.removeStatusItem(item.item) }
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let checks = SetupChecks(
            microphone: { .notAsked }, keyAccess: { KeyAccess(canPost: false, keyArrived: false) },
            model: { .absent }, tryIt: { false })
        let setup = SetupWindow(
            flow: SetupFlow(checks: checks, defaults: MemoryDefaults()), actions: SetupActions(), settings: settings,
            microphones: { [] })
        for (name, window, ring) in [
            ("main", main.window, try #require(main.window as? RingWindow).ring),
            ("panel", item.panel, try #require(item.panel as? MenuPanel).ring),
            ("setup", setup.window, try #require(setup.window as? RingWindow).ring),
        ] {
            #expect(!ring.shows, "\(name)")
            window.sendEvent(try key(48, "\t", window))
            #expect(ring.shows, "\(name): Tab")
            try click(window)
            #expect(!ring.shows, "\(name): click")
            window.sendEvent(try key(125, "\u{F701}", window))
            #expect(ring.shows, "\(name): arrow")
            ring.reset()
            #expect(!ring.shows, "\(name): opened again")
        }
    }

    /// The first Tab is on the bar's first control, the second on the next: Space says which.
    @Test(.keyWindow, .enabled(if: NSApplication.shared.isFullKeyboardAccessEnabled), arguments: [1, 2])
    func tabStartsAtTheFirstControl(presses: Int) async throws {
        let (main, done) = try main(.settings)
        defer { done() }
        // A test's window gets the keyboard only in an app that may be active, and after a small panel has taken it.
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let opener = Opener(
            contentRect: CGRect(x: 40, y: 40, width: 2, height: 2), styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        opener.isReleasedWhenClosed = false
        opener.alphaValue = 0.01
        defer { opener.close() }
        opener.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        main.show(.settings)
        await eventually { main.window.isKeyWindow }
        // Without the keyboard the keys below go nowhere and say nothing.
        try #require(main.window.isKeyWindow)
        try await Task.sleep(for: .milliseconds(500))
        for _ in 0..<presses {
            NSApp.sendEvent(try key(48, "\t", main.window))
            try await Task.sleep(for: .milliseconds(200))
        }
        NSApp.sendEvent(try key(49, " ", main.window))
        NSApp.sendEvent(
            try #require(
                NSEvent.keyEvent(
                    with: .keyUp, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: main.window.windowNumber, context: nil, characters: " ",
                    charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)))
        let expected = presses == 1 ? Page.home : .meetings
        await eventually { main.page == expected }
        #expect(main.page == expected)
    }

    /// A button without the hand would be one of SwiftUI's own, or a style that forgot it.
    @Test func everyButtonShowsAHand() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        var styles = 0
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains(".buttonStyle(.plain)"), "\(file.lastPathComponent)")
            #expect(!source.contains(".buttonStyle(.borderless)"), "\(file.lastPathComponent)")
            let own = source.components(separatedBy: ": ButtonStyle {").count - 1
            styles += own
            // `SwitchStyle` and other toggle styles hold a `.bare` button.
            #expect(source.components(separatedBy: ".clickable(").count - 1 >= own, "\(file.lastPathComponent)")
        }
        #expect(styles >= 6)
    }

    /// The app sets itself light at launch (`AppDelegate`): every window it opens is then light.
    @Test(.keyWindow) func everyWindowIsLightAfterLaunch() throws {
        let before = NSApp?.appearance
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer { NSApplication.shared.appearance = before }
        NSApplication.shared.appearance = NSAppearance(named: .aqua)
        let (main, done) = try main()
        defer { done() }
        let item = StatusItem(model: AppModel(), open: { _ in }, fix: { _ in }, stop: {})
        defer { NSStatusBar.system.removeStatusItem(item.item) }
        let pill = PillPanel(model: AppModel())
        let meeting = MeetingPillPanel(library: Library(), actions: MeetingActions())
        // One nobody set up, as an alert, a popover or a save window is.
        let other = NSPanel(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        for (name, window) in [
            ("main", main.window), ("panel", item.panel), ("pill", pill.window), ("meeting pill", meeting.window),
            ("any other", other),
        ] {
            #expect(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua, "\(name)")
        }
        #expect(NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua, "menus")
    }

    /// Also with macOS set to always show them.
    @Test(arguments: [Page.home, .models, .settings])
    func noScrollTrackLiesInACard(page: Page) async throws {
        let (main, done) = try main(page)
        defer { done() }
        main.window.setContentSize(CGSize(width: 820, height: 560))
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        try await Task.sleep(for: .milliseconds(600))
        let scrolls = drawn.find(NSScrollView.self)
        #expect(!scrolls.isEmpty)
        for scroll in scrolls { #expect(scroll.scrollerStyle == .overlay) }
    }

    /// macOS's own spinners and bars turn grey in a window that is behind; ours are drawn in ink. And every
    /// scroll view asks for the thin bar.
    @Test func noGreyControlsAndNoTracks() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("ProgressView("), "\(file.lastPathComponent)")
            if file.lastPathComponent == "ThinScrollBars.swift" { continue }
            let views = source.components(separatedBy: "ScrollView {").count - 1
                + source.components(separatedBy: "ScrollView(").count - 1
                - (source.components(separatedBy: "NSScrollView(").count - 1)
                - (source.components(separatedBy: "NSScrollView {").count - 1)
            #expect(source.components(separatedBy: ".thinScrollBars()").count - 1 >= views, "\(file.lastPathComponent)")
        }
    }

    /// With scroll bars that always show, the bar took room and the page jumped sideways as a text opened.
    @Test func nothingMovesSidewaysWhenATextOpens() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let long = PagesTests.text(String(repeating: "A made-up sentence that goes on. ", count: 60))
        let model = AppModel()
        let history = HistoryModel(store: PagesTests.FakeStore([long], .none), app: model)
        let drawn = Drawn(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 820, height: 560)
        defer { drawn.close() }
        try await drawn.read(until: "Last 5 texts")
        try await drawn.settle()
        let before = try #require(drawn.lines.first { $0.text.contains("Last 5 texts") }).at.x
        history.toggle(long.id)
        try await drawn.read(until: "made-up sentence that goes on")
        try await drawn.settle()
        let after = try #require(drawn.lines.first { $0.text.contains("Last 5 texts") }, "\(drawn.lines.map(\.text))").at.x
        #expect(abs(after - before) < 2, "\(before) \(after)")
        for scroll in drawn.find(NSScrollView.self) { #expect(scroll.scrollerStyle == .overlay) }
    }

    /// A popover is macOS's frosted grey unless told otherwise.
    @Test func everyPopoverIsWhiteAndSolid() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            let popovers = source.components(separatedBy: ".popover(").count - 1
            #expect(
                source.components(separatedBy: ".presentationBackground(Color.page)").count - 1 >= popovers,
                "\(file.lastPathComponent)")
        }
    }
}

private final class Opener: NSPanel { override var canBecomeKey: Bool { true } }
