import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.keyWindow, .timeLimit(.minutes(5))) struct PanelTests {
    final class Calls {
        var opened: [Page?] = []
        var fixed: [AppModel.Problem] = []
        var stops = 0
    }

    func statusItem(_ model: AppModel, _ calls: Calls) -> StatusItem {
        StatusItem(
            model: model, open: { calls.opened.append($0) }, fix: { calls.fixed.append($0) },
            stop: { calls.stops += 1 })
    }

    /// Sends what the button sends. `performClick` can stop the main run loop, which ends the
    /// whole test run early with exit code 0.
    func click(_ button: NSStatusBarButton) {
        _ = button.sendAction(button.action, to: button.target)
    }

    func remove(_ item: StatusItem) {
        item.panel.orderOut(nil)
        NSStatusBar.system.removeStatusItem(item.item)
    }

    static func sample(_ text: String = "Made-up text", minutesAgo: Double = 0) -> Dictation {
        Dictation(id: UUID(), createdAt: Date(timeIntervalSinceNow: -60 * minutesAgo), seconds: 3, words: 2, text: text)
    }

    static func week(_ counts: [Int]) -> StatsReport {
        let today = Calendar.current.startOfDay(for: Date())
        let days = counts.enumerated().map { offset, count in
            (day: Calendar.current.date(byAdding: .day, value: offset - 6, to: today)!, dictations: count, words: count * 60)
        }
        return StatsReport(
            wordsToday: 12_084, wordsThisWeek: 42_749, wordsTotal: 439_250, secondsTotal: 205_000, lastSevenDays: days)
    }

    /// With macOS in dark mode the panel's edge and its lists stay light.
    @Test(.keyWindow) func thePanelIsAlwaysLight() {
        let before = NSApp?.appearance
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer { NSApplication.shared.appearance = before }
        let item = statusItem(AppModel(), Calls())
        defer { remove(item) }
        #expect(item.panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua)
    }

    // MARK: Settings inside the panel

    /// A panel with Settings, open and drawn.
    private func openPanel(
        _ model: AppModel = AppModel(), calls: Calls = Calls(), microphones: [(uid: String, name: String)] = [],
        choosing: @escaping (Bool) -> Void = { _ in }
    ) async throws -> (StatusItem, Drawn, SettingsStore, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        let item = StatusItem(
            model: model, open: { calls.opened.append($0) }, fix: { calls.fixed.append($0) },
            stop: { calls.stops += 1 }, pages: Set(Page.allCases), settings: settings,
            microphones: { microphones }, choosingShortcut: choosing)
        item.show()
        let drawn = Drawn(item.panel)
        // It closes itself when it loses the keyboard, so it has to have it first.
        await eventually { item.panel.isKeyWindow }
        try await drawn.read(until: "Quit")
        try await drawn.settle()
        return (item, drawn, settings, {
            drawn.close()
            self.remove(item)
            clean()
        })
    }

    private func openSettings(_ drawn: Drawn) async throws {
        try drawn.click("Settings")
        try await drawn.read(until: "Recording mode")
        try await drawn.settle()
    }

    @Test func thePanelHasNoStatistics() async throws {
        let model = MadeUp.model()
        let (_, drawn, _, done) = try await openPanel(model)
        defer { done() }
        #expect(drawn.shows("Last texts"), "\(drawn.lines.map(\.text))")
        #expect(!drawn.shows("words today"))
        #expect(!drawn.shows("this week"))
    }

    @Test(arguments: [
        (AppModel.Problem.microphone, "microphone", "Turn on"), (.keyAccess, "shortcut or paste", "Turn on"),
        (.modelMissing, "downloaded yet", "Download"), (.secureInput, "password field", "password field"),
    ])
    func everyProblemHasItsLine(problem: AppModel.Problem, words: String, action: String) async throws {
        let model = AppModel()
        model.problem = problem
        let (_, drawn, _, done) = try await openPanel(model)
        defer { done() }
        #expect(drawn.shows(words), "\(drawn.lines.map(\.text))")
        #expect(drawn.shows(action), "\(drawn.lines.map(\.text))")
    }

    @Test func settingsOpenInsideThePanel() async throws {
        let calls = Calls()
        let (item, drawn, _, done) = try await openPanel(calls: calls)
        defer { done() }
        try await openSettings(drawn)
        for words in ["Shortcut", "Microphone", "Remove filler words", "Show the pill", "Pill position", "Open at login"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        #expect(item.panel.isVisible)
        #expect(calls.opened.isEmpty)
        // It comes back as it was, the next time.
        item.closePanel()
        #expect(!item.place.showsSettings)
    }

    /// The same store as the Settings page, so a change shows in both.
    @Test func everySettingInThePanelWorks() async throws {
        let (item, drawn, settings, done) = try await openPanel()
        defer { done() }
        try await openSettings(drawn)
        let width = try #require(drawn.window.contentView).bounds.width
        for (words, value) in [
            ("Remove filler words", \AppSettings.cleanText), ("Restore clipboard", \.restoreClipboard),
            ("Open at login", \.openAtLogin),
        ] {
            let before = settings.value[keyPath: value]
            let line = try #require(drawn.lines.first { $0.text.contains(words) }, "\(drawn.lines.map(\.text))")
            // The switch stands at the end of its row.
            try drawn.click(at: CGPoint(x: width - MenuPanel.margins.right - 41, y: line.at.y))
            await eventually { settings.value[keyPath: value] != before }
            #expect(settings.value[keyPath: value] != before, "\(words)")
        }
        // Changed elsewhere, it shows here.
        settings.value.mode = .hold
        settings.value.pillPlacement = .top
        // The reader misses these grey words in the whole panel's picture, so it reads the rows that changed by
        // themselves.
        var words: [String] = []
        for _ in 0..<10 where !words.contains(where: { $0.contains("Hold to talk") }) {
            try await Task.sleep(for: .milliseconds(300))
            words = try await Self.words(in: try #require(item.panel.contentView), top: 200)
        }
        #expect(words.contains { $0.contains("Hold to talk") }, "\(words)")
        try await drawn.read(until: "Top")
        #expect(drawn.shows("Top"))
    }

    /// What is written in the view's topmost points.
    private static func words(in view: NSView, top: CGFloat) async throws -> [String] {
        let part = CGRect(x: 0, y: view.isFlipped ? 0 : view.bounds.height - top, width: view.bounds.width, height: top)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: part))
        view.cacheDisplay(in: part, to: image)
        return try await TextReader.read(try #require(image.cgImage)).map { $0.0 }
    }

    @Test func theShortcutCanBeChangedInThePanel() async throws {
        var choosing: [Bool] = []
        let (item, drawn, settings, done) = try await openPanel { choosing.append($0) }
        defer { done() }
        try await openSettings(drawn)
        try drawn.click("fn")
        try await drawn.read(until: "Press a key")
        #expect(choosing == [true])
        // Esc gives up, and the panel stays.
        item.recorder.handle(53, 0, isKey: true)
        #expect(choosing == [true, false])
        #expect(item.panel.isVisible)
        #expect(settings.value.shortcut == AppSettings().shortcut)
        try await drawn.read(untilGone: "Press a key")
        try drawn.click("fn")
        await eventually { item.recorder.isCapturing }
        item.recorder.handle(96, 0, isKey: true)
        #expect(settings.value.shortcut != AppSettings().shortcut)
        #expect(choosing == [true, false, true, false])
    }

    @Test(arguments: ["a click elsewhere", "a dictation", "losing the keyboard"])
    func closingThePanelWhileChoosingAShortcut(cause: String) async throws {
        var choosing: [Bool] = []
        let model = AppModel()
        let (item, drawn, _, done) = try await openPanel(model) { choosing.append($0) }
        defer { done() }
        try await openSettings(drawn)
        try drawn.click("fn")
        await eventually { item.recorder.isCapturing }
        switch cause {
        // The monitor for clicks in other apps calls this.
        case "a click elsewhere": item.closePanel()
        case "a dictation": model.isRecording = true
        default: item.panel.resignKey()
        }
        await eventually { !item.panel.isVisible }
        #expect(choosing == [true, false], "\(cause)")
        #expect(!item.recorder.isCapturing)
    }

    /// Our own list, inside the card, and the panel stays open with it.
    @Test(arguments: ["Toggle", "default", "While recording", "Bottom"])
    func listsInThePanelOpenWithAClick(words: String) async throws {
        let (item, drawn, _, done) = try await openPanel(microphones: [("made-up", "Made-up Mic")])
        defer { done() }
        try await openSettings(drawn)
        try drawn.click(words)
        await eventually { item.panel.childWindows?.isEmpty == false }
        let list = try #require(item.panel.childWindows?.first, "\(words)")
        let card = item.panel.convertToScreen(try #require(item.panel as? MenuPanel).card)
        let shown = list.frame.insetBy(dx: PopMenuView.margin, dy: PopMenuView.margin)
        #expect(shown.minX >= card.minX && shown.maxX <= card.maxX, "\(shown) in \(card)")
        #expect(item.panel.isVisible, "\(words)")
    }

    // MARK: Icon

    @Test func clickingTheIconWhileRecordingOpensAndClosesThePanelAndTheRecordingGoesOn() async throws {
        let model = AppModel()
        let calls = Calls()
        let item = statusItem(model, calls)
        defer { remove(item) }
        let button = try #require(item.item.button)
        model.isRecording = true
        await eventually { button.image?.accessibilityDescription == "Recording" }
        click(button)
        #expect(item.panel.isVisible)
        // Longer than it takes to notice a change, so a panel that closed itself would show up.
        try await Task.sleep(for: .milliseconds(200))
        #expect(item.panel.isVisible)
        click(button)
        #expect(!item.panel.isVisible)
        try await Task.sleep(for: .milliseconds(250))
        click(button)
        #expect(item.panel.isVisible)
        #expect(calls.stops == 0)
        #expect(model.isRecording)
    }

    @Test func thePanelSaysWhenItOpensAndWhenItReallyCloses() async throws {
        let model = AppModel()
        let item = statusItem(model, Calls())
        defer { remove(item) }
        var changes: [Bool] = []
        item.panelChanged = { changes.append($0) }
        item.closePanel()
        #expect(changes == [])
        item.show()
        #expect(changes == [true])
        await eventually { item.panel.isKeyWindow }
        item.closePanel()
        item.closePanel()
        #expect(changes == [true, false])
        // Esc, and the start of a recording, close it too.
        item.show()
        item.panel.cancelOperation(nil)
        #expect(changes == [true, false, true, false])
        item.show()
        model.isRecording = true
        await eventually { !item.panel.isVisible }
        #expect(changes == [true, false, true, false, true, false])
    }

    @Test func clickingTheIconOtherwiseOpensThePanelAndClickingAgainClosesIt() throws {
        let calls = Calls()
        let item = statusItem(AppModel(), calls)
        defer { remove(item) }
        let button = try #require(item.item.button)
        click(button)
        #expect(item.panel.isVisible)
        click(button)
        #expect(!item.panel.isVisible)
        #expect(calls.stops == 0)
    }

    @Test func iconChangesWhileRecordingAndAnOpenPanelCloses() async throws {
        let model = AppModel()
        let item = statusItem(model, Calls())
        defer { remove(item) }
        let button = try #require(item.item.button)
        click(button)
        #expect(item.panel.isVisible)
        model.isRecording = true
        await eventually { !item.panel.isVisible }
        // An open panel would catch the paste.
        #expect(!item.panel.isVisible)
        #expect(button.image?.accessibilityDescription == "Recording")
        model.isRecording = false
        await eventually { button.image?.accessibilityDescription == "uxietranscribe" }
        #expect(button.image?.accessibilityDescription == "uxietranscribe")
    }

    @Test func closePanelClosesAnOpenPanelAndIsSafeWhenClosed() throws {
        let item = statusItem(AppModel(), Calls())
        defer { remove(item) }
        item.closePanel()
        #expect(!item.panel.isVisible)
        click(try #require(item.item.button))
        #expect(item.panel.isVisible)
        item.closePanel()
        #expect(!item.panel.isVisible)
        item.closePanel()
        #expect(!item.panel.isVisible)
    }

    @Test func panelNeverActivatesTheApp() {
        let item = statusItem(AppModel(), Calls())
        defer { remove(item) }
        #expect(item.panel.styleMask.contains(.nonactivatingPanel))
        #expect(item.panel.canBecomeKey)
        #expect(!item.panel.canBecomeMain)
    }

    @Test func theOpenPanelFitsItsContentAndGrowsWithIt() async throws {
        let model = AppModel()
        let item = statusItem(model, Calls())
        defer { remove(item) }
        let icon = try #require(item.item.button?.window)
        // On a busy Mac macOS can take most of a second to place a new icon. Positions count from then on.
        await eventually { icon.frame.minY > 0 }
        try #require(icon.frame.minY > 0)
        // macOS can move the icon at any time, for example to the screen in use, so compare with where it is now.
        // While it moves, it has no screen; the panel then uses the main one.
        let isUnderIcon: @MainActor () -> Bool = {
            guard let screen = icon.screen ?? NSScreen.main else { return false }
            let place = StatusItem.frame(size: item.panel.frame.size, under: icon.frame, in: screen.frame)
            return item.panel.frame == place
        }

        // Opened and closed directly, so nothing else on the Mac can get in between.
        item.show()
        #expect(item.panel.isVisible)
        let first = item.panel.frame
        #expect(first.width == PanelView.width + MenuPanel.margins.left + MenuPanel.margins.right)
        #expect(first.height > 100)
        #expect(isUnderIcon())

        // Opening it again, after its first layout, gives the same size, under the icon.
        try? await Task.sleep(for: .milliseconds(100))
        item.closePanel()
        #expect(!item.panel.isVisible)
        item.show()
        #expect(item.panel.isVisible)
        let empty = item.panel.frame
        #expect(empty.size == first.size)
        #expect(isUnderIcon())

        // It grows downwards: its top stays right under the icon. Checked the moment its frame changes,
        // because the icon may move later.
        var grewUnderIcon = false
        let watching = [NSWindow.didResizeNotification, NSWindow.didMoveNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: item.panel, queue: nil) { _ in
                MainActor.assumeIsolated {
                    grewUnderIcon = item.panel.frame.height > empty.height && isUnderIcon()
                }
            }
        }
        defer { watching.forEach(NotificationCenter.default.removeObserver) }
        model.recent = (1...4).map { Self.sample("Text \($0)") }
        await eventually { grewUnderIcon }
        #expect(grewUnderIcon)
        #expect(item.panel.frame.height > empty.height)
    }

    @Test func thePanelClosesWhenAnotherWindowTakesTheKeyboard() async {
        let item = statusItem(AppModel(), Calls())
        defer { remove(item) }
        item.show()
        await eventually { item.panel.isKeyWindow }
        #expect(item.panel.isKeyWindow)
        #expect(item.panel.isVisible)

        let other = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 60, height: 60), styleMask: [.titled], backing: .buffered,
            defer: false)
        other.isReleasedWhenClosed = false
        defer { other.close() }
        other.makeKeyAndOrderFront(nil)
        await eventually { !item.panel.isVisible }
        #expect(!item.panel.isVisible)
    }

    @Test func panelStaysOnScreenUnderTheIcon() {
        let screen = CGRect(x: 0, y: 0, width: 1500, height: 900)
        let size = CGSize(width: 356, height: 500)
        let middle = StatusItem.frame(size: size, under: CGRect(x: 700, y: 870, width: 30, height: 30), in: screen)
        #expect(middle == CGRect(x: 537, y: 370, width: 356, height: 500))
        let edge = StatusItem.frame(size: size, under: CGRect(x: 1460, y: 870, width: 30, height: 30), in: screen)
        #expect(edge.maxX - MenuPanel.margins.right == 1492)
    }

    // MARK: Problems

    @Test func aProblemIsListedFirst() {
        let model = AppModel()
        model.recent = [Self.sample()]
        #expect(PanelView(model: model).sections == [.texts, .links])
        model.problem = .keyAccess
        #expect(PanelView(model: model).sections == [.problem(.keyAccess), .texts, .links])
    }

    @Test(arguments: [
        (AppModel.Problem.microphone, "The app can't use your microphone", "Turn on"),
        (.keyAccess, "The app can't notice your shortcut or paste", "Turn on"),
        (.modelMissing, "The speech model isn't downloaded yet", "Download"),
        (.secureInput, "A password field is blocking the shortcut", nil),
    ] as [(AppModel.Problem, String, String?)])
    func eachProblemHasOneSentenceAndItsButton(problem: AppModel.Problem, message: String, button: String?) {
        #expect(problem.message == message)
        #expect(problem.button == button)
    }

    @Test func stopDictationOnlyWhileDictating() throws {
        let model = AppModel()
        var stops = 0
        let view = PanelView(model: model, stop: { stops += 1 })
        model.problem = .secureInput
        #expect(view.button(for: .secureInput) == nil)
        model.isRecording = true
        let button = try #require(view.button(for: .secureInput))
        #expect(button.title == "Stop dictation")
        button.action()
        #expect(stops == 1)
        // The other warnings keep their own buttons.
        #expect(view.button(for: .microphone)?.title == "Turn on")
    }

    @Test func anEscKeySentToTheOpenPanelClosesItAndSaysSo() async throws {
        let item = statusItem(AppModel(), Calls())
        defer { remove(item) }
        var changes: [Bool] = []
        item.panelChanged = { changes.append($0) }
        item.show()
        await eventually { item.panel.isKeyWindow }
        let esc = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: item.panel.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
        NSApp.sendEvent(esc)
        #expect(!item.panel.isVisible)
        #expect(changes == [true, false])
    }

    /// The button is really drawn, and pressing it closes the panel and stops.
    @Test func theStopButtonInTheOpenPanelStopsTheRecording() async throws {
        let model = AppModel()
        model.problem = .secureInput
        let calls = Calls()
        let item = statusItem(model, calls)
        defer { remove(item) }
        model.isRecording = true
        await eventually { item.item.button?.image?.accessibilityDescription == "Recording" }
        item.show()
        await eventually { item.panel.isKeyWindow }
        // SwiftUI gives no list of its buttons without VoiceOver, so this clicks where Stop is drawn:
        // at the right end of the warning, which is the first thing in the panel.
        let place = CGPoint(
            x: MenuPanel.margins.left + PanelView.width - 70, y: item.panel.frame.height - MenuPanel.margins.top - 36)
        try? await Task.sleep(for: .milliseconds(200))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            item.panel.sendEvent(
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: item.panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        await eventually { calls.stops == 1 }
        #expect(calls.stops == 1)
        #expect(!item.panel.isVisible)
    }

    // MARK: Texts

    @Test func withoutTextsThePanelSaysHowToStart() {
        #expect(PanelView(model: AppModel()).sections == [.empty, .links])
        #expect(PanelView.emptyText == "Press your shortcut and start talking.")
    }

    @Test func onlyTheLastThreeTextsAreShown() {
        let model = AppModel()
        model.recent = (1...5).map { Self.sample("Text \($0)", minutesAgo: Double($0)) }
        #expect(PanelView(model: model).texts.map(\.text) == ["Text 1", "Text 2", "Text 3"])
    }

    @Test func copyPutsTheTextOnTheClipboardAndSaysCopied() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(Copier.copiedTime == .milliseconds(1_200))
        let gate = Gate()
        let copier = Copier(pasteboard: pasteboard, delay: { await gate.wait() })
        let (one, two) = (Self.sample("Made-up one"), Self.sample("Made-up two"))
        #expect(copier.label(for: one.id) == "Copy")

        copier.copy(one)
        #expect(pasteboard.string(forType: .string) == "Made-up one")
        #expect(copier.label(for: one.id) == "Copied")
        #expect(copier.label(for: two.id) == "Copy")

        copier.copy(two)
        #expect(pasteboard.string(forType: .string) == "Made-up two")
        #expect(copier.label(for: one.id) == "Copy")
        #expect(copier.label(for: two.id) == "Copied")

        gate.open()
        await eventually { copier.label(for: two.id) == "Copy" }
        #expect(copier.label(for: two.id) == "Copy")
    }

    // MARK: Red

    /// Red means recording only.
    @Test func thePanelHasNoRed() throws {
        let model = AppModel()
        model.stats = Self.week([6, 35, 39, 127, 96, 111, 214])
        model.recent = [Self.sample()]
        model.problem = .microphone
        for scheme in [ColorScheme.light, .dark] {
            let view = PanelView(model: model, pages: Set(Page.allCases)).environment(\.colorScheme, scheme)
            let image = try render(view)
            #expect(redPixels(in: image).isEmpty)
        }
    }
}
