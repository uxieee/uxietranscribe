import AppKit
import Contracts
import Speech
import Storage
import Testing

@testable import Screens

/// The three window buttons stand on a bar of their own, as far in as the bar on the right.
@MainActor @Suite(.timeLimit(.minutes(5))) struct WindowButtonsTests {
    /// The window's content as it is now, one pixel to a point.
    private func picture(_ window: NSWindow) throws -> NSBitmapImageRep {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// How red a point is, counted from the top left: the bar is far redder than the sky under it.
    private func red(_ image: NSBitmapImageRep, _ x: Int, _ y: Int) throws -> Int {
        Int((try #require(image.colorAt(x: x, y: y)).redComponent * 255).rounded())
    }

    /// Whether the bar is behind the three buttons: just inside both its ends, against the sky just outside.
    private func isThere(_ window: NSWindow) throws -> Bool {
        let image = try picture(window)
        let sky = try red(image, 7, 31)
        let ends = [try red(image, 18, 31), try red(image, 88, 31)]
        let beyond = try red(image, 100, 31)
        return ends.allSatisfy { $0 - sky > 30 } && beyond - sky < 15
    }

    private func expectTheButtonsInItsMiddle(_ window: NSWindow) throws {
        let frames = try [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].map {
            let button = try #require(window.standardWindowButton($0))
            return button.convert(button.bounds, to: nil)
        }
        let all = frames.dropFirst().reduce(frames[0]) { $0.union($1) }
        #expect(all.midX == NSWindow.buttonsBar.midX, "\(frames)")
        #expect(abs(window.frame.height - all.midY - NSWindow.buttonsBar.midY) <= 0.5, "\(frames)")
    }

    /// The bar on the right ends 14 points from the window's edge, and both stand 12 from the top, 39 high.
    @Test func theButtonsBarIsAsFarInAsTheBarOnTheRight() {
        #expect(NSWindow.buttonsBar == CGRect(x: 14, y: 12, width: 78, height: 39))
    }

    @Test(arguments: [820.0, 1_080.0])
    func theMainWindowsButtonsStandOnABar(width: Double) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases))
        main.window.setContentSize(CGSize(width: width, height: 560))
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        try await drawn.read(until: "Home")
        try expectTheButtonsInItsMiddle(main.window)
        #expect(try isThere(main.window))
        // Nothing else comes near: sky between it and the pages in the middle.
        let pages = try #require(drawn.lines.first { $0.text.contains("Home") })
        #expect(pages.at.x > NSWindow.buttonsBar.maxX + 40, "\(pages)")
        let image = try picture(main.window)
        let sky = try red(image, 7, 31)
        for x in [96, 120, 160] {
            let here = try red(image, x, 31)
            #expect(here - sky < 15, "\(x)")
        }
    }

    /// In full screen macOS takes the buttons away, so no empty bar stays.
    @Test func inFullScreenTheBarGoesWithTheButtons() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases))
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        try await drawn.read(until: "Home")
        NotificationCenter.default.post(name: NSWindow.willEnterFullScreenNotification, object: main.window)
        try await drawn.read()
        #expect(try !isThere(main.window))
        NotificationCenter.default.post(name: NSWindow.didExitFullScreenNotification, object: main.window)
        try await drawn.read()
        #expect(try isThere(main.window))
    }

    @Test func setupsButtonsStandOnTheSameBar() async throws {
        try await SetupTests().withDefaults { defaults in
            let setup = SetupWindow(
                flow: SetupFlow(checks: SetupTests.Mac().checks, defaults: defaults), actions: SetupActions(),
                settings: SettingsStore(defaults: defaults), microphones: { [] })
            setup.show()
            let drawn = Drawn(setup.window)
            defer { drawn.close() }
            try await drawn.read(until: "Allow the microphone")
            try expectTheButtonsInItsMiddle(setup.window)
            #expect(try isThere(setup.window))
        }
    }
}
