import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// What can be clicked answers the pointer. The pointer is not moved: the view is handed the events a
/// move over it would give, in a window off the screen.
/// One at a time: a view pointed at in one window stops being pointed at when another is.
/// While macOS hides the pointer nothing answers it: the tests then end themselves, neither passed nor failed.
@MainActor @Suite(.serialized) struct HoverTests {
    /// A view on white in a window of its own, to point at and to picture.
    @MainActor final class Pointing {
        private let window: NSWindow
        private let host: NSHostingView<AnyView>
        let size: CGSize

        init(_ view: some View, width: CGFloat, height: CGFloat) async throws {
            size = CGSize(width: width, height: height)
            window = NSWindow(
                contentRect: CGRect(x: -6_000, y: 200, width: width, height: height), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            // Colours are read back and compared, so they are drawn as the design has them. In the built-in display's
            // own space the sky's lowest row reads 1.077 where 1.08 is asked, and 1.099 here.
            window.colorSpace = .deviceRGB
            host = NSHostingView(rootView: AnyView(view.frame(width: width, height: height).background(Color.white)))
            window.contentView = host
            window.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(300))
        }

        func close() { window.close() }

        /// Whether macOS shows the pointer. It hides it while someone types, until the mouse moves.
        private static var isPointerShown: Bool {
            typealias Shown = @convention(c) () -> Int32
            // Swift doesn't offer the call by its name.
            guard let call = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGCursorIsVisible") else { return true }
            return unsafeBitCast(call, to: Shown.self)() != 0
        }

        /// Points at a place, counted from the top left.
        func point(_ x: CGFloat, _ y: CGFloat, entering: Bool = true) async throws {
            if !Self.isPointerShown {
                try Test.cancel("macOS hides the pointer, so nothing answers it. Move the mouse and run again.")
            }
            let event = try #require(
                NSEvent.mouseEvent(
                    with: .mouseMoved, location: CGPoint(x: x, y: size.height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 0, pressure: 0))
            // A scroll view's content has tracking areas of its own.
            for view in Self.tracking(host) {
                if entering { view.mouseEntered(with: event) }
                view.mouseMoved(with: event)
            }
            try await Task.sleep(for: .milliseconds(400))
        }

        private static func tracking(_ view: NSView) -> [NSView] {
            // Only SwiftUI's own views: a text field looks after its pointer by itself.
            (view.trackingAreas.isEmpty || view is NSControl || view is NSText ? [] : [view])
                + view.subviews.flatMap(tracking)
        }

        /// Points, or leaves with a nil place, until `shows` says the view has followed: another test's window
        /// opening at the same moment can drop what was pointed at. A view that never follows stays so.
        func settle(at place: CGPoint?, until shows: () throws -> Bool) async throws {
            for _ in 0..<8 {
                if let place { try await point(place.x, place.y) } else { try await away() }
                if try shows() { return }
                try await away()
            }
            if let place { try await point(place.x, place.y) } else { try await away() }
        }

        func middle() async throws { try await point(size.width / 2, size.height / 2) }

        /// A corner with nothing to point at.
        func away() async throws { try await point(1, 1, entering: false) }

        func picture() throws -> NSBitmapImageRep {
            host.layoutSubtreeIfNeeded()
            let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            return image
        }

        /// Where words stand, in points from the top left.
        func find(_ words: String) async throws -> CGRect {
            let lines = try await TextReader.read(try #require(try picture().cgImage))
            let found = try #require(
                lines.first { $0.0.localizedCaseInsensitiveContains(words) }, "\(words) not among \(lines.map(\.0))")
            let box = found.1
            return CGRect(
                x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width,
                height: box.height * size.height)
        }

        func pixels() throws -> Data { try #require(try picture().tiffRepresentation) }

        /// The colour at a place as 0xRRGGBB, counted from the top left in points.
        func colour(_ x: CGFloat, _ y: CGFloat) throws -> Int {
            let image = try picture()
            let scale = CGFloat(image.pixelsWide) / size.width
            let found = try #require(image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
            func byte(_ part: CGFloat) -> Int { Int((part * 255).rounded()) }
            return byte(found.redComponent) << 16 | byte(found.greenComponent) << 8 | byte(found.blueComponent)
        }
    }

