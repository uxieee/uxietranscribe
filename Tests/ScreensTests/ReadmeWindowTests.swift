import AppKit
import Contracts
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// The GitHub page's pictures of the app's windows: the real pages with made-up content, drawn off the screen.
/// Only the pointer, a dragged file, the outline of a popover and the picture of "Open Anyway" are drawings of
/// our own. `UXIE_GIFS=<folder>` writes them.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_GIFS"] != nil), .serialized)
struct ReadmeWindowTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_GIFS"] ?? "/")

    static let size = CGSize(width: 820, height: 560)
    static let frames = 20.0

    // MARK: Pictures

    private static func context(_ size: CGSize, _ scale: CGFloat) throws -> CGContext {
        try #require(
            CGContext(
                data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    /// A view as its layers draw it, the right way up and with its shadows below: see `ReadmeGifTests`. Left to
    /// draw what they already hold, the layers have the whole window, symbols and buttons included.
    static func layers(of view: NSView, scale: CGFloat = 2) throws -> CGImage {
        view.window?.displayIfNeeded()
        CATransaction.flush()
        let size = view.bounds.size
        let layer = try #require(view.layer)
        let under = try context(size, scale)
        under.scaleBy(x: scale, y: scale)
        under.translateBy(x: 0, y: size.height)
        under.scaleBy(x: 1, y: -1)
        if layer.contentsAreFlipped() {
            under.translateBy(x: 0, y: size.height)
            under.scaleBy(x: 1, y: -1)
        }
        layer.render(in: under)
        let whole = try #require(under.makeImage())
        let turned = try context(size, scale)
        turned.translateBy(x: 0, y: CGFloat(whole.height))
        turned.scaleBy(x: 1, y: -1)
        turned.draw(whole, in: CGRect(x: 0, y: 0, width: whole.width, height: whole.height))
        return try #require(turned.makeImage())
    }

    /// A picture of `size` points, drawn with the top left as its start.
    static func compose(
        _ size: CGSize, scale: CGFloat = 2, corner: CGFloat = 16, _ draw: (CGContext) throws -> Void
    ) throws -> CGImage {
        let context = try context(size, scale)
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.addPath(
            CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: corner, cornerHeight: corner, transform: nil))
        context.clip()
        try draw(context)
        return try #require(context.makeImage())
    }

    static func write(_ image: CGImage, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try ReadmeGifTests.write(image, to: file)
    }

    /// An arrow of our own, its tip at `tip`, and a ring that spreads where it has just clicked.
    static func pointer(at tip: CGPoint, clicked: Double?, _ context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        if let clicked, clicked >= 0, clicked < 0.35 {
            let part = clicked / 0.35, radius = 6 + 16 * part
            context.setStrokeColor(NSColor(Color.ink).withAlphaComponent(0.45 * (1 - part)).cgColor)
            context.setLineWidth(2)
            context.strokeEllipse(in: CGRect(x: tip.x - radius, y: tip.y - radius, width: 2 * radius, height: 2 * radius))
        }
        let arrow = CGMutablePath()
        let points = [(0.0, 0.0), (0, 17), (4.2, 13.2), (7, 19.4), (10, 18), (7.2, 12), (12.6, 12)]
        arrow.addLines(between: points.map { CGPoint(x: tip.x + $0.0, y: tip.y + $0.1) })
        arrow.closeSubpath()
        context.setShadow(offset: CGSize(width: 0, height: -2), blur: 5, color: CGColor(gray: 0, alpha: 0.3))
        context.addPath(arrow)
        context.setFillColor(CGColor(gray: 0.05, alpha: 1))
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(arrow)
        context.setStrokeColor(CGColor(gray: 1, alpha: 1))
        context.setLineWidth(1.4)
        context.setLineJoin(.round)
        context.strokePath()
    }

    /// Where something that moves from one place to another is, easing in and out.
    static func way(_ from: CGPoint, _ to: CGPoint, _ time: Double, from start: Double, lasting: Double) -> CGPoint {
        let part = ReadmeGifTests.curve(0.42, 0, 0.58, 1, ReadmeGifTests.part(time, from: start, lasting: lasting))
        return CGPoint(x: from.x + (to.x - from.x) * part, y: from.y + (to.y - from.y) * part)
    }

    // MARK: Windows

    /// A window that looks as if it were in use, never on the screen.
    private final class InUse: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        @objc func hasKeyAppearance() -> Bool { true }
        @objc func hasMainAppearance() -> Bool { true }
    }

    /// The content in a window of the app's kind, with macOS's three buttons where the app puts them.
    private func window(_ content: NSView, _ size: CGSize = ReadmeWindowTests.size) -> NSWindow {
        Drawn.noWindowAnimations
        let window = InUse(
            contentRect: CGRect(origin: CGPoint(x: -6_000, y: 100), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = content
        window.setContentSize(size)
        window.orderFrontRegardless()
        window.placeButtons()
        return window
    }

    /// Tells the views the pointer is at a place, counted from the top left, as a mouse would: it comes in once,
    /// and after that it only moves. Told it comes in again at every step, a view keeps what it showed before.
    static func point(_ window: NSWindow, at place: CGPoint, entering: Bool = false) throws {
        let content = try #require(window.contentView)
        let event = try #require(
            NSEvent.mouseEvent(
                with: .mouseMoved, location: CGPoint(x: place.x, y: content.bounds.height - place.y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
        func all(_ view: NSView) -> [NSView] {
            (view.trackingAreas.isEmpty || view is NSControl || view is NSText ? [] : [view]) + view.subviews.flatMap(all)
        }
        for view in all(content) {
            if entering { view.mouseEntered(with: event) }
            view.mouseMoved(with: event)
        }
    }

    /// Whether a place in a picture of a window, in points from the top left, is white: nothing lies under it.
    static func isWhite(_ image: CGImage, at place: CGPoint) throws -> Bool {
        let found = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: Int(place.x * 2), y: Int(place.y * 2)))
        return [found.redComponent, found.greenComponent, found.blueComponent].allSatisfy { $0 > 0.998 }
    }

    /// Where words stand in a window, read from its picture, in points from the top left.
    static func find(_ words: String, in image: CGImage, _ size: CGSize) async throws -> [CGRect] {
        try await TextReader.read(image).filter { $0.0.localizedCaseInsensitiveContains(words) }.map {
            let box = $0.1
            return CGRect(
                x: box.minX * size.width, y: (1 - box.maxY) * size.height, width: box.width * size.width,
                height: box.height * size.height)
        }.sorted { $0.minY < $1.minY }
    }

    private func settle() async throws { try await Task.sleep(for: .milliseconds(60)) }

    /// The frames of one picture. The last third of a second fades back to the first, so it ends as it starts.
    private func record(
        _ name: String, seconds: Double, _ frame: (Double) async throws -> CGImage
    ) async throws {
        let out = folder.appending(path: name)
        try? FileManager.default.removeItem(at: out)
        let count = Int(seconds * Self.frames)
        var first: CGImage?
        for number in 0..<count {
            let time = Double(number) / Self.frames
            var image = try await frame(time)
            if first == nil { first = image }
            let back = ReadmeGifTests.part(time, from: seconds - 0.35, lasting: 0.3)
            if back > 0, let first {
                let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
                let both = try Self.context(CGSize(width: image.width, height: image.height), 1)
                both.draw(image, in: whole)
                both.setAlpha(back)
                both.draw(first, in: whole)
                image = try #require(both.makeImage())
            }
            try Self.write(image, to: out.appending(path: String(format: "%04d.png", number)))
        }
    }

    // MARK: Made-up content

    private static func meeting(speakers told: Bool) -> Meeting {
        let said: [(Side, Int?, String)] = [
            (.me, nil, "Thanks for joining. Can we agree on the pages today?"),
            (.them, 1, "Sure. I think we only need four of them."),
            (.me, nil, "Which one matters most to you?"),
            (.them, 2, "The price page. People ask about it first."),
            (.me, nil, "Then the price goes in the main menu."),
            (.them, 2, "Good. Can they book a call from there too?"),
            (.me, nil, "Yes, with a button on every page."),
        ]
        let turns = said.enumerated().map { n, line in
            Turn(side: line.0, start: Double(n) * 40 + 4, text: line.2, speaker: told ? line.1 : nil)
        }
        let peaks = { (mine: Bool) in
            (0..<600).map { i -> Float in
                (said[min(said.count - 1, i * said.count / 600)].0 == .me) == mine ? Float(0.25 + 0.75 * abs(sin(Double(i) * 1.7))) : 0
            }
        }
        var meeting = Meeting(
            id: UUID(), name: "Website plan", startedAt: Date(timeIntervalSinceNow: -3_600), seconds: 300,
            hasVideo: false, missing: [], stopReason: .user, state: .done, turns: turns, peaksMe: peaks(true),
            peaksThem: peaks(false), leftOut: [], triedByItself: false)
        if told {
            meeting.spans = turns.enumerated().compactMap { n, turn in
                turn.speaker.map { SpeakerSpan(speaker: $0, start: turn.start, end: turn.start + 36) }
            }
        }
        return meeting
    }

    /// Two made-up tracks, so the player has sound and its button is as after a real meeting.
    private static func sound() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-readme-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["me.mov", "them.mov"] { try MeetingsPageTests.tone(seconds: 300, to: folder.appending(path: name)) }
        return folder
    }

    private func app(
        _ meeting: Meeting, sound: URL, settings: SettingsStore, data: URL, speakers: SpeakerActions = SpeakerActions()
    ) -> (MainWindow, Library) {
        let library = Library()
        var other = MadeUpMeetings.meeting("Weekly check-in", seconds: 1_440)
        other.speakers = [:]
        library.meetings = [meeting, other]
        let model = AppModel()
        let main = MainWindow(
            model: model, store: nil, models: ModelStore(root: data), settings: settings, microphones: { [] },
            pages: Set(Page.allCases), library: library, meetings: MeetingActions(folder: { _ in sound }),
            speakers: speakers)
        main.show(.meetings)
        return (main, library)
    }

    /// The bar at the top says which model is in use, as on a Mac that has it.
    private func readyModels() throws -> (URL, () -> Void) {
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-readme-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        return (data, { try? FileManager.default.removeItem(at: data) })
    }

    // MARK: meeting.gif

    @Test func meeting() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (data, cleanData) = try readyModels()
        defer { cleanData() }
        let sound = try Self.sound()
        defer { try? FileManager.default.removeItem(at: sound) }
        let meeting = Self.meeting(speakers: false)
        let (main, _) = app(meeting, sound: sound, settings: settings, data: data)
        let shown = window(try #require(main.window.contentView))
        defer { shown.close() }
        try await Task.sleep(for: .seconds(2))
        main.models.statuses[settings.value.model] = .ready
        try await Task.sleep(for: .seconds(1))
        let frame = try #require(shown.contentView?.superview)
        let still = try Self.layers(of: frame)
        let line = try #require(try await Self.find("price goes in", in: still, Self.size).first)
        let rest = CGPoint(x: 640, y: 166), target = CGPoint(x: line.midX + 40, y: line.midY + 2)
        let click = 1.9
        var pointed = false
        try Self.point(shown, at: rest, entering: true)
        try await record("meeting", seconds: 5) { time in
            var tip = Self.way(rest, target, time, from: 0.7, lasting: 1)
            if time > 3.6 { tip = Self.way(target, rest, time, from: 3.6, lasting: 0.9) }
            try Self.point(shown, at: tip)
            if time >= click, !pointed {
                pointed = true
                main.meetings.jump(to: meeting.turns[4].start)
            }
            try await settle()
            // What is under the pointer is what answers it, also after the click.
            if time == 2.5 { #expect(main.meetings.pointed == 4) }
            if time == 4.8 { #expect(main.meetings.pointed == nil) }
            let window = try Self.layers(of: frame)
            return try Self.compose(Self.size) { context in
                ReadmeGifTests.draw(window, in: CGRect(origin: .zero, size: Self.size), context)
                Self.pointer(at: tip, clicked: time - click, context)
            }
        }
    }

    // MARK: names.gif

    /// macOS's popover, drawn: the field and its choices are the app's own.
    private static func popover(_ field: CGImage, at place: CGRect, arrow: CGFloat, alpha: Double, _ context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }
        let shape = CGMutablePath()
        shape.addRoundedRect(in: place, cornerWidth: 14, cornerHeight: 14)
        shape.move(to: CGPoint(x: arrow - 11, y: place.minY + 0.5))
        shape.addLine(to: CGPoint(x: arrow, y: place.minY - 10))
        shape.addLine(to: CGPoint(x: arrow + 11, y: place.minY + 0.5))
        context.setShadow(offset: CGSize(width: 0, height: -10), blur: 36, color: CGColor(gray: 0, alpha: 0.25))
        context.addPath(shape)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(CGPath(roundedRect: place, cornerWidth: 14, cornerHeight: 14, transform: nil))
        context.clip()
        ReadmeGifTests.draw(field, in: place, context)
    }

    @Test func names() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        let (data, cleanData) = try readyModels()
        defer { cleanData() }
        let sound = try Self.sound()
        defer { try? FileManager.default.removeItem(at: sound) }
        let meeting = Self.meeting(speakers: true)
        let actions = {
            SpeakerActions(
                people: SpeakersSettingsTests.People([]), model: { AsyncStream { $0.yield(.ready); $0.finish() } })
        }
        let (main, library) = app(meeting, sound: sound, settings: settings, data: data, speakers: actions())
        let shown = window(try #require(main.window.contentView))
        defer { shown.close() }
        try await Task.sleep(for: .seconds(2))
        main.models.statuses[settings.value.model] = .ready
        try await Task.sleep(for: .seconds(1))
        let frame = try #require(shown.contentView?.superview)
        let still = try Self.layers(of: frame)
        let name = try #require(try await Self.find("Speaker 2", in: still, Self.size).first)

        // The field as the popover shows it, in a window of its own: the page never opens a popover here.
        let naming = SpeakersModel(actions())
        naming.startNaming(.init(recording: meeting.id, speaker: 2, start: meeting.turns[3].start), as: nil)
        let host = NSHostingView(rootView: NameField(model: naming).environment(\.colorScheme, .light))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        let field = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -6_000, y: 800), size: host.frame.size), styleMask: .borderless,
            backing: .buffered, defer: false)
        field.isReleasedWhenClosed = false
        field.appearance = NSAppearance(named: .aqua)
        field.contentView = host
        field.orderFrontRegardless()
        defer { field.close() }
        try await Task.sleep(for: .milliseconds(500))
        let column = name.minX + 39
        let popover = CGRect(
            x: column - host.frame.width / 2, y: name.maxY + 16, width: host.frame.width, height: host.frame.height)
        let empty = try Self.layers(of: host)
        let choice = try #require(try await Self.find("every line", in: empty, host.frame.size).first)

        let rest = CGPoint(x: 640, y: 166)
        let target = CGPoint(x: name.midX + 6, y: name.midY + 1)
        let answer = CGPoint(x: popover.minX + choice.midX + 10, y: popover.minY + choice.midY)
        let open = 1.55, typing = 2.15, letter = 0.22, apply = 4.15
        let typed = "Maria"
        var named = false
        try Self.point(shown, at: rest, entering: true)
        var fieldEntered = false
        try await record("names", seconds: 6) { time in
            var tip = Self.way(rest, target, time, from: 0.6, lasting: 0.85)
            if time > 3.35 { tip = Self.way(target, answer, time, from: 3.35, lasting: 0.7) }
            if time > 4.6 { tip = Self.way(answer, rest, time, from: 4.6, lasting: 0.9) }
            let isOpen = time >= open && time < apply
            // The page hears the pointer only while the popover isn't in the way.
            try Self.point(shown, at: isOpen ? CGPoint(x: 1, y: 1) : tip)
            let letters = max(0, min(typed.count, Int((time - typing) / letter) + (time >= typing ? 1 : 0)))
            if isOpen {
                let now = String(typed.prefix(letters))
                if naming.typed != now { naming.typed = now }
                try Self.point(
                    field, at: CGPoint(x: tip.x - popover.minX, y: tip.y - popover.minY), entering: !fieldEntered)
                fieldEntered = true
            }
            if time >= apply, !named {
                named = true
                var changed = meeting
                changed.speakers = [2: SpeakerName(name: typed, person: nil, isGuess: false)]
                library.meetings[0] = changed
            }
            try await settle()
            let window = try Self.layers(of: frame)
            // With the pointer gone, neither of the speaker's names still has its fill.
            if time == 5.6 {
                #expect(main.meetings.pointed == nil)
                for words in try await Self.find("Maria", in: window, Self.size) {
                    let white = try Self.isWhite(window, at: CGPoint(x: words.minX - 4, y: words.midY))
                    #expect(white, "\(words)")
                }
            }
            let over = isOpen ? try Self.layers(of: host) : nil
            return try Self.compose(Self.size) { context in
                ReadmeGifTests.draw(window, in: CGRect(origin: .zero, size: Self.size), context)
                if let over {
                    Self.popover(
                        over, at: popover, arrow: column, alpha: ReadmeGifTests.part(time, from: open, lasting: 0.12),
                        context)
                }
                Self.pointer(at: tip, clicked: time >= apply ? time - apply : time - open, context)
            }
        }
    }

    // MARK: files.gif

    /// A file on its way in, drawn: a sheet with its kind, and its name under it.
    private static func file(at place: CGPoint, _ context: CGContext) throws {
        let icon = VStack(spacing: 4) {
            Text("m4a").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.sub)
                .frame(width: 46, height: 58)
                .background {
                    RoundedRectangle(cornerRadius: 7).fill(Color.page).shadow(color: .black.opacity(0.2), radius: 5, y: 3)
                }
            Text("interview.m4a").font(.system(size: 12, weight: .medium)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(Color.ink.opacity(0.85), in: .rect(cornerRadius: 5))
        }
        .padding(10)
        let renderer = ImageRenderer(content: icon)
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        ReadmeGifTests.draw(
            image,
            in: CGRect(x: place.x - CGFloat(image.width) / 4, y: place.y - 34, width: CGFloat(image.width) / 2, height: CGFloat(image.height) / 2),
            context)
    }

    @Test func files() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (data, cleanData) = try readyModels()
        defer { cleanData() }
        let library = Library()
        let dropped = URL(filePath: "/made-up/interview.m4a")
        // The window's own layout, with a page that is told what is being dragged.
        let files = FilesModel(library: library, actions: FileActions(), dragged: { [dropped] })
        let speakers = SpeakersModel(SpeakerActions())
        let models = ModelsModel(store: nil, settings: settings)
        models.statuses[settings.value.model] = .ready
        let place = Place()
        place.page = .files
        let root = ZStack(alignment: .top) {
            FilesPage(speakers: speakers, model: files, settings: settings).padding(.top, TopBar.height)
            TopBar(place: place, pages: Set(Page.allCases), models: models, settings: settings)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
        .background(Sky())
        .tint(Color.voice)
        .environment(\.colorScheme, .light)
        .ignoresSafeArea()
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        let shown = window(host)
        defer { shown.close() }
        try await Task.sleep(for: .seconds(2))
        let frame = try #require(shown.contentView?.superview)

        let outside = CGPoint(x: 900, y: 620), over = CGPoint(x: 500, y: 420), rest = CGPoint(x: 700, y: 470)
        let enters = 1.0, lands = 1.9, done = 4.0
        let text = "We started with a small shop and one oven. The first week we sold out before noon, so we baked "
            + "twice. People still ask for the plain loaf, and that is the one we will never change."
        var file = FileText(id: UUID(), url: dropped, addedAt: Date(), state: .waiting, text: "")
        try await record("files", seconds: 6) { time in
            var tip = Self.way(outside, over, time, from: 0.4, lasting: 1.2)
            if time > 2.2 { tip = Self.way(over, rest, time, from: 2.2, lasting: 0.8) }
            let isOver = time >= enters && time < lands
            if files.isTargeted != isOver { files.isTargeted = isOver }
            if time >= lands {
                file.state = time < done ? .working(ReadmeGifTests.part(time, from: lands + 0.15, lasting: done - lands - 0.15)) : .done
                file.text = time < done ? "" : text
                if library.files != [file] { library.files = [file] }
            }
            try await settle()
            let window = try Self.layers(of: frame)
            return try Self.compose(Self.size) { context in
                ReadmeGifTests.draw(window, in: CGRect(origin: .zero, size: Self.size), context)
                if time < lands { try Self.file(at: CGPoint(x: tip.x + 4, y: tip.y + 26), context) }
                Self.pointer(at: tip, clicked: nil, context)
            }
        }
    }

    // MARK: The two still pictures

    @Test func menuBar() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = MadeUp.model()
        let parts = PanelSettingsParts(settings: settings, microphones: { [] }, recorder: ShortcutRecorder(onCapturing: { _ in }))
        let host = NSHostingView(rootView: PanelView(model: model, pages: Set(Page.allCases), settings: parts))
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        let panel = NSWindow(
            contentRect: CGRect(origin: CGPoint(x: -6_000, y: 100), size: host.frame.size), styleMask: .borderless,
            backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.appearance = NSAppearance(named: .aqua)
        panel.contentView = host
        panel.orderFrontRegardless()
        defer { panel.close() }
        try await Task.sleep(for: .seconds(1))
        let window = try Self.layers(of: host)
        let size = CGSize(width: 560, height: host.frame.height + 92)
        let icon = MenuBarIcon.image(isRecording: false)
        let picture = try Self.compose(size) { context in
            let sky = ImageRenderer(content: Sky().frame(width: size.width, height: size.height))
            sky.scale = 2
            ReadmeGifTests.draw(try #require(sky.cgImage), in: CGRect(origin: .zero, size: size), context)
            // A strip for the menu bar, with the app's own icon lit.
            context.setFillColor(CGColor(gray: 1, alpha: 0.6))
            context.fill(CGRect(x: 0, y: 0, width: size.width, height: 34))
            let spot = CGRect(x: size.width / 2 - 17, y: 5, width: 34, height: 24)
            context.addPath(CGPath(roundedRect: spot, cornerWidth: 7, cornerHeight: 7, transform: nil))
            context.setFillColor(CGColor(gray: 0, alpha: 0.12))
            context.fillPath()
            var box = CGRect(x: 0, y: 0, width: 36, height: 36)
            let drawn = try #require(icon.cgImage(forProposedRect: &box, context: nil, hints: nil))
            ReadmeGifTests.draw(drawn, in: CGRect(x: size.width / 2 - 9, y: 8, width: 18, height: 18), context)
            let under = CGRect(x: (size.width - host.frame.width) / 2, y: 46, width: host.frame.width, height: host.frame.height)
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: -20), blur: 48, color: CGColor(gray: 0, alpha: 0.22))
            context.addPath(CGPath(roundedRect: under, cornerWidth: 14, cornerHeight: 14, transform: nil))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fillPath()
            context.restoreGState()
            context.addPath(CGPath(roundedRect: under, cornerWidth: 14, cornerHeight: 14, transform: nil))
            context.clip()
            ReadmeGifTests.draw(window, in: under, context)
        }
        try Self.write(picture, to: folder.appending(path: "menu-bar.png"))
    }

    /// Our own drawing of where the button is, not a photo of System Settings.
    private struct OpenAnyway: View {
        var body: some View {
            ZStack {
                Sky()
                VStack(alignment: .leading, spacing: 14) {
                    Text("System Settings  ›  Privacy & Security").font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.sub)
                    Color.line.frame(height: 1)
                    Text("Security").font(.system(size: 17, weight: .semibold))
                    HStack(spacing: 16) {
                        Text("“uxietranscribe” was blocked to protect your Mac.")
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("Open Anyway").fontWeight(.medium)
                            .padding(.horizontal, 14).frame(height: 32)
                            .background(Color.softFill, in: .capsule)
                            .overlay { Capsule().strokeBorder(Color.ring, lineWidth: 3).padding(-4) }
                    }
                    .padding(16)
                    .background(Color.side, in: .rect(cornerRadius: 14))
                }
                .font(.system(size: 14))
                .padding(24)
                .frame(width: 500)
                .background {
                    RoundedRectangle(cornerRadius: 20).fill(Color.page)
                        .shadow(color: .black.opacity(0.11), radius: 16, y: 10)
                }
            }
            .foregroundStyle(Color.ink)
            .frame(width: 600, height: 260)
            .environment(\.colorScheme, .light)
        }
    }

    @Test func openAnyway() throws {
        let renderer = ImageRenderer(content: OpenAnyway())
        renderer.scale = 2
        let drawn = try #require(renderer.cgImage)
        let size = CGSize(width: 600, height: 260)
        let picture = try Self.compose(size) { context in
            ReadmeGifTests.draw(drawn, in: CGRect(origin: .zero, size: size), context)
        }
        try Self.write(picture, to: folder.appending(path: "open-anyway.png"))
    }
}
