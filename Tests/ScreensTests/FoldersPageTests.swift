import AppKit
import Contracts
import Foundation
import Storage
import SwiftUI
import Testing

@testable import Screens

/// What the Meetings and Files pages do because of the folders.
@MainActor @Suite struct FoldersPageTests {
    private static func meeting(_ name: String) -> Meeting {
        Meeting(
            id: UUID(), name: name, startedAt: Date(), seconds: 60, hasVideo: false, missing: [], stopReason: nil,
            state: .done, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
    }

    private static func file(_ name: String, state: WorkState = .done, text: String = "Made up") -> FileText {
        FileText(id: UUID(), url: URL(filePath: "/Made Up/\(name)"), addedAt: Date(), state: state, text: text)
    }

    /// Folders in a database of their own, gone with the test.
    private static func folders() throws -> (FoldersModel, FoldersModelTests.Scratch) {
        let data = FoldersModelTests.Scratch()
        return (FoldersModel(store: try data.store()), data)
    }

    private static func folder(_ name: String, in folders: FoldersModel) throws -> UUID {
        folders.startNew()
        folders.typed = name
        folders.keepName()
        return try #require(folders.folders.first { $0.name == name }).id
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let item = try #require(menu.items.first { $0.title == title }, "\(menu.items.map(\.title))")
        _ = item.target?.perform(item.action, with: item)
    }

    /// A question and a half typed name belong to the visit that made them: the page, opened again, has neither.
    @Test(arguments: ["a folder's removal", "a new folder's name", "a meeting's removal", "a meeting's name"])
    func nothingAskedOrHalfTypedOutlivesTheMeetingsPage(_ what: String) async throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.meetings = [Self.meeting("a")]
        let model = MeetingsModel(library: library, actions: MeetingActions(), folders: folders)
        let folder = try Self.folder("Client", in: folders)
        let id = library.meetings[0].id
        switch what {
        case "a folder's removal": folders.deleting = folder
        case "a new folder's name":
            folders.startNew()
            folders.typed = "Half a na"
        case "a meeting's removal": model.askToDelete(id)
        default: (model.renaming, model.newName) = (id, "Half a na")
        }
        func isLeft() -> Bool {
            folders.deleting != nil || folders.naming != nil || model.deleting != nil || model.renaming != nil
        }
        #expect(isLeft())
        // The page as it appears on the next visit.
        let drawn = Drawn(MeetingsPage(model: model), width: 792, height: 690)
        defer { drawn.close() }
        await eventually { !isLeft() }
        #expect(!isLeft())
    }