    private static func isNear(_ found: Int, _ wanted: Int) -> Bool {
        stride(from: 0, to: 24, by: 8).allSatisfy { abs((found >> $0 & 0xFF) - (wanted >> $0 & 0xFF)) <= 3 }
    }

    /// The picture changes while pointed at, goes back after, and nothing changes its size.
    private func answers(
        _ view: some View, width: CGFloat = 200, height: CGFloat = 80, at: CGPoint? = nil,
        _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let shown = try await Pointing(view, width: width, height: height)
        defer { shown.close() }
        let before = try shown.pixels()
        let place = at ?? CGPoint(x: width / 2, y: height / 2)
        try await shown.settle(at: place) { try shown.pixels() != before }
        #expect(try shown.pixels() != before, comment, sourceLocation: sourceLocation)
        try await shown.settle(at: nil) { try shown.pixels() == before }
        #expect(try shown.pixels() == before, "it goes away again", sourceLocation: sourceLocation)
    }

    private func staysAsItWas(
        _ view: some View, width: CGFloat = 200, height: CGFloat = 80, at: CGPoint? = nil,
        _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let shown = try await Pointing(view, width: width, height: height)
        defer { shown.close() }
        let before = try shown.pixels()
        if let at { try await shown.point(at.x, at.y) } else { try await shown.middle() }
        #expect(try shown.pixels() == before, comment, sourceLocation: sourceLocation)
    }

    /// Pointing at a place found in the view's own picture changes what is round `check`, and nothing else moves.
    private func changes(
        _ shown: Pointing, at place: CGPoint, check: CGPoint, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        try await shown.away()
        let before = try shown.colour(check.x, check.y)
        try await shown.settle(at: place) { try shown.colour(check.x, check.y) != before }
        let after = try shown.colour(check.x, check.y)
        #expect(after != before, "\(String(after, radix: 16))", sourceLocation: sourceLocation)
        try await shown.settle(at: nil) { try shown.colour(check.x, check.y) == before }
        #expect(try shown.colour(check.x, check.y) == before, sourceLocation: sourceLocation)
    }

    @Test func aTextOnHomeAnswersAcrossItsRow() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = AppModel()
        let history = HistoryModel(
            store: PagesTests.FakeStore([PagesTests.text("Made-up words here.")], .none), app: model)
        let shown = try await Pointing(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 1_080, height: 636)
        defer { shown.close() }
        let words = try await shown.find("Made-up words")
        // Far past the words, on the same row.
        try await changes(
            shown, at: CGPoint(x: words.midX, y: words.midY), check: CGPoint(x: words.maxX + 200, y: words.midY))
    }

