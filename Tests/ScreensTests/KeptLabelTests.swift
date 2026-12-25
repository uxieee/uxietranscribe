import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// "What is kept" says it once: it goes at the next click or Esc, and by itself.
/// One at a time: a click or a key sent to the app reaches every label's watch.
@MainActor @Suite(.serialized, .keyWindow) struct KeptLabelTests {
    private func open() async throws -> (Drawn, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        let model = AppModel()
        let history = HistoryModel(store: PagesTests.FakeStore([PagesTests.text("Made-up words.")], .none), app: model)
        let drawn = Drawn(
            HomePage(model: model, history: history, settings: settings, store: nil), width: 1_080, height: 636)
        try await drawn.read(until: "Last 5 texts")
        let title = try #require(drawn.lines.first { $0.text.contains("Last 5 texts") })
        // The "i" stands 8 after the title, which starts 24 inside a card of 768 in the middle. The reader's line may
        // take the "i" in with the title, so its middle says nothing about where the "i" is.
        let words = ("Last 5 texts" as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 15, weight: .semibold)])
        try drawn.click(at: CGPoint(x: (1_080 - 768) / 2 + 24 + words.width + 8 + 13, y: title.at.y))
        try await drawn.read(until: "Dictation audio is never saved")
        try #require(drawn.shows("Dictation audio is never saved"), "\(drawn.lines.map(\.text))")
        return (drawn, { drawn.close(); clean() })
    }

    @Test func itGoesByItself() async throws {
        let (drawn, done) = try await open()
        defer { done() }
        try await Task.sleep(for: .seconds(4.5))
        try await drawn.read(untilGone: "Dictation audio is never saved")
        #expect(!drawn.shows("Dictation audio is never saved"))
    }

    @Test(arguments: ["a click", "Esc"])
    func itGoesAtTheNext(cause: String) async throws {
        let (drawn, done) = try await open()
        defer { done() }
        let number = drawn.window.windowNumber
        let time = ProcessInfo.processInfo.systemUptime
        let event = cause == "Esc"
            ? NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: time, windowNumber: number, context: nil,
                characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)
            : NSEvent.mouseEvent(
                with: .leftMouseDown, location: CGPoint(x: 4, y: 4), modifierFlags: [], timestamp: time,
                windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        NSApplication.shared.sendEvent(try #require(event))
        // Well before it would go by itself.
        try await drawn.read(untilGone: "Dictation audio is never saved")
        #expect(!drawn.shows("Dictation audio is never saved"), "\(cause)")
    }
}
