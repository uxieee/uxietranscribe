import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// How Meetings and Files look, detail by detail.
@MainActor @Suite(.timeLimit(.minutes(5))) struct PagesLookTests {
    /// Where the one line with those words stands. Words that stand twice are told apart by how far left they are.
    private func y(of words: String, in drawn: Drawn, leftOf edge: CGFloat = .infinity) async throws -> CGFloat {
        try await drawn.read(until: words)
        try await drawn.settle()
        let found = drawn.lines.filter { $0.text.contains(words) && $0.at.x < edge }
        try #require(found.count == 1, "\(drawn.lines.map(\.text))")
        return found[0].at.y
    }

    private func picture(of drawn: Drawn) throws -> (NSView, NSBitmapImageRep) {
        let view = try #require(drawn.window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return (view, image)
    }

    /// The rows of pixels from a height, counted in points from the bottom, down to the bottom.
    private func rows(of drawn: Drawn, below y: CGFloat) throws -> [Data] {
        let (view, image) = try picture(of: drawn)
        let first = Int((view.bounds.height - y) * CGFloat(image.pixelsHigh) / view.bounds.height)
        let pixels = try #require(image.bitmapData)
        return (first..<image.pixelsHigh).map {
            Data(bytes: pixels + $0 * image.bytesPerRow, count: image.pixelsWide * image.bitsPerPixel / 8)
        }
    }

    /// The colour at a point counted from the bottom left, in points, as `Drawn` reads words.
    private func colour(of drawn: Drawn, x: CGFloat, y: CGFloat) throws -> (Int, Int, Int) {
        let (view, image) = try picture(of: drawn)
        let scale = CGFloat(image.pixelsWide) / view.bounds.width
        let c = try #require(
            image.colorAt(x: Int(x * scale), y: Int((view.bounds.height - y) * scale))?.usingColorSpace(.sRGB))
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    private func near(_ a: (Int, Int, Int), _ b: (Int, Int, Int), _ by: Int = 3) -> Bool {
        abs(a.0 - b.0) <= by && abs(a.1 - b.1) <= by && abs(a.2 - b.2) <= by
    }

    /// "Stop meeting" is as high as "Record meeting", so the list stays where it is.
    @Test func theListStaysWhenARecordingStarts() async throws {
        let model = MeetingsPageTests().page([MeetingsPageTests.meeting("Made-up listed one")])
        let drawn = try await MeetingsPageTests().drawn(model)
        defer { drawn.close() }
        // The header says the name too; the list is the narrow column on the left.
        let before = try await y(of: "Made-up listed one", in: drawn, leftOf: 220)
        model.library.live = LiveMeeting(isRecording: true, elapsed: 5, me: [], them: [], notice: nil)
        try await drawn.read(until: "Stop meeting")
        let after = try await y(of: "Made-up listed one", in: drawn, leftOf: 220)
        #expect(abs(after - before) < 1, "\(before) \(after)")
    }

    /// Nothing under the title moves when renaming starts: under the title's row not one pixel changes.
    @Test func nothingMovesWhenRenamingStarts() async throws {
        let meeting = MeetingsPageTests.meeting()
        let model = MeetingsPageTests().page([meeting])
        let drawn = try await MeetingsPageTests().drawn(model)
        defer { drawn.close() }
        // The list says "2 min" too; only the header's line begins "Today at". From just above it to the bottom.
        let top = try await y(of: "Today at", in: drawn) + 8
        let before = try rows(of: drawn, below: top)
        model.askToRename(meeting)
        try await drawn.read(untilGone: "Copy")
        try await drawn.settle()
        let after = try rows(of: drawn, below: top)
        let changed = before.indices.filter { before[$0] != after[$0] }
        #expect(changed.isEmpty, "\(changed.count) rows of pixels changed, the first \(changed.first ?? 0) under the top")
    }

    /// The field is 330 wide, its words 12 inside, with the tick and the cross beside it.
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

    /// Our white menu at the three dots, in the mockup's order, with icons, a line and Delete in red.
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
        let wanted = try Drawn.patch(0xE9F1FD)
        #expect(near(spot, wanted), "\(spot), a patch \(wanted)")
    }

    /// The empty page's tile is white and the dashes blue.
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
        let white = try Drawn.patch(0xFFFFFF)
        #expect(near(tile, white), "\(tile), a patch \(white)")
        // Along the frame's top, 1 under it, the reddest-poor pixel is a dash.
        var dash = (255, 255, 255)
        for x in 60..<120 {
            let spot = try colour(of: drawn, x: CGFloat(x), y: 492 - 1)
            // Between the dashes nothing is painted, which reads as black.
            if spot != (0, 0, 0), spot.0 < dash.0 { dash = spot }
        }
        let blue = try Drawn.patch(0x6F97CF)
        // A dash is a thin line with soft edges, so it has more room than a fill.
        #expect(near(dash, blue, 14), "\(dash), a patch \(blue)")
    }

    /// While a file is dragged over, its name is said.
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

    /// The mockup's words for a meeting with only one side.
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
