import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// "New folder" and the field for a folder's name, read from what is drawn in a window off the screen. The sky is
/// taken at its darkest and its lightest, which no list reaches past.
@MainActor @Suite(.serialized) struct NewFolderTests {
    nonisolated static let skies = ["top", "bottom"]
    private static func colour(of sky: String) -> Color { sky == "top" ? .sky : .skyEnd }
    /// The list's own width in a window of the app's usual size.
    private static let width: CGFloat = 224

    private static func folders(_ names: [String]) throws -> (FoldersModel, FoldersModelTests.Scratch) {
        let data = FoldersModelTests.Scratch()
        let folders = FoldersModel(store: try data.store())
        for name in names {
            folders.startNew()
            folders.typed = name
            folders.keepName()
        }
        return (folders, data)
    }

    private static func shown(_ folders: FoldersModel, on sky: Color) async throws -> HoverTests.Pointing {
        let list = VStack(spacing: 1) {
            FolderList(folders: folders, items: [], others: [], word: "file") { _ in EmptyView() }
        }
        return try await HoverTests.Pointing(
            list.frame(width: width).frame(maxHeight: .infinity, alignment: .top).background(sky)
                .foregroundStyle(Color.ink), width: width, height: 200)
    }

    /// Every colour in a box of the picture, the box in points from the top left.
    private static func colours(_ shown: HoverTests.Pointing, _ box: CGRect) throws -> [(x: CGFloat, colour: Int)] {
        let image = try shown.picture()
        let scale = CGFloat(image.pixelsWide) / shown.size.width
        var found: [(CGFloat, Int)] = []
        for x in Int(box.minX * scale)..<Int(box.maxX * scale) {
            for y in Int(box.minY * scale)..<Int(box.maxY * scale) {
                let colour = try #require(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                func byte(_ part: CGFloat) -> Int { Int((part * 255).rounded()) }
                found.append(
                    (CGFloat(x) / scale,
                     byte(colour.redComponent) << 16 | byte(colour.greenComponent) << 8 | byte(colour.blueComponent)))
            }
        }
        return found
    }

    /// The contrast of the strongest mark in a box against what lies at `beside`.
    private static func strongest(_ shown: HoverTests.Pointing, _ box: CGRect, on beside: CGPoint) throws -> Double {
        let ground = try shown.colour(beside.x, beside.y)
        return try colours(shown, box).map { HoverTests.contrast($0.colour, ground) }.max() ?? 1
    }

    /// Where the first mark of a row begins, right of the folder's icon.
    private static func start(_ shown: HoverTests.Pointing, middle: CGFloat) throws -> CGFloat {
        let ground = try shown.colour(200, middle)
        let marks = try colours(shown, CGRect(x: 49, y: middle - 9, width: 40, height: 18))
            .filter { HoverTests.contrast($0.colour, ground) > 1.6 }
        return try #require(marks.map(\.x).min(), "nothing written there")
    }

