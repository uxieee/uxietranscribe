import AppKit
import Contracts
import Testing

@testable import Screens

@MainActor @Suite struct MenuBarIconTests {
    /// The icon as a display with that many pixels to a point draws it.
    private func drawn(recording: Bool, pixels: Int) throws -> NSBitmapImageRep {
        let image = MenuBarIcon.image(isRecording: recording)
        let side = Int(image.size.width) * pixels
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = image.size
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        image.draw(in: CGRect(origin: .zero, size: image.size))
        return bitmap
    }

    @Test func itIsTheLogoInColourAndRedWhileRecording() throws {
        for (recording, isMostly) in [(false, \NSColor.blueComponent), (true, \NSColor.redComponent)] {
            #expect(!MenuBarIcon.image(isRecording: recording).isTemplate)
            #expect(MenuBarIcon.image(isRecording: recording).size == CGSize(width: 18, height: 18))
            // In the tile, under its top edge.
            let tile = try #require(try drawn(recording: recording, pixels: 2).colorAt(x: 18, y: 2))
            #expect(tile[keyPath: isMostly] > 0.8, "\(recording): \(tile)")
            #expect(tile.alphaComponent == 1)
        }
    }

    /// Three bars on a sharp display; the middle one alone where a point is one pixel.
    @Test func theSideBarsAreLeftOutAtOneX() throws {
        // How many separate light strokes a row through the bars crosses, the two arms of the u among them.
        func strokes(_ pixels: Int) throws -> Int {
            let bitmap = try drawn(recording: false, pixels: pixels)
            var (count, inside) = (0, false)
            for x in 0..<bitmap.pixelsWide {
                let light = try #require(bitmap.colorAt(x: x, y: bitmap.pixelsHigh * 9 / 24)).redComponent > 0.65
                if light && !inside { count += 1 }
                inside = light
            }
            return count
        }
        #expect(try strokes(2) == 5)
        #expect(try strokes(1) == 3)
    }

    /// A meeting's levels change many times a second; they draw no new icon.
    @Test func theSameWordsDrawNoNewIcon() async throws {
        let library = Library()
        library.live = LiveMeeting(isRecording: true, elapsed: 1, me: [], them: [], notice: nil)
        let item = StatusItem(
            model: AppModel(), open: { _ in }, fix: { _ in }, stop: {}, pages: Set(Page.allCases), library: library)
        defer { NSStatusBar.system.removeStatusItem(item.item) }
        let button = try #require(item.item.button)
        await eventually { button.image?.accessibilityDescription == "Recording a meeting" }
        let drawn = try #require(button.image)
        for n in 1...5 {
            library.live = LiveMeeting(
                isRecording: true, elapsed: Double(n), me: [Float(n) / 5], them: [], notice: nil)
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(button.image === drawn)
    }
}
