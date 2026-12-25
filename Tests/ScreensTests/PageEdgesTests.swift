import AppKit
import Contracts
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// The mockup's edges, the same on every page with a list: the list's top and left, and the card beside it.
@MainActor struct PageEdgesTests {
    @Test(arguments: [Page.meetings, .files, .settings])
    func theCardStartsAt264(page: Page) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        // Without a file, Files is one card for dropping one on.
        let library = Library()
        library.files = [
            FileText(id: UUID(), url: URL(filePath: "/nowhere/made-up.mp3"), addedAt: Date(), state: .done, text: "Made-up.")
        ]
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases), library: library)
        defer { main.window.close() }
        main.place.page = page
        main.window.setContentSize(CGSize(width: 1080, height: 700))
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        let view = try #require(main.window.contentView)
        // Drawn again until it is there: a busy Mac takes a while over a window's first drawing.
        var left: CGFloat?
        for _ in 0..<50 where abs((left ?? 0) - 264) > 1 {
            try await Task.sleep(for: .milliseconds(200))
            left = try Self.cardsLeft(in: view)
        }
        #expect(abs((left ?? 0) - 264) <= 1, "\(String(describing: left))")
    }

    /// The first white on the middle line, in points: below every list's last row, and the same whichever way up
    /// the picture is kept.
    private static func cardsLeft(in view: NSView) throws -> CGFloat? {
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let row = image.pixelsHigh / 2
        let first = (0..<image.pixelsWide).first { x in
            guard let c = image.colorAt(x: x, y: row)?.usingColorSpace(.sRGB) else { return false }
            return min(c.redComponent, c.greenComponent, c.blueComponent) > 0.98
        }
        return first.map { CGFloat($0) * view.bounds.width / CGFloat(image.pixelsWide) }
    }
}