    /// Whether those words are drawn. `find` records a failure where they aren't, even one that is expected.
    private static func reads(_ shown: HoverTests.Pointing, _ words: String) async throws -> Bool {
        let lines = try await TextReader.read(try #require(try shown.picture().cgImage))
        return lines.contains { $0.0.localizedCaseInsensitiveContains(words) }
    }

    private static func isNear(_ found: Int, _ wanted: Int) -> Bool {
        stride(from: 0, to: 24, by: 8).allSatisfy { abs((found >> $0 & 0xFF) - (wanted >> $0 & 0xFF)) <= 4 }
    }

    private static func hex(_ colour: Int) -> String { String(colour, radix: 16) }

    @Test func newFolderIsACapsuleOfItsOwnAtRest() async throws {
        let (folders, data) = try Self.folders(["Client"])
        _ = data
        let shown = try await Self.shown(folders, on: .sky)
        defer { shown.close() }
        let sky = 0x9CC6FB
        // White over the sky, a little over half.
        for point in [CGPoint(x: 20, y: 16), CGPoint(x: 204, y: 16), CGPoint(x: 112, y: 3), CGPoint(x: 112, y: 29)] {
            let found = try shown.colour(point.x, point.y)
            #expect(Self.isNear(found, 0xD2E5FD), "\(point): \(Self.hex(found))")
        }
        // Round-ended, and only 30 high: the corners, the sides and under it are bare sky.
        for point in [
            CGPoint(x: 5, y: 3), CGPoint(x: 219, y: 29), CGPoint(x: 1, y: 16), CGPoint(x: 112, y: 33),
        ] {
            let found = try shown.colour(point.x, point.y)
            #expect(Self.isNear(found, sky), "\(point): \(Self.hex(found))")
        }
    }

    @Test(arguments: skies)
    func newFoldersWordsAndIconStandOut(at: String) async throws {
        let sky = Self.colour(of: at)
        let (folders, data) = try Self.folders(["Client"])
        _ = data
        let shown = try await Self.shown(folders, on: sky)
        defer { shown.close() }
        let words = try await shown.find("New folder")
        let fill = CGPoint(x: 20, y: 16)
        #expect(try Self.strongest(shown, words, on: fill) >= 7, "the words")
        // Left of the words, which stand in the middle with it: the reader's box may take it in.
        let icon = CGRect(x: 62, y: 8, width: 24, height: 16)
        #expect(try Self.strongest(shown, icon, on: fill) >= 7, "the icon")
    }

    @Test func underThePointerItIsAllButWhite() async throws {
        let (folders, data) = try Self.folders([])
        _ = data
        let shown = try await Self.shown(folders, on: .sky)
        defer { shown.close() }
        let resting = try shown.colour(20, 16)
        try await shown.settle(at: CGPoint(x: 112, y: 16)) { try shown.colour(20, 16) != resting }
        let pointed = try shown.colour(20, 16)
        #expect(Self.isNear(pointed, 0xFAFCFF), "\(Self.hex(pointed))")
    }

    @Test(arguments: skies)
    func theFieldTakesTheButtonsPlaceInWhiteWithOneEdge(at: String) async throws {
        let sky = Self.colour(of: at)
        let (folders, data) = try Self.folders(["Folder"])
        _ = data
        folders.startNew()
        let shown = try await Self.shown(folders, on: sky)
        defer { shown.close() }
        let hint = try await shown.find("Folder name")
        #expect(try await !Self.reads(shown, "New folder"), "no lit row above the field")
        // White inside, the ring's blue all round, at the height of a folder's row.
        #expect(try shown.colour(16, 19) == 0xFFFFFF)
        #expect(try shown.colour(208, 19) == 0xFFFFFF)
        for point in [CGPoint(x: 1.5, y: 19), CGPoint(x: 222.5, y: 19), CGPoint(x: 150, y: 1.5), CGPoint(x: 150, y: 35.5)] {
            let found = try shown.colour(point.x, point.y)
            #expect(Self.isNear(found, 0x4B93EE), "\(point): \(Self.hex(found))")
        }
        #expect(try Self.strongest(shown, hint, on: CGPoint(x: 208, y: 19)) >= 4.5, "the hint")
        #expect(abs(hint.midY - 19) < 2, "\(hint)")
        // The folder's mark in front, as on a folder's row.
        #expect(try Self.strongest(shown, CGRect(x: 29, y: 11, width: 17, height: 16), on: CGPoint(x: 16, y: 19)) >= 7)
    }

    /// What is typed is ink, and begins where the folders' names begin, as the hint does.
    @Test func theFieldIsLevelWithTheFoldersNames() async throws {
        let (folders, data) = try Self.folders(["Folder"])
        _ = data
        folders.startNew()
        let shown = try await Self.shown(folders, on: .sky)
        defer { shown.close() }
        _ = try await shown.find("Folder name")
        let (hint, row) = (try Self.start(shown, middle: 19), try Self.start(shown, middle: 62))
        #expect(abs(hint - row) <= 0.5, "the hint at \(hint), the folder's name at \(row)")
        folders.typed = "Folder"
        try await Task.sleep(for: .milliseconds(300))
        let typed = try Self.start(shown, middle: 19)
        #expect(abs(typed - row) <= 0.5, "typed at \(typed), the folder's name at \(row)")
        #expect(
            try Self.strongest(shown, CGRect(x: 52, y: 11, width: 44, height: 16), on: CGPoint(x: 208, y: 19)) >= 7,
            "ink")
    }

    @Test func renamingAFolderTakesTheSameField() async throws {
        let (folders, data) = try Self.folders(["Folder", "Folder two"])
        _ = data
        folders.startRenaming(folders.folders[0])
        let shown = try await Self.shown(folders, on: .sky)
        defer { shown.close() }
        let next = try await shown.find("Folder two")
        // Where the folder's row was.
        #expect(try shown.colour(16, 62) == 0xFFFFFF)
        let edge = try shown.colour(1.5, 62)
        #expect(Self.isNear(edge, 0x4B93EE), "\(Self.hex(edge))")
        let (field, row) = (try Self.start(shown, middle: 62), try Self.start(shown, middle: next.midY))
        #expect(abs(field - row) <= 0.5, "the name at \(field), the next folder's at \(row)")
    }

    /// Gone while a folder is renamed it would look like a fault, right above the first one too.
    @Test(arguments: [0, 1])
    func theButtonStaysDrawnWhileAFolderIsRenamed(which: Int) async throws {
        let (folders, data) = try Self.folders(["Folder", "Folder two"])
        _ = data
        folders.startRenaming(folders.folders[which])
        let shown = try await Self.shown(folders, on: .sky)
        defer { shown.close() }
        #expect(try await Self.reads(shown, "New folder"))
        #expect(Self.isNear(try shown.colour(20, 16), 0xD2E5FD))
    }

