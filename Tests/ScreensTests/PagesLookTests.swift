import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// T53, the points of QA's walk on Meetings and Files, against `docs/mockup-9.html`.
@MainActor @Suite(.timeLimit(.minutes(5))) struct PagesLookTests {
    private func y(of words: String, in drawn: Drawn) async throws -> CGFloat {
        try await drawn.read(until: words)
        try await drawn.settle()
        return try #require(drawn.lines.first { $0.text.contains(words) }, "\(drawn.lines.map(\.text))").at.y
    }

    /// The colour at a point counted from the bottom left, in points, as `Drawn` reads words.
    private func colour(of drawn: Drawn, x: CGFloat, y: CGFloat) throws -> (Int, Int, Int) {
        let view = try #require(drawn.window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        let c = try #require(
            image.colorAt(x: Int(x * scale), y: Int((view.bounds.height - y) * scale))?.usingColorSpace(.sRGB))
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    private func near(_ a: (Int, Int, Int), _ hex: Int, _ by: Int = 8) -> Bool {
        abs(a.0 - (hex >> 16 & 0xFF)) <= by && abs(a.1 - (hex >> 8 & 0xFF)) <= by && abs(a.2 - (hex & 0xFF)) <= by
    }

    /// 4: "Stop meeting" is as high as "Record meeting", so the list stays where it is.
    @Test func theListStaysWhenARecordingStarts() async throws {
        let model = MeetingsPageTests().page([MeetingsPageTests.meeting("Made-up listed one")])
        let drawn = try await MeetingsPageTests().drawn(model)
        defer { drawn.close() }
        let before = try await y(of: "Made-up listed one", in: drawn)
        model.library.live = LiveMeeting(isRecording: true, elapsed: 5, me: [], them: [], notice: nil)
        try await drawn.read(until: "Stop meeting")
        let after = try await y(of: "Made-up listed one", in: drawn)
        #expect(abs(after - before) < 1, "\(before) \(after)")
    }

    /// 5: nothing under the title moves when renaming starts.
    @Test func nothingMovesWhenRenamingStarts() async throws {
        let meeting = MeetingsPageTests.meeting()
        let model = MeetingsPageTests().page([meeting])
        let drawn = try await MeetingsPageTests().drawn(model)
        defer { drawn.close() }
        let (line, text) = (try await y(of: "2 min", in: drawn), try await y(of: "Sounds good", in: drawn))
        model.askToRename(meeting)
        try await drawn.read(untilGone: "Copy")
        let (line2, text2) = (try await y(of: "2 min", in: drawn), try await y(of: "Sounds good", in: drawn))
        #expect(abs(line2 - line) < 1 && abs(text2 - text) < 1, "\(line) \(line2), \(text) \(text2)")
    }

    /// 10: the field is 330 wide, its words 12 inside, with the tick and the cross beside it.
    @Test func theRenameFieldIsNotTheWholeCard() async throws {
        let meeting = MeetingsPageTests.meeting()
        let model = MeetingsPageTests().page([meeting])
        let drawn = try await MeetingsPageTests().drawn(model)
        defer { drawn.close() }
        // Only now: a page forgets a half typed name as it opens.
        model.askToRename(meeting)
        try await drawn.read(untilGone: "Copy")
        try await drawn.settle()
        let field = try #require(drawn.find(NSTextField.self).first)
        #expect(abs(field.frame.width - 306) <= 6, "\(field.frame)")
    }

    /// 7: our white menu at the three dots, in the mockup's order, with icons, a line and Delete in red.
    @Test func theThreeDotsOpenOurMenu() throws {
        let meeting = MeetingsPageTests.meeting()
        let model = MeetingsPageTests().page([meeting])
        let menu = model.menu(for: meeting)
        #expect(menu.items.map(\.title) == ["Rename", "Show in Finder", "Transcribe again", "", "Delete"])
        #expect(menu.items.filter { !$0.isSeparatorItem }.allSatisfy { $0.image != nil })
        #expect(menu.items.filter { $0.identifier == .destructive }.map(\.title) == ["Delete"])

        let window = NSWindow(
            contentRect: CGRect(x: -4000, y: -4000, width: 600, height: 500), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let button = NSView(frame: CGRect(x: 520, y: 440, width: 30, height: 30))
        window.contentView?.addSubview(button)
        window.orderFrontRegardless()
        model.popUp(menu, button)
        let list = try #require(window.childWindows?.first?.contentView as? PopMenuView)
        #expect(list.rows.map(\.item.title) == ["Rename", "Show in Finder", "Transcribe again", "Delete"])
        list.keyDown(
            with: try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                    characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 53)))
        #expect(window.childWindows?.isEmpty != false)
    }

    /// 9: Cancel while a file waits is a light blue button.
    @Test func cancelIsAButton() async throws {
        let (model, _) = FilesPageTests().page([FilesPageTests.file("talk.mp4", .working(0.4), text: "")])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 492)
        defer { drawn.close() }
        try await drawn.read(until: "Cancel")
        try await drawn.settle()
        let words = try #require(drawn.lines.first { $0.text.contains("Cancel") })
        // Left of the word, inside the button's 15 of room.
        let spot = try colour(of: drawn, x: words.at.x - 33, y: words.at.y)
        #expect(near(spot, 0xE9F1FD), "\(spot)")
    }

    /// 12: the empty page's tile is white and the dashes blue.
    @Test func theEmptyFilesPage() async throws {
        let (model, _) = FilesPageTests().page([])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 492)
        defer { drawn.close() }
        try await drawn.read(until: "Drop a video")
        try await drawn.settle()
        let title = try #require(drawn.lines.first { $0.text.contains("Drop a video") })
        // The tile is 78 wide above the title; a spot near its left side, clear of the icon.
        let tile = try colour(of: drawn, x: 410 - 30, y: title.at.y + 22 + 14 + 39)
        #expect(near(tile, 0xFFFFFF, 3), "\(tile)")
        // Along the frame's top, 1 under it, the reddest-poor pixel is a dash.
        var dash = (255, 255, 255)
        for x in 60..<120 {
            let spot = try colour(of: drawn, x: CGFloat(x), y: 492 - 1)
            // Between the dashes nothing is painted, which reads as black.
            if spot != (0, 0, 0), spot.0 < dash.0 { dash = spot }
        }
        #expect(near(dash, 0x6F97CF, 14), "\(dash)")
    }

    /// 13: while a file is dragged over, its name is said.
    @Test func theDraggedFileIsNamed() async throws {
        var dragged = [URL(filePath: "/Made Up/made-up-walk.mp4")]
        let model = FilesModel(library: Library(), actions: FileActions(), dragged: { dragged })
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 492)
        defer { drawn.close() }
        model.isTargeted = true
        try await drawn.read(until: "made-up-walk.mp4")
        #expect(drawn.shows("Drop it to transcribe"))
        #expect(drawn.shows("made-up-walk.mp4"), "\(drawn.lines.map(\.text))")
        #expect(!drawn.shows("or wav"))

        model.isTargeted = false
        dragged = [URL(filePath: "/Made Up/a.mp4"), URL(filePath: "/Made Up/b.mp4")]
        model.isTargeted = true
        try await drawn.read(until: "2 files")
        #expect(drawn.shows("2 files"), "\(drawn.lines.map(\.text))")
    }

    @Test func theDragsPasteboardGivesTheFiles() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.writeObjects([URL(filePath: "/Made Up/made-up.mp4") as NSURL])
        #expect(FilesModel.files(on: pasteboard).map(\.lastPathComponent) == ["made-up.mp4"])
    }

    /// 15: the mockup's words for a meeting with only one side.
    @Test func onlyOneVoiceIsSaidInFull() async throws {
        let model = MeetingsPageTests().page([MeetingsPageTests.meeting(missing: [.them], stopped: .silence)])
        let drawn = try await MeetingsPageTests().drawn(model)
        defer { drawn.close() }
        try await drawn.read(until: "Only your voice")
        let all = drawn.lines.map(\.text).joined(separator: " ")
        #expect(all.contains("Only your voice was recorded."), "\(all)")
        #expect(all.contains("It stopped because nobody spoke"), "\(all)")
        #expect(MeetingText.missingLine([.me]) == "Only their voices were recorded.")
        #expect(MeetingText.missingLine([.me, .them]) == "No sound was recorded.")
        #expect(MeetingText.missingLine([]) == nil)
    }
}