    @Test func theInfoButtonTakesARoundFill() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = AppModel()
        let history = HistoryModel(store: PagesTests.FakeStore([], .none), app: model)
        let shown = try await Pointing(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 1_080, height: 636)
        defer { shown.close() }
        let title = try await shown.find("Last 5 texts")
        // The button follows the words by 8 points and is 26 wide. What is read may take the "i" in with the words,
        // so their width is measured.
        let words = ("Last 5 texts" as NSString)
            .size(withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)])
        let middle = CGPoint(x: title.minX + words.width + 8 + 13, y: title.midY)
        try await changes(shown, at: middle, check: CGPoint(x: middle.x - 10, y: middle.y))
    }

    @Test func playAndTheDrawingBesideItAnswer() async throws {
        let player = PlayerBar(
            player: MeetingPlayer(), me: [0.4, 0.6], them: [0.5, 0.2], seconds: 60, play: {}, jump: { _ in })
        // Without sound, play is switched off.
        try await staysAsItWas(player, width: 500, at: CGPoint(x: 17, y: 40), "play with no sound")
        try await answers(player, width: 500, at: CGPoint(x: 250, y: 40), "the drawing")
    }

    @Test func aValueButtonTakesItsColour() async throws {
        for fill in [Color.softFill, .page] {
            try await answers(
                MicrophoneChoice(title: "Microphone", value: .constant(nil), choices: [(nil, "System default")], fill: fill),
                width: 240)
        }
        try await answers(PanelValueLabel(words: "Hold to talk"))
    }

    @Test func downloadInTheLineAboutANewerVersionAnswers() async throws {
        let line = UpdateLine(version: "1.2") {}
        let shown = try await Pointing(line, width: 300, height: 60)
        defer { shown.close() }
        let button = try await shown.find("Download")
        try await changes(
            shown, at: CGPoint(x: button.midX, y: button.midY), check: CGPoint(x: button.minX - 8, y: button.midY))
    }

    @Test func theRoundIconButtonsAnswer() async throws {
        for (fill, ink) in [(Color.softFill, Color.ink), (.voice, .onVoice)] {
            try await answers(RoundIconButton(icon: "xmark", name: "Cancel", fill: fill, ink: ink) {})
        }
    }

    @Test func aSpeakersNameAnswers() async throws {
        let line = SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30)
        try await answers(
            SpeakerNameButton(
                name: "Speaker 2", colour: .them, known: nil, line: line, speakers: SpeakersModel(SpeakerActions())))
    }

    @Test func theLinesOfTheNameMenuAnswer() async throws {
        let speakers = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(["Maya"])))
        speakers.startNaming(SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30), as: nil)
        let shown = try await Pointing(NameField(model: speakers), width: 250, height: 220)
        defer { shown.close() }
        for words in ["Maya", "every line"] {
            // With nothing typed, the two choices are switched off.
            if words == "every line" { speakers.typed = "Ben"; try await Task.sleep(for: .milliseconds(200)) }
            let found = try await shown.find(words)
            try await changes(
                shown, at: CGPoint(x: found.midX, y: found.midY), check: CGPoint(x: found.maxX + 12, y: found.midY))
        }
    }

    /// The words of a transcript keep their look; the time that jumps, which shows under the pointer, has the fill.
    @Test func inATranscriptOnlyTheTimeTakesAFill() async throws {
        let library = Library()
        library.meetings = [MeetingsPageTests.meeting()]
        let model = MeetingsModel(library: library, actions: MeetingActions())
        let shown = try await Pointing(MeetingsPage(model: model), width: 900, height: 690)
        defer { shown.close() }
        let swatch = try await Pointing(Color.softFill, width: 20, height: 20)
        defer { swatch.close() }
        let words = try await shown.find("Thanks for joining")
        let blank = CGPoint(x: words.maxX + 40, y: words.midY)
        let before = try shown.colour(blank.x, blank.y)
        try await shown.settle(at: CGPoint(x: words.midX, y: words.midY)) {
            model.pointed != nil
        }
        #expect(try shown.colour(blank.x, blank.y) == before, "the line itself")
        let time = try await shown.find("0:00")
        // The player says "0:00" too: the line's time is the one level with its words.
        #expect(abs(time.midY - words.midY) < 8, "\(time) \(words)")
        // Above the digits, in their middle: well inside the fill. The reader's box is wider than the digits, so a
        // point beside it can land on the fill's soft edge.
        let found = try shown.colour(time.midX, time.midY - 8)
        #expect(Self.isNear(found, try swatch.colour(10, 10)), "\(String(found, radix: 16))")
    }

    /// Run with `UXIE_PICTURES=<folder>`: each kind as it is and pointed at, for the evidence.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil))
    func drawEveryKind() async throws {
        let folder = URL(filePath: try #require(ProcessInfo.processInfo.environment["UXIE_PICTURES"]))
        func draw(
            _ name: String, _ view: some View, width: CGFloat = 200, height: CGFloat = 80, at: CGPoint? = nil
        ) async throws {
            let shown = try await Pointing(view, width: width, height: height)
            defer { shown.close() }
            func save(_ state: String) throws {
                try #require(try shown.picture().representation(using: .png, properties: [:]))
                    .write(to: folder.appending(path: "\(name)-\(state).png"))
            }
            try await shown.away()
            try save("normal")
            let resting = try shown.pixels()
            try await shown.settle(at: at ?? CGPoint(x: width / 2, y: height / 2)) { try shown.pixels() != resting }
            #expect(try shown.pixels() != resting, "\(name) shows nothing")
            try save("hover")
        }
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let bar = TopBar(
            place: Place(), pages: Set(Page.allCases), models: ModelsModel(store: nil, settings: settings),
            settings: settings)
        let probe = try await Pointing(bar.background(Color.sky), width: 1_080, height: 64)
        let files = try await probe.find("Files")
        probe.close()
        try await draw(
            "tab", bar.background(Color.sky), width: 1_080, height: 64, at: CGPoint(x: files.midX, y: files.midY))
        // The lists lie on the sky.
        try await draw("row", Row().background(Color.sky2))
        try await draw("value", PanelValueLabel(words: "Hold to talk"))
        try await draw(
            "value-microphone",
            MicrophoneChoice(title: "Microphone", value: .constant(nil), choices: [(nil, "System default")]), width: 240)
        try await draw("icon", RoundIconButton(icon: "xmark", name: "Cancel", fill: .softFill, ink: .ink) {})
        try await draw("pill", Button("Stop") {}.buttonStyle(PillButtonStyle(stops: false)).frame(width: 200, height: 80).background(Color.ink))
        try await draw("pill-stop", Button("Stop") {}.buttonStyle(PillButtonStyle(stops: true)).frame(width: 200, height: 80).background(Color.ink))
        try await draw("switch-on", Toggle("", isOn: .constant(true)).toggleStyle(SwitchStyle()).labelsHidden())
        try await draw("switch-off", Toggle("", isOn: .constant(false)).toggleStyle(SwitchStyle()).labelsHidden())
        try await draw(
            "choice", Pick(title: "Keep", value: .constant(1), options: [(1, "Always"), (2, "Never")]),
            at: CGPoint(x: 135, y: 40))
        try await draw(
            "speaker-name",
            SpeakerNameButton(
                name: "Speaker 2", colour: .them, known: nil,
                line: .init(recording: UUID(), speaker: 2, start: 30), speakers: SpeakersModel(SpeakerActions())))
        let speakers = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(["Maya"])))
        speakers.startNaming(.init(recording: UUID(), speaker: 2, start: 30), as: nil)
        let menu = try await Pointing(NameField(model: speakers), width: 250, height: 220)
        let maya = try await menu.find("Maya")
        menu.close()
        try await draw(
            "name-menu", NameField(model: speakers), width: 250, height: 220, at: CGPoint(x: maya.midX, y: maya.midY))
        try await draw("setup-picture", KeyAccessPicture {}.padding(10).background(Color.sky2), width: 360, height: 100, at: CGPoint(x: 100, y: 50))
        try await draw("button", Button("See stats") {}.buttonStyle(.app))
    }

    /// The chosen person has the design's grey row, not only a tick.
    @Test func thePersonChosenInTheNameMenuHasTheGreyRow() async throws {
        let speakers = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(["Maya"])))
        speakers.startNaming(SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30), as: nil)
        let shown = try await Pointing(NameField(model: speakers), width: 250, height: 220)
        defer { shown.close() }
        let maya = try await shown.find("Maya")
        let beside = CGPoint(x: maya.maxX + 30, y: maya.midY)
        let plain = try shown.colour(beside.x, beside.y)
        speakers.pick(try #require(speakers.people.first))
        try await Task.sleep(for: .milliseconds(300))
        #expect(try shown.colour(beside.x, beside.y) != plain)
    }

    /// Points at a button and says how much of its fill lies left and right of what is drawn in it, in points.
    private func room(
        in shown: Pointing, at place: CGPoint, picture name: String
    ) async throws -> (left: CGFloat, right: CGFloat, end: CGFloat) {
        try await shown.settle(at: nil) { true }
        let resting = try shown.picture()
        let before = try shown.pixels()
        try await shown.settle(at: place) { try shown.pixels() != before }
        let pointed = try shown.picture()
        if let folder = ProcessInfo.processInfo.environment["UXIE_PICTURES"] {
            try #require(pointed.representation(using: .png, properties: [:]))
                .write(to: URL(filePath: folder).appending(path: "\(name)-hover.png"))
        }
        // Only a small rectangle round the button: the whole page takes minutes.
        let scale = CGFloat(resting.pixelsWide) / shown.size.width
        let near = (Int(max(0, place.x - 90) * scale)..<min(resting.pixelsWide, Int((place.x + 90) * scale)))
        let rows = (Int(max(0, place.y - 22) * scale)..<min(resting.pixelsHigh, Int((place.y + 22) * scale)))
        func differs(_ x: Int, _ y: Int) -> Bool { pointed.colorAt(x: x, y: y) != resting.colorAt(x: x, y: y) }
        let changed = near.filter { x in rows.contains { differs(x, $0) } }
        let fill = try #require(changed.first, "nothing shows under the pointer")...changed[changed.count - 1]
        let filled = rows.filter { y in fill.contains { differs($0, y) } }
        let inked = fill.filter { x in filled.contains { resting.colorAt(x: x, y: $0)!.brightnessComponent < 0.85 } }
        return (
            CGFloat(try #require(inked.first) - fill.lowerBound) / scale,
            CGFloat(fill.upperBound - (try #require(inked.last))) / scale,
            CGFloat(fill.upperBound) / scale)
    }

    private static func pasteboard() -> NSPasteboard { NSPasteboard(name: .init("uxie-hover-test")) }

    /// The fill has the same room on both sides of "Copy" and of "Copied", and the button's room doesn't change.
    @Test func aRowsCopyFillHugsItsWords() async throws {
        let text = PagesTests.text("Made-up words here.")
        let copier = Copier(pasteboard: Self.pasteboard(), delay: { try? await Task.sleep(for: .seconds(60)) })
        var widths: [CGFloat] = []
        for word in ["copy", "copied"] {
            if word == "copied" { copier.copy(text) }
            let shown = try await Pointing(CopyButton(dictation: text, copier: copier), width: 200, height: 60)
            defer { shown.close() }
            let room = try await room(in: shown, at: CGPoint(x: 100, y: 30), picture: "row-\(word)")
            #expect(abs(room.left - room.right) <= 1, "\(word): \(room.left) and \(room.right)")
            widths.append(NSHostingView(rootView: CopyButton(dictation: text, copier: copier)).fittingSize.width)
        }
        #expect(widths[0] == widths[1], "\(widths)")
    }

    /// In a reader's header: the same, and Save stays where it is while the word changes.
    @Test func aMeetingsCopyFillHugsItsWordsAndSaveStays() async throws {
        let library = Library()
        library.meetings = [MeetingsPageTests.meeting()]
        let model = MeetingsModel(
            library: library, actions: MeetingActions(),
            copier: Copier(pasteboard: Self.pasteboard(), delay: { try? await Task.sleep(for: .seconds(60)) }))
        let shown = try await Pointing(MeetingsPage(model: model), width: 1_100, height: 500)
        defer { shown.close() }
        var end: CGFloat = 0
        var rowY: CGFloat = 0
        var saves: [[NSColor]] = []
        for word in ["Copy", "Copied"] {
            if word == "Copied" { model.copy(library.meetings[0]) }
            try await Task.sleep(for: .milliseconds(500))
            // The reader takes the words of the whole row as one, so the point is at its start, where Copy is.
            let found = try await shown.find(word)
            let room = try await room(
                in: shown, at: CGPoint(x: found.minX + 6, y: found.midY), picture: "meeting-\(word.lowercased())")
            #expect(abs(room.left - room.right) <= 1, "\(word): \(room.left) and \(room.right)")
            if word == "Copy" { (end, rowY) = (room.end, found.midY) }
            // Everything right of Copy, where it stood at first.
            try await shown.settle(at: nil) { true }
            let picture = try shown.picture()
            let scale = CGFloat(picture.pixelsWide) / shown.size.width
            var seen: [NSColor] = []
            for x in Int((end + 3) * scale)..<Int(min(end + 140, shown.size.width) * scale) {
                for y in Int((rowY - 14) * scale)..<Int((rowY + 14) * scale) {
                    seen.append(try #require(picture.colorAt(x: x, y: y)))
                }
            }
            saves.append(seen)
        }
        #expect(saves[0] == saves[1], "Save moved")
    }

    @Test func theSetupsPictureOfTheSwitchAnswers() async throws {
        try await answers(KeyAccessPicture {}, width: 360, height: 100, at: CGPoint(x: 100, y: 50))
    }

    /// A value on a card takes the stronger fill: the step is plain to see.
    @Test func theMicrophoneOnACardGoesAWholeStepDarker() async throws {
        let shown = try await Pointing(
            MicrophoneChoice(title: "Microphone", value: .constant(nil), choices: [(nil, "System default")]),
            width: 240, height: 80)
        defer { shown.close() }
        let swatch = try await Pointing(Color.softActive, width: 20, height: 20)
        defer { swatch.close() }
        let words = try await shown.find("System default")
        // Inside the capsule, left of the words.
        let place = CGPoint(x: words.minX - 8, y: words.midY)
        let wanted = try swatch.colour(10, 10)
        try await shown.settle(at: place) { try Self.isNear(shown.colour(place.x, place.y), wanted) }
        let found = try shown.colour(place.x, place.y)
        #expect(Self.isNear(found, wanted), "\(String(found, radix: 16))")
    }

    /// The fill has the same room on both sides of a short name, and the whole column still answers.
    @Test func aNamesFillHugsTheName() async throws {
        let line = SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30)
        let shown = try await Pointing(
            SpeakerNameButton(
                name: "Ben", colour: .them, known: nil, line: line, speakers: SpeakersModel(SpeakerActions())),
            width: 200, height: 80)
        defer { shown.close() }
        let resting = try shown.picture()
        // The column is 78 wide in the middle: near its right end there is no word.
        let before = try shown.pixels()
        try await shown.settle(at: CGPoint(x: 100 + 34, y: 40)) { try shown.pixels() != before }
        #expect(try shown.pixels() != before, "the column's far end")
        let pointed = try shown.picture()
        let word = try #require(Self.columns(of: resting) { x, y in resting.colorAt(x: x, y: y)!.brightnessComponent < 0.9 })
        let fill = try #require(
            Self.columns(of: resting) { x, y in pointed.colorAt(x: x, y: y) != resting.colorAt(x: x, y: y) })
        let left = word.lowerBound - fill.lowerBound, right = fill.upperBound - word.upperBound
        #expect(left > 0 && abs(left - right) <= 4, "\(left) and \(right) pixels")
    }

    /// The pixel columns from the first to the last that has a pixel `matching`.
    private static func columns(of image: NSBitmapImageRep, matching: (Int, Int) -> Bool) -> ClosedRange<Int>? {
        let found = (0..<image.pixelsWide).filter { x in (0..<image.pixelsHigh).contains { matching(x, $0) } }
        guard let first = found.first, let last = found.last else { return nil }
        return first...last
    }

    /// The two choices are switched off while the field is empty, and look it.
    @Test func aChoiceThatIsOffLooksOff() async throws {
        let speakers = SpeakersModel(SpeakerActions())
        speakers.startNaming(SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30), as: nil)
        let shown = try await Pointing(NameField(model: speakers), width: 250, height: 160)
        defer { shown.close() }
        let words = try await shown.find("every line")
        func darkest() throws -> CGFloat {
            let image = try shown.picture()
            let scale = CGFloat(image.pixelsWide) / shown.size.width
            var darkest: CGFloat = 1
            for x in Int(words.minX * scale)..<Int(words.maxX * scale) {
                for y in Int(words.minY * scale)..<Int(words.maxY * scale) {
                    darkest = min(darkest, image.colorAt(x: x, y: y)!.brightnessComponent)
                }
            }
            return darkest
        }
        let off = try darkest()
        speakers.typed = "Ben"
        try await Task.sleep(for: .milliseconds(300))
        let on = try darkest()
        #expect(off > on + 0.3, "off \(off), on \(on)")
    }

    private struct Row: View {
        var isChosen = false
        @Namespace private var marker
        var body: some View {
            ListRow(title: "A meeting", detail: "Today, 9 min", isChosen: isChosen, marker: marker) {}.padding(10)
        }
    }

    private struct Tab: View {
        var isOpen = false
        @Namespace private var marker
        var body: some View {
            Button { } label: { Text("Home").frame(width: 100, height: 36) }
                .buttonStyle(BarItemStyle(isOpen: isOpen, marker: marker))
        }
    }

    /// How far apart two colours are to the eye, 1 being the same (WCAG's contrast).
    static func contrast(_ a: Int, _ b: Int) -> Double {
        func light(_ colour: Int) -> Double {
            func part(_ shift: Int) -> Double {
                let value = Double(colour >> shift & 0xFF) / 255
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * part(16) + 0.7152 * part(8) + 0.0722 * part(0)
        }
        let (one, other) = (light(a), light(b))
        return (max(one, other) + 0.05) / (min(one, other) + 0.05)
    }

    /// The real bar: a fill that shows on bare sky may not show on it.
    @Test func whatIsNotOpenInTheTopBarShowsThePointerOnTheBar() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let place = Place()
        let bar = TopBar(
            place: place, pages: Set(Page.allCases), models: ModelsModel(store: nil, settings: settings),
            settings: settings)
        let shown = try await Pointing(bar.background(Color.sky), width: 1_080, height: 64)
        defer { shown.close() }
        let meetings = try await shown.find("Meetings")
        let files = try await shown.find("Files")
        // The files tab, inside its capsule and above its word; then the settings mark at the right end.
        for place in [CGPoint(x: files.midX, y: files.minY - 6), CGPoint(x: 1_080 - 14 - 3 - 36, y: meetings.midY)] {
            let resting = try shown.colour(place.x, place.y)
            try await shown.settle(at: place) { try shown.colour(place.x, place.y) != resting }
            let pointed = try shown.colour(place.x, place.y)
            #expect(Self.contrast(resting, pointed) >= 1.08, "\(String(resting, radix: 16)) to \(String(pointed, radix: 16))")
            #expect(!Self.isNear(pointed, 0xFFFFFF), "the open tab is the white one")
            try await shown.settle(at: nil) { try shown.colour(place.x, place.y) == resting }
        }
        // The word turns to ink too.
        func darkest() throws -> Double {
            // One picture for every point: drawing the bar again for each takes minutes.
            let image = try shown.picture()
            let scale = CGFloat(image.pixelsWide) / shown.size.width
            var found = 21.0
            for x in stride(from: files.minX, to: files.maxX, by: 0.5) {
                for y in stride(from: files.minY, to: files.maxY, by: 0.5) {
                    let colour = try #require(image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
                    found = min(
                        found,
                        Self.contrast(
                            Int(colour.redComponent * 255) << 16 | Int(colour.greenComponent * 255) << 8
                                | Int(colour.blueComponent * 255), 0x000000))
                }
            }
            return found
        }
        let pale = try darkest()
        try await shown.settle(at: CGPoint(x: files.midX, y: files.midY)) { try darkest() < pale }
        let ink = try darkest()
        #expect(ink < pale, "ink words: \(ink) from \(pale)")
        try await staysAsItWas(Tab(isOpen: true), "the open tab")
    }

    /// The lists lie on the sky, which goes from blue to nearly white and passes the design's row colour on the way.
    @Test(arguments: [80.0, 350.0, 650.0])
    func aRowShowsThePointerAllDownTheSky(middle: Double) async throws {
        let shown = try await Pointing(
            Row().frame(width: 260).padding(.top, middle - 40).frame(maxHeight: .infinity, alignment: .top)
                .background(Sky()),
            width: 260, height: 700)
        defer { shown.close() }
        let place = CGPoint(x: 230, y: middle)
        let resting = try shown.colour(place.x, place.y)
        try await shown.settle(at: place) { try shown.colour(place.x, place.y) != resting }
        let pointed = try shown.colour(place.x, place.y)
        #expect(Self.contrast(resting, pointed) >= 1.08, "\(String(resting, radix: 16)) to \(String(pointed, radix: 16))")
        #expect(Self.contrast(pointed, 0xFFFFFF) > 1.02, "weaker than the chosen row's white")
    }

    /// The line being played is tinted: the usual soft fill would hardly show on it.
    @Test func onTheMarkedLineTheFillIsStillClear() async throws {
        #expect(Self.contrast(0xF1F6FE, 0xDBE8FB) >= 1.08)
        let line = SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30)
        let shown = try await Pointing(
            SpeakerNameButton(
                name: "Ben", colour: .them, known: nil, line: line, speakers: SpeakersModel(SpeakerActions()),
                isMarked: true
            ).frame(width: 200, height: 80).background(Color.voiceFill),
            width: 200, height: 80)
        defer { shown.close() }
        let word = try await shown.find("Ben")
        let place = CGPoint(x: word.minX - 3, y: word.midY)
        let resting = try shown.colour(place.x, place.y)
        try await shown.settle(at: CGPoint(x: word.midX, y: word.midY)) { try shown.colour(place.x, place.y) != resting }
        let pointed = try shown.colour(place.x, place.y)
        #expect(Self.contrast(resting, pointed) >= 1.08, "\(String(resting, radix: 16)) to \(String(pointed, radix: 16))")
    }

    @Test func theLineBeingPlayedStillAnswersClearly() async throws {
        let shown = try await Pointing(
            Text("Made up").frame(width: 200, height: 40).modifier(PlayableLine(isPlayable: true, isPlaying: true))
                .frame(width: 260, height: 80).background(Color.page),
            width: 260, height: 80)
        defer { shown.close() }
        // In the line's fill, clear of its words.
        let place = CGPoint(x: 45, y: 40)
        let resting = try shown.colour(place.x, place.y)
        try await shown.settle(at: place) { try shown.colour(place.x, place.y) != resting }
        let pointed = try shown.colour(place.x, place.y)
        #expect(Self.contrast(resting, pointed) >= 1.08, "\(String(resting, radix: 16)) to \(String(pointed, radix: 16))")
    }

    @Test func theChosenRowDoesNotAnswer() async throws {
        try await answers(Row().background(Color.sky))
        try await staysAsItWas(Row(isChosen: true).background(Color.sky), "the chosen row")
    }

    @Test func aSwitchsTrackGoesOneStepDarker() async throws {
        for small in [false, true] {
            for isOn in [false, true] {
                try await answers(
                    Toggle("A switch", isOn: .constant(isOn)).toggleStyle(SwitchStyle(small: small)).labelsHidden(),
                    "small \(small), on \(isOn)")
            }
        }
    }

    @Test func aChoiceThatIsNotChosenAnswers() async throws {
        let pick = Pick(title: "Keep", value: .constant(1), options: [(1, "Always"), (2, "Never")])
        try await answers(pick, at: CGPoint(x: 135, y: 40))
        try await staysAsItWas(pick, at: CGPoint(x: 65, y: 40), "the chosen one")
    }

    @Test func aPillsButtonsAnswerAndTheirSizeStays() async throws {
        for stops in [false, true] {
            let button = Button("Stop") {}.buttonStyle(PillButtonStyle(stops: stops))
            try await answers(button.frame(width: 200, height: 80).background(Color.ink), "stops \(stops)")
        }
    }

    @Test func nothingSwitchedOffAnswers() async throws {
        try await staysAsItWas(Button("Delete all") {}.buttonStyle(.appQuiet).disabled(true), "a button")
        try await staysAsItWas(Button("Use") {}.buttonStyle(.appMain).disabled(true), "the main button")
        try await staysAsItWas(Row().disabled(true), "a row")
        try await staysAsItWas(
            Toggle("A switch", isOn: .constant(true)).toggleStyle(SwitchStyle()).labelsHidden().disabled(true), "a switch")
    }

    @Test func withReduceMotionThereIsNoFade() {
        #expect(Motion.hover(reduced: true) == nil)
        #expect(Motion.hover(reduced: false) != nil)
    }
}
