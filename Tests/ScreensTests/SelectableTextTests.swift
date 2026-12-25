import AppKit
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct SelectableTextTests {
    /// Copying from an open text gives the words only, not the app's font and colour, which in dark mode
    /// would arrive as near-white words on a white page.
    @Test func copyingFromAnOpenTextGivesPlainTextOnly() async throws {
        let drawn = Drawn(SelectableText(text: "Made-up words", onDelete: {}), width: 300, height: 60)
        defer { drawn.close() }
        try await drawn.read()
        let text = try #require(drawn.find(NSTextView.self).first)
        #expect(!text.writablePasteboardTypes.contains(.rtf))
        // What ⌘C and the menu write, on a pasteboard of its own.
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        text.selectAll(nil)
        pasteboard.declareTypes(text.writablePasteboardTypes, owner: nil)
        #expect(text.writeSelection(to: pasteboard, types: text.writablePasteboardTypes))
        #expect(pasteboard.string(forType: .string) == "Made-up words")
        #expect(pasteboard.data(forType: .rtf) == nil)
    }
}
