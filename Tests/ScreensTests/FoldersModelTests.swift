import AppKit
import Contracts
import CoreTransferable
import Foundation
import SQLite3
import Storage
import Testing
import UniformTypeIdentifiers

@testable import Screens

/// What the folders on Meetings and Files do, whichever page shows them.
@MainActor @Suite struct FoldersModelTests {
    /// A database in a folder of its own, gone with the test.
    final class Scratch {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-folders-\(UUID().uuidString)")
        lazy var url = folder.appending(path: "data.sqlite")
        func store() throws -> Store { try Store(url: url, calendar: { .current }) }
        deinit { try? FileManager.default.removeItem(at: folder) }
    }

    /// Writes past the store, as something else would.
    static func run(_ sql: String, on url: URL) throws {
        var database: OpaquePointer?
        try #require(sqlite3_open(url.path(percentEncoded: false), &database) == SQLITE_OK)
        defer { sqlite3_close(database) }
        try #require(sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func saved(_ store: Store, files: Int) throws -> [UUID] {
        try (0..<files).map { n in
            let file = FileText(
                id: UUID(), url: URL(filePath: "/Made Up/\(n).mp3"), addedAt: Date(), state: .done, text: "Made up")
            try store.save(file)
            return file.id
        }
    }

    private func made(_ model: FoldersModel, _ name: String) throws -> Folder {
        model.startNew()
        model.typed = name
        model.keepName()
        return try #require(model.folders.first { $0.name == name }, "\(model.folders.map(\.name))")
    }

    private func items(_ entries: [FoldersModel.Entry]) -> [UUID] {
        entries.compactMap { if case .item(let id, _) = $0 { id } else { nil } }
    }

    @Test func aNameIsKeptOrNot() throws {
        let data = Scratch()
        let model = FoldersModel(store: try data.store())
        _ = try made(model, "Made-up B")
        _ = try made(model, "Made-up A")
        #expect(model.folders.map(\.name) == ["Made-up A", "Made-up B"], "by name")
        #expect(model.naming == nil)
        // Nothing typed makes none.
        model.startNew()
        model.typed = "   "
        model.keepName()
        #expect(model.naming == nil && model.folders.count == 2 && model.problem == nil)
        // A name that is there is said, and the name stays to be changed.
        model.startNew()
        model.typed = "made-up a"
        model.keepName()
        #expect(model.problem == "You already have a folder with this name.")
        #expect(model.naming == .new && model.folders.count == 2)
        model.typed = "Made-up C"
        #expect(model.problem == nil)
        model.cancelName()
        #expect(model.naming == nil && model.folders.count == 2)
        // Renaming works the same way, and outlives a restart.
        model.startRenaming(model.folders[0])
        #expect(model.typed == "Made-up A")
        model.typed = "Made-up Z"
        model.keepName()
        #expect(FoldersModel(store: try data.store()).folders.map(\.name) == ["Made-up B", "Made-up Z"])
    }

    @Test func openAndClosedAreRemembered() throws {
        let data = Scratch()
        let model = FoldersModel(store: try data.store())
        let folder = try made(model, "Client")
        #expect(folder.isOpen)
        model.toggle(folder.id)
        #expect(model.folders.map(\.isOpen) == [false])
        #expect(FoldersModel(store: try data.store()).folders.map(\.isOpen) == [false])
    }

