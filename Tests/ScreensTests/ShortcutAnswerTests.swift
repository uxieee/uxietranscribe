import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// A key that can't be the shortcut is answered beside the field, with what to hold drawn as keys.
/// With `UXIE_PICTURES=<folder>` every answer is kept as a picture.
@MainActor @Suite(.timeLimit(.minutes(5))) struct ShortcutAnswerTests {
    /// The keys pressed, and what the answer must show.
    static let refusals: [(name: String, key: UInt16, flags: UInt64, words: [String])] = [
        ("needs-modifier", 40, 0, ["Hold", "control", "option", "command", "with"]),
        ("paste", 9, ShortcutKeys.command, ["command", "used for", "pasting"]),
        ("esc", 53, ShortcutKeys.control, ["esc", "used for", "stopping"]),
    ]

    private func waiting(for key: UInt16, _ flags: UInt64) -> ShortcutRecorder {
        let recorder = ShortcutRecorder(onCapturing: { _ in })
        recorder.start { _ in }
        recorder.handle(key, flags, isKey: true)
        return recorder
    }

    @Test func theAnswerNamesTheKeyAndReadsAsASentence() {
        #expect(ShortcutRefusal.needsModifier("K").sentence == "Hold control, option or command with K.")
        #expect(ShortcutRefusal.pasteIsTaken.sentence == "Command V is used for pasting.")
        #expect(ShortcutRefusal.escIsTaken.sentence == "Esc is used for stopping.")
        // The key that was pressed is drawn as a key, like those to hold.
        #expect(ShortcutRefusal.needsModifier("K").parts.last == .key("K"))
    }

    /// The page of the narrowest window and of the one it opens with.
    @Test(arguments: [820.0, 1_080.0], 0..<3)
    func theSettingsPageAnswersBesideTheField(width: Double, refusal: Int) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (name, key, flags, words) = Self.refusals[refusal]
        // A word of the answer that stands nowhere else on the page.
        let own = ["with", "used for", "stopping"][refusal]
        let recorder = waiting(for: key, flags)
        defer { recorder.stop() }
        let drawn = Drawn(
            SettingsPage(settings: settings, microphones: [], recorder: recorder, clipboardBlocked: false)
                .background(Color.page), width: width, height: 560)
        defer { drawn.close() }
        try await drawn.read(until: "Press a key")
        try await drawn.settle()
        for word in words + ["Press a key", "Cancel", "Esc gives up"] {
            #expect(drawn.shows(word), "\(word): \(drawn.lines.map(\.text))")
        }
        // Left of the field and level with it, not under the setting's name.
        let field = try #require(drawn.lines.first { $0.text.contains("Press a key") }, "\(drawn.lines.map(\.text))")
        let title = try #require(drawn.lines.first { $0.text.contains("Shortcut") && $0.at.x > 200 })
        let line = try #require(
            drawn.lines.first { $0.text.localizedCaseInsensitiveContains(own) }, "\(drawn.lines.map(\.text))")
        #expect(line.at.x < field.at.x && line.at.x > title.at.x + 60, "\(line) \(field) \(title)")
        #expect(abs(line.at.y - field.at.y) < 34, "\(line) \(field)")
        try drawn.keep("shortcut-\(name)-settings-\(Int(width))")
    }

    @Test(arguments: 0..<3)
    func theMenuBarWindowGivesTheSameAnswer(refusal: Int) async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let (name, key, flags, words) = Self.refusals[refusal]
        let recorder = waiting(for: key, flags)
        defer { recorder.stop() }
        let drawn = Drawn(
            PanelSettings(
                parts: PanelSettingsParts(settings: settings, microphones: { [] }, recorder: recorder), back: {},
                clipboardBlocked: false
            )
            .padding(12).background(Color.page).foregroundStyle(Color.ink).font(.system(size: 14)),
            width: PanelView.width, height: 440)
        defer { drawn.close() }
        try await drawn.read(until: "Press a key")
        try await drawn.settle()
        for word in words + ["Press a key"] { #expect(drawn.shows(word), "\(word): \(drawn.lines.map(\.text))") }
        try drawn.keep("shortcut-\(name)-menu-bar")
    }
}