    /// One field at a time: as with a click elsewhere, nothing of what was half typed is kept.
    @Test func pressingNewFolderEndsARenamingAndOpensTheNewField() async throws {
        let (folders, data) = try Self.folders(["Folder"])
        _ = data
        let list = VStack { FolderList(folders: folders, items: [], others: [], word: "file") { _ in EmptyView() } }
        let drawn = Drawn(list.frame(width: Self.width), width: Self.width, height: 200)
        defer { drawn.close() }
        func fields(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
        }
        func typing() -> NSTextView? { fields(drawn.window.contentView!).first?.currentEditor() as? NSTextView }
        folders.startRenaming(folders.folders[0])
        await eventually { typing() != nil }
        let editor = try #require(typing(), "the field has the keyboard")
        editor.insertText("Half typed", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await eventually { folders.typed == "Half typed" }
        #expect(folders.typed == "Half typed")
        try await drawn.read(until: "New folder")
        try drawn.click("New folder")
        await eventually { folders.naming == .new }
        #expect(folders.naming == .new)
        await eventually { fields(drawn.window.contentView!).count == 1 && typing() != nil }
        // Long enough for a field that is leaving to hand over what it held.
        try await Task.sleep(for: .milliseconds(300))
        #expect(fields(drawn.window.contentView!).map(\.stringValue) == [""])
        #expect(folders.typed == "")
        #expect(folders.folders.map(\.name) == ["Folder"])
    }

    /// The white row under an open folder is the one chosen: the field keeps clear of it.
    @Test func theRenamedFieldIsClearOfTheRowUnderIt() async throws {
        let (folders, data) = try Self.folders(["Folder"])
        _ = data
        let item = UUID()
        folders.put(item, in: folders.folders[0].id)
        folders.startRenaming(folders.folders[0])
        struct Chosen: View {
            @Namespace private var marker
            var body: some View { ListRow(title: "Made up", detail: "Today", isChosen: true, marker: marker) {} }
        }
        let list = VStack(spacing: 1) {
            FolderList(folders: folders, items: [item], others: [], word: "file") { _ in Chosen() }
        }
        let shown = try await HoverTests.Pointing(
            list.frame(width: Self.width).frame(maxHeight: .infinity, alignment: .top).background(Color.sky)
                .foregroundStyle(Color.ink), width: Self.width, height: 200)
        defer { shown.close() }
        // Down a column to the right of every word, from the field's middle.
        let column = try Self.colours(shown, CGRect(x: 150, y: 62, width: 0.5, height: 40))
        let image = try shown.picture()
        let pixel = shown.size.width / CGFloat(image.pixelsWide)
        let edge = try #require(column.lastIndex { Self.isNear($0.colour, 0x4B93EE) }, "no edge")
        let below = try #require(column[edge...].firstIndex { $0.colour == 0xFFFFFF }, "no white row under it")
        let gap = CGFloat(below - edge - 1) * pixel
        #expect(gap >= 4, "\(gap) points")
    }

    @Test(arguments: ["a new folder", "a folder renamed"])
    func nothingUnderTheFieldMoves(what: String) async throws {
        let (folders, data) = try Self.folders(["Folder", "Folder two"])
        _ = data
        let shown = try await Self.shown(folders, on: .sky)
        defer { shown.close() }
        let resting = try await shown.find("Folder two")
        if what == "a new folder" { folders.startNew() } else { folders.startRenaming(folders.folders[0]) }
        try await Task.sleep(for: .milliseconds(300))
        let open = try await shown.find("Folder two")
        #expect(abs(open.midY - resting.midY) <= 0.5, "from \(resting.midY) to \(open.midY)")
        folders.cancelName()
        try await Task.sleep(for: .milliseconds(300))
        let after = try await shown.find("Folder two")
        #expect(abs(after.midY - resting.midY) <= 0.5, "back at \(after.midY), from \(resting.midY)")
    }

    @Test(arguments: ["a new folder", "a folder renamed"])
    func returnKeepsTheNameAndEscapeLeavesIt(what: String) async throws {
        let (folders, data) = try Self.folders(["Folder"])
        _ = data
        let list = VStack { FolderList(folders: folders, items: [], others: [], word: "file") { _ in EmptyView() } }
        let drawn = Drawn(list.frame(width: Self.width), width: Self.width, height: 200)
        defer { drawn.close() }
        func fields(_ view: NSView) -> [NSTextField] {
            ((view as? NSTextField).map { [$0] } ?? []) + view.subviews.flatMap(fields)
        }
        for command in [#selector(NSResponder.cancelOperation(_:)), #selector(NSResponder.insertNewline(_:))] {
            if what == "a new folder" { folders.startNew() } else { folders.startRenaming(folders.folders[0]) }
            await eventually { fields(drawn.window.contentView!).first?.currentEditor() != nil }
            let field = try #require(fields(drawn.window.contentView!).first)
            let editor = try #require(field.currentEditor() as? NSTextView, "the field has the keyboard")
            editor.insertText("Made up", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            editor.doCommand(by: command)
            await eventually { folders.naming == nil }
            #expect(folders.naming == nil)
            let kept = command == #selector(NSResponder.insertNewline(_:))
            #expect(folders.folders.map(\.name).contains("Made up") == kept, "\(folders.folders.map(\.name))")
            await eventually { fields(drawn.window.contentView!).isEmpty }
        }
    }

    @Test(arguments: skies)
    func whyANameIsRefusedIsReadableUnderTheField(at: String) async throws {
        let sky = Self.colour(of: at)
        let (folders, data) = try Self.folders(["Folder"])
        _ = data
        folders.startNew()
        folders.typed = "Folder"
        folders.keepName()
        #expect(folders.problem == FoldersModel.nameTaken)
        let shown = try await Self.shown(folders, on: sky)
        defer { shown.close() }
        let words = try await shown.find("already")
        #expect(words.minY > 37, "under the field: \(words)")
        #expect(try Self.strongest(shown, words, on: CGPoint(x: 2, y: 190)) >= 4.5)
    }

    /// The other words that lie on the sky in these lists, the weakest of them.
    @Test(arguments: skies)
    func theWordsOfAListAreReadableOnTheSky(at: String) async throws {
        let sky = Self.colour(of: at)
        let (folders, data) = try Self.folders(["Empty"])
        _ = data
        struct Failed: View {
            @Namespace private var marker
            var body: some View {
                ListRow(
                    title: "Made up.mp3", detail: "It didn't work", isChosen: false, marker: marker, isError: true
                ) {}
            }
        }
        let list = VStack(spacing: 1) {
            FolderList(folders: folders, items: [], others: [], word: "file") { _ in EmptyView() }
            Failed()
            LeftOverRows(
                videos: [LeftOverVideo(id: UUID(), url: URL(filePath: "/made-up/Old call.mp4"), bytes: 1_000_000, hasPicture: true)],
                show: { _ in }, remove: { _ in })
        }
        let shown = try await HoverTests.Pointing(
            list.frame(width: Self.width).frame(maxHeight: .infinity, alignment: .top).background(sky)
                .foregroundStyle(Color.ink), width: Self.width, height: 420)
        defer { shown.close() }
        for words in [
            "Empty", "Nothing in here yet", "It didn't work", "Video without", "Show in Finder", "Remove",
        ] {
            let box = try await shown.find(words)
            #expect(try Self.strongest(shown, box, on: CGPoint(x: 1, y: box.midY)) >= 4.5, "\(words)")
        }
    }

    /// The button is still heard as "New folder", and the field by its name.
    @Test func voiceOverHearsTheButtonAndTheField() async throws {
        let (folders, data) = try Self.folders([])
        _ = data
        let list = VStack { FolderList(folders: folders, items: [], others: [], word: "file") { _ in EmptyView() } }
        VoiceOver.on()
        defer { VoiceOver.off() }
        let drawn = Drawn(list.frame(width: Self.width), width: Self.width, height: 120)
        defer { drawn.close() }
        try await drawn.read(until: "New folder")
        func elements(_ element: NSObject, depth: Int = 0) -> [NSObject] {
            let children = depth > 40 ? [] : (Self.ask(element, "accessibilityChildren") as? [NSObject] ?? [])
            return [element] + children.flatMap { elements($0, depth: depth + 1) }
        }
        func said(_ attribute: String) throws -> [String] {
            elements(try #require(drawn.window.contentView)).compactMap { Self.ask($0, attribute) as? String }
                .filter { !$0.isEmpty }
        }
        let resting = try said("accessibilityLabel")
        #expect(resting.contains("New folder"), "\(resting)")
        folders.startNew()
        try await drawn.read(until: "Folder name")
        let (labels, hints) = (try said("accessibilityLabel"), try said("accessibilityPlaceholderValue"))
        #expect(hints.contains("Folder name"), "hints \(hints)")
        // The button out of sight under the field isn't heard, and the folder's mark says nothing.
        #expect(!labels.contains { $0.localizedCaseInsensitiveContains("folder") }, "\(labels)")
    }

    private static func ask(_ element: NSObject, _ name: String) -> Any? {
        let selector = NSSelectorFromString(name)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
    }
}