    @Test func aDeletedMeetingsPlaceIsTakenInItsFolder() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.meetings = ["a", "b", "c", "d"].map(Self.meeting)
        let ids = library.meetings.map(\.id)
        let model = MeetingsModel(
            library: library,
            actions: MeetingActions(delete: { id in library.meetings.removeAll { $0.id == id } }), folders: folders)
        let folder = try Self.folder("Client", in: folders)
        folders.put(ids[0], in: folder)
        folders.put(ids[2], in: folder)
        model.select(ids[0])
        model.askToDelete(ids[0])
        model.delete()
        #expect(model.shown?.id == ids[2], "the next in the same folder, not the next in the list")
        model.askToDelete(ids[2])
        model.delete()
        #expect(model.shown == nil, "nothing is left in that folder")
        // One that arrives is shown.
        library.meetings.insert(Self.meeting("e"), at: 0)
        #expect(model.shown?.id == library.meetings[0].id)
    }

    @Test func aDeletedFilesPlaceIsTakenInItsFolder() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.files = ["a.mp3", "b.mp3", "c.mp3"].map { Self.file($0) }
        let ids = library.files.map(\.id)
        let model = FilesModel(
            library: library, actions: FileActions(delete: { id in library.files.removeAll { $0.id == id } }),
            folders: folders)
        let folder = try Self.folder("Client", in: folders)
        folders.put(ids[0], in: folder)
        folders.put(ids[2], in: folder)
        model.select(ids[2])
        model.deleting = ids[2]
        model.delete()
        #expect(model.shown?.id == ids[0], "the one above, in the same folder")
        model.deleting = ids[0]
        model.delete()
        #expect(model.shown == nil)
    }

    /// Closing the folder of the one being read leaves it on the page.
    @Test func closingAFolderLeavesThePageAsItIs() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.meetings = ["a", "b"].map(Self.meeting)
        library.files = ["a.mp3", "b.mp3"].map { Self.file($0) }
        let meetings = MeetingsModel(library: library, actions: MeetingActions(), folders: folders)
        let files = FilesModel(library: library, actions: FileActions(), folders: folders)
        let folder = try Self.folder("Client", in: folders)
        folders.put(library.meetings[0].id, in: folder)
        folders.put(library.files[0].id, in: folder)
        folders.toggle(folder)
        folders.toggle(folder)
        #expect(meetings.shown?.id == library.meetings[0].id)
        folders.toggle(folder)
        #expect(meetings.shown?.id == library.meetings[0].id)
        #expect(files.shown?.id == library.files[0].id)
    }

    @Test func aMeetingRecordedFromThePageGoesBesideTheOneOnShow() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.meetings = [Self.meeting("a")]
        let old = library.meetings[0].id
        let new = Self.meeting("new")
        var started = 0
        var actions = MeetingActions(start: { started += 1 })
        actions.startHere = { made in
            library.meetings.insert(new, at: 0)
            made(new.id)
        }
        let model = MeetingsModel(library: library, actions: actions, folders: folders)
        let folder = try Self.folder("Client", in: folders)
        folders.put(old, in: folder)
        folders.toggle(folder)
        model.select(old)
        model.record()
        #expect(folders.folder(of: new.id) == folder && started == 0)
        #expect(folders.folders.map(\.isOpen) == [true], "it is seen")
        // Without it the meeting starts as before, and goes into none.
        let plain = MeetingsModel(library: library, actions: MeetingActions(start: { started += 1 }), folders: folders)
        plain.record()
        #expect(started == 1)
    }

    /// The folder can go while the meeting starts, or the database can refuse: the meeting is there all the same.
    @Test(arguments: ["gone", "refused"])
    func aFolderThatCantTakeItNeverStopsAMeeting(how: String) throws {
        let (folders, data) = try Self.folders()
        let library = Library()
        library.meetings = [Self.meeting("a")]
        let old = library.meetings[0].id
        let new = Self.meeting("new")
        var made: ((UUID) -> Void)?
        var actions = MeetingActions()
        actions.startHere = { said in
            library.meetings.insert(new, at: 0)
            made = said
        }
        let model = MeetingsModel(library: library, actions: actions, folders: folders)
        let folder = try Self.folder("Client", in: folders)
        folders.put(old, in: folder)
        model.select(old)
        model.record()
        if how == "gone" {
            folders.deleting = folder
            folders.delete()
        } else {
            try FoldersModelTests.run("DROP TABLE folder_items", on: data.url)
        }
        let said = try #require(made)
        said(new.id)
        #expect(folders.folder(of: new.id) == nil)
        // Nobody asked for a move, and "couldn't be saved" would read as if it were the meeting.
        #expect(folders.problem == nil)
        #expect(library.meetings.map(\.id) == [new.id, old])
        #expect(folders.entries(library.meetings.map(\.id), others: [], word: "file").contains(.item(new.id, indented: false)))
    }

    /// A move or a folder's removal that can't be saved is said on the list, and everything stays where it was.
    @Test(arguments: [Page.meetings, Page.files])
    func whatCantBeSavedIsSaidOnTheList(page: Page) async throws {
        let (folders, data) = try Self.folders()
        let library = Library()
        library.meetings = ["a", "b"].map(Self.meeting)
        library.files = ["a.mp3", "b.mp3"].map { Self.file($0) }
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let meetings = MeetingsModel(library: library, actions: MeetingActions(), folders: folders)
        let files = FilesModel(library: library, actions: FileActions(), settings: settings, folders: folders)
        let items = page == .meetings ? library.meetings.map(\.id) : library.files.map(\.id)
        let a = try Self.folder("Archive", in: folders), b = try Self.folder("Reports", in: folders)
        folders.put(items[0], in: a)
        let drawn = Drawn(
            page == .meetings ? AnyView(MeetingsPage(model: meetings)) : AnyView(FilesPage(model: files, settings: settings)),
            width: 1_080, height: 640)
        defer { drawn.close() }
        // Choosing another one takes the sentence away with the page's own animation. With other suites' tests holding
        // the main thread, that and each look take seconds (eight suites: 7 s a look, the sentence gone after 38 s).
        // So what is read is waited for, and given ten looks however long they take.
        func comes(_ word: String, _ shown: Bool = true) async throws -> Bool {
            let limit = ContinuousClock.now + .seconds(20)
            var looks = 0
            while true {
                try await drawn.read()
                looks += 1
                if drawn.shows(word) == shown { return true }
                if looks >= 10, ContinuousClock.now > limit { return false }
                try await Task.sleep(for: .milliseconds(100))
            }
        }
        try await drawn.read(until: "Archive")
        #expect(try await comes("couldn", false))

        for (name, when) in [("insert", "INSERT ON folder_items"), ("remove", "DELETE ON folder_items"), ("folder", "DELETE ON folders")] {
            try FoldersModelTests.run(
                "CREATE TRIGGER no_\(name) BEFORE \(when) BEGIN SELECT RAISE(ABORT, 'refused'); END", on: data.url)
        }
        for target in [b, nil] {
            folders.put(items[0], in: target)
            #expect(folders.folder(of: items[0]) == a, "it stays where it was")
            #expect(try await comes("moved"))
            // Choosing another one has seen it.
            if page == .meetings { meetings.select(items[1]) } else { files.select(items[1]) }
            #expect(try await comes("couldn", false))
        }
        folders.deleting = a
        folders.delete()
        #expect(folders.folders.map(\.id) == [a, b])
        #expect(folders.folder(of: items[0]) == a)
        #expect(try await comes("deleted"))
    }

    /// A second name field closes the first, as a click elsewhere does: nothing of it is kept.
    @Test func onlyOneNameIsTypedAtATime() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.files = [Self.file("a.mp3")]
        library.meetings = [Self.meeting("a")]
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        var kept: [String] = []
        let files = FilesModel(
            library: library, actions: FileActions(rename: { kept.append($1) }), settings: settings, folders: folders)
        let meetings = MeetingsModel(
            library: library, actions: MeetingActions(rename: { kept.append($1) }), folders: folders)

        folders.startNew()
        folders.typed = "Half typed"
        files.startRenaming(library.files[0])
        #expect(folders.naming == nil && folders.folders.isEmpty)
        #expect(files.renaming == library.files[0].id)
        meetings.askToRename(library.meetings[0])
        #expect(files.renaming == nil)
        #expect(meetings.renaming == library.meetings[0].id)
        folders.startNew()
        #expect(meetings.renaming == nil)
        #expect(folders.naming == .new)
        files.startRenaming(library.files[0])
        files.newName = "Other"
        folders.startNew()
        #expect(files.renaming == nil && kept.isEmpty)
    }

    @Test func addedFilesGoBesideTheOneOnShow() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.files = [Self.file("old.mp3")]
        let old = library.files[0].id
        let model = FilesModel(
            library: library,
            actions: FileActions(add: { urls in
                for url in urls { library.files.insert(Self.file(url.lastPathComponent), at: 0) }
            }), folders: folders)
        let folder = try Self.folder("Client", in: folders)
        folders.put(old, in: folder)
        folders.toggle(folder)
        model.select(old)
        model.add([URL(filePath: "/Made Up/one.mp3"), URL(filePath: "/Made Up/two.mp3")])
        #expect(library.files.map { folders.folder(of: $0.id) } == [folder, folder, folder])
        #expect(model.shown?.id == library.files[0].id, "the new one is shown")
        #expect(folders.folders.map(\.isOpen) == [true])
    }

    @Test func theDotsOfferMoveToFolder() throws {
        let (folders, data) = try Self.folders()
        _ = data
        let library = Library()
        library.meetings = [Self.meeting("a")]
        library.files = [
            Self.file("done.mp3"), Self.file("waiting.mp3", state: .waiting, text: ""),
            Self.file("failed.mp3", state: .failed("Made up."), text: ""),
        ]
        let meetings = MeetingsModel(library: library, actions: MeetingActions(), folders: folders)
        let files = FilesModel(library: library, actions: FileActions(), folders: folders)
        #expect(
            meetings.menu(for: library.meetings[0]).items.map(\.title)
                == ["Rename", "Move to folder", "Show in Finder", "Transcribe again", "", "Delete"])
        #expect(library.files.map { files.menu(for: $0).items.map(\.title) } == [
            ["Rename", "Move to folder", "", "Delete"], ["Rename", "Move to folder"],
            ["Rename", "Move to folder", "", "Delete"],
        ])
        #expect(
            files.menu(for: library.files[0], findSpeakers: {}).items.map(\.title)
                == ["Rename", "Move to folder", "Find speakers", "", "Delete"])
        // The second list opens where the dots are.
        var opened: [(NSMenu, NSView)] = []
        meetings.popUp = { opened.append(($0, $1)) }
        files.popUp = { opened.append(($0, $1)) }
        let button = NSView()
        try choose("Move to folder", in: meetings.menu(for: library.meetings[0], under: button))
        try choose("Move to folder", in: files.menu(for: library.files[0], under: button))
        #expect(opened.count == 2 && opened.allSatisfy { $0.1 === button })
        #expect(opened.allSatisfy { $0.0.items.map(\.title) == ["New folder"] })
        // Delete from the dots asks first, as the button did.
        try choose("Delete", in: files.menu(for: library.files[0]))
        #expect(files.deleting == library.files[0].id)
    }
}
