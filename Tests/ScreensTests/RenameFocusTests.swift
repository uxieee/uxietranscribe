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

    /// The buttons VoiceOver is given, by the name it reads out, as in `FilesPageTests`.
    private func button(_ name: String, in element: NSObject, depth: Int = 0) -> (() -> Void)? {
        func ask(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        if ask("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue,
            (ask("accessibilityLabel") as? String ?? ask("accessibilityTitle") as? String) == name
        {
            return { _ = element.perform(NSSelectorFromString("accessibilityPerformPress")) }
        }
        let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
        return children.lazy.compactMap { button(name, in: $0, depth: depth + 1) }.first
    }

    private func press(_ name: String, on window: NSWindow) throws {
        let content = try #require(window.contentView)
        let found = button(name, in: content)
        try #require(found != nil, "no button \(name)")
        found?()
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
            try press("Rename", on: main.window)
            await eventually { selected(main.window) != nil }
            #expect(selected(main.window) == "talk.mp4", "\(String(describing: main.window.firstResponder))")
            main.files.cancelRename()
            try await drawn.read(until: "Rename")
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
        try press("More", on: main.window)
        await eventually { main.window.childWindows?.isEmpty == false }
        let list = try #require(main.window.childWindows?.first?.contentView as? PopMenuView)
        #expect(list.rows.first?.accessibilityPerformPress() == true)
        await eventually { selected(main.window) != nil }
        #expect(selected(main.window) == "Made-up plan", "\(String(describing: main.window.firstResponder))")
    }
}
