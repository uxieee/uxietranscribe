import AppKit
import Contracts
import Speech
import Storage
import Testing

@testable import Screens

/// Opening the field for a name gives it the keyboard, with the name selected, also when another control had it
/// (VoiceOver, or Tab and Space). The windows stand far off the screen and never take the Mac's keyboard.
@MainActor @Suite(.timeLimit(.minutes(5)), .serialized) struct RenameFocusTests {
    /// The window the app makes, where "Home" or another control has the focus.
    private func window(_ page: Page, _ library: Library) throws -> (MainWindow, Drawn, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        let main = MainWindow(
            model: AppModel(), store: nil, models: ModelStore(root: FileManager.default.temporaryDirectory),
            settings: settings, microphones: { [] }, pages: Set(Page.allCases), library: library)
        main.place.page = page
        let drawn = Drawn(main.window)
        return (main, drawn, { drawn.close(); clean() })
    }

    /// What has the keyboard: the words in the field, when all of them are selected.
    private func selected(_ window: NSWindow) -> String? {
        guard let field = window.firstResponder as? NSTextView,
            field.selectedRange() == NSRange(location: 0, length: (field.string as NSString).length)
        else { return nil }
        return field.string
    }

    @Test func aFileBeingRenamedHasTheKeyboard() async throws {
        let library = Library()
        library.files = [FilesPageTests.file("talk.mp4")]
        let (main, drawn, done) = try window(.files, library)
        defer { done() }
        // What VoiceOver turns on, which makes SwiftUI describe itself.
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read(until: "talk.mp4")
        // Twice: a name given up and asked for again.
        for _ in 0..<2 {
            // Another control has the keyboard, as when the window has just opened.
            if main.window.firstResponder === main.window { main.window.selectNextKeyView(nil) }
            #expect(main.window.firstResponder !== main.window && !(main.window.firstResponder is NSText))
            // As VoiceOver does it: the three dots, then the entry of the list.
            let list = try await drawn.openMore()
            #expect(list.rows.first { $0.item.title == "Rename" }?.accessibilityPerformPress() == true)
            await eventually { selected(main.window) != nil }
            #expect(selected(main.window) == "talk.mp4", "\(String(describing: main.window.firstResponder))")
            main.files.cancelRename()
            await eventually { selected(main.window) == nil }
            try await drawn.read(until: "Copy")
        }
    }

    @Test func aMeetingBeingRenamedHasTheKeyboard() async throws {
        let library = Library()
        library.meetings = [MeetingsPageTests.meeting("Made-up plan")]
        let (main, drawn, done) = try window(.meetings, library)
        defer { done() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read(until: "Made-up plan")
        // As VoiceOver does it: the three dots, then the entry of the list.
        let list = try await drawn.openMore()
        #expect(list.rows.first?.accessibilityPerformPress() == true)
        await eventually { selected(main.window) != nil }
        #expect(selected(main.window) == "Made-up plan", "\(String(describing: main.window.firstResponder))")
    }
}