    /// Every item is listed once: in its folder, or below the folders when it is in none or its folder is not there.
    @Test func nothingBecomesInvisible() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 4)
        let model = FoldersModel(store: store)
        let (one, two) = (try made(model, "One"), try made(model, "Two"))
        model.put(files[0], in: one.id)
        model.put(files[1], in: two.id)
        model.put(files[2], in: two.id)
        var entries = model.entries(files, others: [], word: "meeting")
        #expect(items(entries) == [files[0], files[1], files[2], files[3]])
        #expect(
            entries == [
                .folder(try #require(model.folders.first), count: "1"), .item(files[0], indented: true),
                .folder(try #require(model.folders.last), count: "2"), .item(files[1], indented: true),
                .item(files[2], indented: true), .line, .item(files[3], indented: false),
            ])
        // A folder that can't be read is not there, and what was in it is in none.
        try Self.run("UPDATE folders SET id = 'not an id' WHERE name = 'Two'", on: data.url)
        model.load()
        entries = model.entries(files, others: [], word: "meeting")
        #expect(items(entries).sorted { $0.uuidString < $1.uuidString } == files.sorted { $0.uuidString < $1.uuidString })
        #expect(entries.contains(.item(files[1], indented: false)))
    }

    /// The marks can be read and their folders can't: what was in one is listed with those in none, on both pages.
    /// Gone by the mark alone, it would be on neither list.
    @Test func anItemWhoseFolderIsMissingIsListedWithThoseInNone() throws {
        let data = Scratch()
        let store = try data.store()
        let meetings = [UUID(), UUID()]
        let files = try saved(store, files: 2)
        let model = FoldersModel(store: store)
        let folder = try made(model, "Client")
        model.put(files[0], in: folder.id)
        model.put(meetings[0], in: folder.id)
        try Self.run("ALTER TABLE folders RENAME COLUMN is_open TO was_open", on: data.url)
        model.load()
        try #require(model.folders.isEmpty && model.placed.count == 2, "a mark without its folder")
        for (mine, others, word) in [(meetings, files, "file"), (files, meetings, "meeting")] {
            #expect(model.entries(mine, others: others, word: word) == mine.map { .item($0, indented: false) })
            #expect(model.visible(mine) == mine)
        }
    }

    @Test func aFoldersNumberCountsThisPageAndSaysWhatIsElsewhere() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 3)
        let model = FoldersModel(store: store)
        let folder = try made(model, "Client")
        func counts(_ mine: [UUID], _ others: [UUID]) -> [String] {
            model.entries(mine, others: others, word: "meeting").compactMap {
                if case .folder(_, let count) = $0 { count } else { nil }
            }
        }
        #expect(counts([], []) == [""])
        #expect(model.entries([], others: [], word: "meeting").last == .nothing(folder.id))
        model.put(files[0], in: folder.id)
        model.put(files[1], in: folder.id)
        #expect(counts(files, []) == ["2"])
        #expect(counts([files[2]], [files[0], files[1]]) == ["2 meetings"])
        #expect(counts([files[2]], [files[0]]) == ["1 meeting"])
        // Something is in it, only not here: no "nothing" line.
        #expect(!model.entries([files[2]], others: [files[0]], word: "meeting").contains(.nothing(folder.id)))
    }

    @Test func theNextAfterADeletionIsOneThatIsSeen() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 6)
        let model = FoldersModel(store: store)
        let (open, closed) = (try made(model, "Open"), try made(model, "Shut"))
        for n in [0, 2, 4] { model.put(files[n], in: open.id) }
        model.put(files[1], in: closed.id)
        model.put(files[3], in: closed.id)
        model.toggle(closed.id)
        // Below in the same folder, then above, then none: never one in another folder.
        #expect(model.next(after: files[2], in: files) == files[4])
        #expect(model.next(after: files[4], in: files) == files[2])
        #expect(model.next(after: files[5], in: files) == nil, "the only one in none")
        #expect(model.next(after: files[1], in: files) == nil, "its folder is shut")
        #expect(model.visible(files) == [files[0], files[2], files[4], files[5]])
    }

    @Test func aNewOneGoesWhereTheOneOnShowLies() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 4)
        let model = FoldersModel(store: store)
        let folder = try made(model, "Client")
        model.put(files[0], in: folder.id)
        model.toggle(folder.id)
        model.place([files[1], files[2]], beside: files[0])
        #expect(model.folder(of: files[1]) == folder.id && model.folder(of: files[2]) == folder.id)
        // A new one in a shut folder is seen.
        #expect(model.folders.map(\.isOpen) == [true])
        model.place([files[3]], beside: nil)
        #expect(model.folder(of: files[3]) == nil)
    }

    @Test func theQuestionNamesWhatStays() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 4)
        let model = FoldersModel(store: store)
        let folder = try made(model, "Client B")
        #expect(model.question(about: folder, meetings: [], files: files).detail == "Nothing is in it.")
        for n in 0..<3 { model.put(files[n], in: folder.id) }
        let asked = model.question(about: folder, meetings: [files[0]], files: [files[1], files[2]])
        #expect(asked.title == "Delete the folder “Client B”?")
        #expect(asked.detail == "1 meeting and 2 files stay, in no folder.")
        #expect(model.question(about: folder, meetings: [], files: [files[1]]).detail == "1 file stays, in no folder.")
        model.deleting = folder.id
        model.delete()
        #expect(model.folders.isEmpty && model.placed.isEmpty && model.deleting == nil)
        #expect(try store.files().count == 4)
    }

    /// Without a database there are no folders, and everything is listed as before.
    @Test func withoutADatabaseEverythingIsListed() {
        let model = FoldersModel(store: nil)
        let ids = [UUID(), UUID()]
        #expect(!model.isAvailable)
        #expect(model.entries(ids, others: [], word: "file") == ids.map { .item($0, indented: false) })
    }

    private struct Item: Identifiable { let id: UUID }

    @Test func theReaderShowsWhatIsChosenOrTheNewestSeen() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 3)
        let items = files.map(Item.init)
        let model = FoldersModel(store: store)
        let folder = try made(model, "Shut")
        model.put(files[0], in: folder.id)
        #expect(model.pick(.newest, from: items)?.id == files[0])
        model.toggle(folder.id)
        #expect(model.pick(.newest, from: items)?.id == files[1], "the newest is out of sight")
        // What is chosen stays, also in a shut folder; one that is gone gives way to the newest seen.
        #expect(model.pick(.item(files[0]), from: items)?.id == files[0])
        #expect(model.pick(.item(UUID()), from: items)?.id == files[1])
        // Nothing after a deletion, until one arrives that wasn't there.
        #expect(model.pick(.nothing(besides: Set(files)), from: items) == nil)
        let arrived = Item(id: UUID())
        #expect(model.pick(.nothing(besides: Set(files)), from: [arrived] + items)?.id == arrived.id)
        #expect(model.choice(afterDeleting: files[1], from: files) == .item(files[2]))
        // The only one in its folder: nothing, unless it turns out to be there still.
        #expect(model.choice(afterDeleting: files[0], from: files) == .nothing(besides: Set(files.dropFirst())))
    }

    @Test func thePagesKeepWhatTheyShowBeforeAMove() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 3)
        let model = FoldersModel(store: store)
        let folder = try made(model, "Client")
        var kept = 0
        model.willChange.append { kept += 1 }
        model.put(files[0], in: folder.id)
        model.toggle(folder.id)
        model.deleting = folder.id
        model.delete()
        #expect(kept == 3)
        // A new one is what will be shown: nothing is kept for it.
        let other = try made(model, "Other")
        model.put(files[0], in: other.id)
        kept = 0
        model.place([files[1]], beside: files[0])
        #expect(kept == 0 && model.folder(of: files[1]) == other.id)
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let item = try #require(menu.items.first { $0.title == title }, "\(menu.items.map(\.title))")
        _ = item.target?.perform(item.action, with: item)
    }

    @Test func moveToFolderOffersTheFoldersAndANewOne() throws {
        let data = Scratch()
        let store = try data.store()
        let files = try saved(store, files: 1)
        let model = FoldersModel(store: store)
        #expect(model.moveMenu(for: files[0]).items.map(\.title) == ["New folder"])
        let one = try made(model, "One")
        _ = try made(model, "Two")
        #expect(model.moveMenu(for: files[0]).items.map(\.title) == ["One", "Two", "", "New folder"])
        try choose("One", in: model.moveMenu(for: files[0]))
        #expect(model.folder(of: files[0]) == one.id)
        let menu = model.moveMenu(for: files[0])
        #expect(menu.items.map(\.title) == ["One", "Two", "No folder", "", "New folder"])
        #expect(menu.items.filter { $0.state == .on }.map(\.title) == ["One"])
        try choose("No folder", in: menu)
        #expect(model.folder(of: files[0]) == nil)
        // A new folder from here takes the item with it.
        try choose("New folder", in: model.moveMenu(for: files[0]))
        #expect(model.naming == .new)
        model.typed = "Three"
        model.keepName()
        #expect(model.folder(of: files[0]) == model.folders.first { $0.name == "Three" }?.id)
        // Given up, the item stays, and the next new folder takes nothing.
        try choose("New folder", in: model.moveMenu(for: files[0]))
        model.cancelName()
        let empty = try made(model, "Four")
        #expect(model.folder(of: files[0]) != empty.id)
    }

    /// No address, no text, nothing another app reads: the app's own kind alone.
    @Test func aDraggedRowCarriesOnlyTheAppsOwnMark() throws {
        let provider = NSItemProvider()
        provider.register(DraggedItem(id: UUID()))
        #expect(provider.registeredContentTypes == [DraggedItem.type])
        for other in [UTType.url, .fileURL, .plainText, .item, .data, .content] {
            #expect(!provider.hasItemConformingToTypeIdentifier(other.identifier), "\(other.identifier)")
        }
    }
}
