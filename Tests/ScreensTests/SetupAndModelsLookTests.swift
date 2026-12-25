import AppKit
import Contracts
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// T53, the points of QA's walk on Models and in setup, against `docs/mockup-9.html`.
@MainActor @Suite(.timeLimit(.minutes(5))) struct SetupAndModelsLookTests {
    /// A setup that has got as far as the given step, drawn.
    private func setup(
        _ set: (SetupTests.Mac) -> Void, body: @MainActor (Drawn) async throws -> Void
    ) async throws {
        try await SetupTests().withDefaults { defaults in
            let mac = SetupTests.Mac()
            set(mac)
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            await flow.refresh()
            let view = SetupView(
                flow: flow, actions: SetupActions(), settings: SettingsStore(defaults: defaults),
                microphones: { [] }, clipboardBlocked: false)
            let drawn = Drawn(view, width: SetupView.width, height: SetupView.height)
            defer { drawn.close() }
            try await body(drawn)
        }
    }

    private static func ready(_ mac: SetupTests.Mac) {
        (mac.microphone, mac.canPost, mac.keyArrived, mac.model) = (.allowed, true, true, .ready)
    }

    /// The colour at a point counted from the top left, in points.
    private func colour(of drawn: Drawn, x: CGFloat, y: CGFloat) throws -> (Int, Int, Int) {
        let view = try #require(drawn.window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        let c = try #require(image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB))
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    /// 17: macOS set to always show scroll bars put a grey track in the empty box.
    @Test func setupsBoxHasNoScrollTrack() async throws {
        try await setup(Self.ready) { drawn in
            try await drawn.read(until: "Try it")
            try await drawn.settle()
            // The box's own scroll view, inside the step's.
            let box = try #require(SetupTests.box(in: drawn.window)?.enclosingScrollView)
            #expect(!box.hasVerticalScroller)
        }
    }

    /// 18: no triangle anywhere in the app, and what went wrong stands in the middle like the rest.
    @Test func noTriangle() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/Screens")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        for case let file as URL in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("exclamationmark.triangle"), "\(file.lastPathComponent)")
        }
    }

    @Test(arguments: [true, false]) func setupsMessagesStandInTheMiddle(downloadFailed: Bool) async throws {
        try await setup({ mac in
            Self.ready(mac)
            if downloadFailed { mac.model = .failed("Made-up failure.") } else { mac.microphone = .denied }
        }) { drawn in
            let words = downloadFailed ? "Made-up failure" : "turned off"
            try await drawn.read(until: words)
            try await drawn.settle()
            let line = try #require(drawn.lines.first { $0.text.contains(words) }, "\(drawn.lines.map(\.text))")
            // The icon stands before the words, so their middle is a little to the right of the window's.
            #expect(abs(line.at.x - SetupView.width / 2) < 24, "\(line)")
        }
    }

    /// 23: the cross on the ink card is quiet, as in the rows, not a white button.
    @Test func theCrossOnTheInkCardIsQuiet() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let models = ModelsModel(store: nil, settings: settings)
        models.statuses[settings.value.model] = .preparing
        let drawn = Drawn(ModelsPage(models: models, settings: settings), width: 1_000, height: 640)
        defer { drawn.close() }
        try await drawn.read(until: "Getting ready")
        try await drawn.settle()
        let words = try #require(drawn.lines.first { $0.text.contains("Getting ready") })
        // The card ends at 930 and has 28 inside: the cross's button ends at 902. Its middle line is just under
        // "Getting ready". Left of the cross itself, inside the button.
        let spot = try colour(of: drawn, x: 874, y: 640 - words.at.y + 9)
        #expect(spot.0 < 80 && spot.2 < 100, "\(spot)")
    }

    /// 25: the three buttons stand where the main window has them, also after macOS has laid the bar out again.
    @Test func setupsWindowButtonsStandAsInTheMainWindow() async throws {
        try await SetupTests().withDefaults { defaults in
            let setup = SetupWindow(
                flow: SetupFlow(checks: SetupTests.Mac().checks, defaults: defaults), actions: SetupActions(),
                settings: SettingsStore(defaults: defaults), microphones: { [] })
            defer { setup.window.close() }
            @MainActor func expect(_ when: String) throws {
                let close = try #require(setup.window.standardWindowButton(.closeButton))
                let frame = close.convert(close.bounds, to: nil)
                #expect(frame.minX == NSWindow.buttonInset, "\(when): \(frame)")
                #expect(abs(setup.window.frame.height - frame.midY - NSWindow.buttonCentre) <= 0.5, "\(when): \(frame)")
            }
            try expect("made")
            setup.window.title = "Another title"
            try expect("a new title")
            setup.window.becomeKey()
            try expect("key")
        }
    }

    /// 25: four round dots, the one on show ink and the others light blue.
    @Test func fourRoundDots() async throws {
        try await setup({ mac in
            Self.ready(mac)
            mac.model = .absent
        }) { drawn in
            try await drawn.read(until: "Get the speech model")
            try await drawn.settle()
            // 7 wide, 8 apart, centred; their middle 33.5 above the bottom.
            let y = SetupView.height - 33.5
            let centres = (0..<4).map { SetupView.width / 2 - 22.5 + CGFloat($0) * 15 }
            for (i, x) in centres.enumerated() {
                let dot = try colour(of: drawn, x: x, y: y)
                let wanted = i == 2 ? (0x0C, 0x1B, 0x33) : (0xB5, 0xCD, 0xEF)
                #expect(
                    abs(dot.0 - wanted.0) < 14 && abs(dot.1 - wanted.1) < 14 && abs(dot.2 - wanted.2) < 14,
                    "dot \(i): \(dot)")
                // A dot, not a long one: nothing of it 5 points to the side.
                let beside = try colour(of: drawn, x: x + 6, y: y)
                #expect(abs(beside.0 - wanted.0) > 14 || abs(beside.2 - wanted.2) > 14, "beside \(i): \(beside)")
            }
        }
    }

    /// 26: the mockup's icons: an arrow into a tray for a download, and a simple key.
    @Test func theIconsAreTheMockups() {
        #expect(ModelsPage.downloadSymbol == "square.and.arrow.down")
        #expect(SetupView.symbol(.model) == ModelsPage.downloadSymbol)
        // No symbol of macOS's: the key is drawn, a box with three dots and a bar.
        #expect(SetupView.symbol(.keyAccess) == nil)
    }
}
