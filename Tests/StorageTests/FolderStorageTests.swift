import Contracts
import Foundation
import Testing

@testable import Storage

/// Folders for meetings and files: names, and which item is in which. In tables of their own, so 1.2 leaves them alone.
@Suite struct FolderStorageTests {
    @Test func foldersAndWhatIsInThemSurviveARestart() throws {
        let folder = try TempFolder()
        var client = Folder(name: "Made-up client")
        let other = Folder(name: "Other", isOpen: false)
        let library = LibraryStorageTests()
        let (one, two) = (library.file(at: library.start), library.meeting(at: library.start))
        let (meeting, file) = (two.id, one.id)
        do {
            let store = try makeStore(folder)
            try store.save(one)
            try store.save(two)
            try store.save(client)
            try store.save(other)
            try store.put(meeting, in: client.id)
            try store.put(file, in: other.id)
            try store.put(file, in: client.id)
            client.name = "Renamed"
            try store.save(client)
        }
        let store = try makeStore(folder)
        #expect(Set(try store.folders()) == [client, other])
        #expect(try store.placements() == [meeting: client.id, file: client.id])
        try store.put(meeting, in: nil)
        #expect(try store.placements() == [file: client.id])
    }

    /// What 1.2 deletes leaves its mark, which the next start takes; a meeting's and a file's stay.
    @Test func aStartTakesOnlyTheMarksOfWhatWasDeleted() throws {
        let folder = try TempFolder()
        let library = LibraryStorageTests()
        let (file, meeting) = (library.file(at: library.start), library.meeting(at: library.start))
        let gone = library.file(at: library.start.addingTimeInterval(1))
        let client = Folder(name: "Client")
        do {
            let store = try makeStore(folder)
            try store.save(file)
            try store.save(gone)
            try store.save(meeting)
            try store.save(client)
            for id in [file.id, gone.id, meeting.id] { try store.put(id, in: client.id) }
        }
        // As 1.2 deletes: the row, and nothing of ours.
        try Database(url: folder.database).run("DELETE FROM files WHERE id = ?", [.text(gone.id.uuidString)])
        let store = try makeStore(folder)
        #expect(try store.placements() == [file.id: client.id, meeting.id: client.id])
        let marks = try Database(url: folder.database).query("SELECT item FROM folder_items") { $0.text(0) }
        #expect(Set(marks) == [file.id.uuidString, meeting.id.uuidString])
    }

    @Test(arguments: ["made-up CLIENT", "  Made-up client ", "", "   "])
    func aNameThatIsEmptyOrThereAlreadyIsNotTaken(name: String) throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        try store.save(Folder(name: "Made-up client"))
        var second = Folder(name: "Second")
        try store.save(second)
        second.name = name
        #expect(throws: FolderError.self) { try store.save(second) }
        #expect(throws: FolderError.self) { try store.save(Folder(name: name)) }
        #expect(try store.folders().map(\.name).sorted() == ["Made-up client", "Second"])
    }

    /// Saving a folder under its own name again, or with other capitals, is no clash.
    @Test func aFolderMayKeepItsName() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        var one = Folder(name: "client")
        try store.save(one)
        (one.name, one.isOpen) = ("Client", false)
        try store.save(one)
        #expect(try store.folders() == [one])
    }

    @Test func nothingIsPutIntoAFolderThatIsNotThere() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let item = UUID()
        try store.put(item, in: UUID())
        #expect(try store.placements() == [:])
        // What an item was in stays: the folder asked for is gone, not the one it has.
        let client = Folder(name: "Client")
        try store.save(client)
        try store.put(item, in: client.id)
        try store.put(item, in: UUID())
        #expect(try store.placements() == [item: client.id])
    }

    @Test func deletingAFolderTakesNothingWithIt() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let library = LibraryStorageTests()
        let one = library.file(at: library.start)
        let two = library.meeting(at: library.start)
        try store.save(one)
        try store.save(two)
        let client = Folder(name: "Client")
        try store.save(client)
        try store.put(one.id, in: client.id)
        try store.put(two.id, in: client.id)
        try store.deleteFolder(client.id)
        #expect(try store.folders() == [])
        #expect(try store.placements() == [:])
        #expect(try store.files() == [one])
        #expect(try store.meetings() == [two])
    }

    @Test func aDeletionThatBreaksOffMidwayChangesNothing() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let client = Folder(name: "Client")
        let item = UUID()
        try store.save(client)
        try store.put(item, in: client.id)
        // Whichever of the two is taken out second fails.
        let other = try Database(url: folder.database)
        try other.run("CREATE TABLE done(n INTEGER)")
        for table in ["folders", "folder_items"] {
            try other.run(
                """
                CREATE TRIGGER stop_\(table) BEFORE DELETE ON \(table)
                WHEN (SELECT COUNT(*) FROM done) > 0 BEGIN SELECT RAISE(ABORT, 'made-up stop'); END
                """)
            try other.run("CREATE TRIGGER count_\(table) AFTER DELETE ON \(table) BEGIN INSERT INTO done VALUES (1); END")
        }
        #expect(throws: DatabaseError.self) { try store.deleteFolder(client.id) }
        #expect(try store.folders() == [client])
        #expect(try store.placements() == [item: client.id])
    }

    @Test func anItemThatIsDeletedLeavesItsFolder() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let library = LibraryStorageTests()
        let one = library.file(at: library.start)
        let two = library.meeting(at: library.start)
        try store.save(one)
        try store.save(two)
        let client = Folder(name: "Client")
        try store.save(client)
        try store.put(one.id, in: client.id)
        try store.put(two.id, in: client.id)
        try store.deleteFile(one.id)
        try store.deleteMeeting(two.id)
        #expect(try store.placements() == [:])
        #expect(try store.folders() == [client])
    }

    /// Folder names are often clients' names: one that is renamed or deleted leaves no trace in the files.
    @Test func anOldFolderNameIsGoneFromTheFiles() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        var client = Folder(name: "ECHO-CLIENT")
        try store.save(client)
        try store.save(Folder(name: "HOTEL-CLIENT"))
        func holds(_ text: String) throws -> Bool { try folder.rawBytes().range(of: Data(text.utf8)) != nil }
        #expect(try holds("ECHO-CLIENT"))
        client.name = "GOLF-CLIENT"
        try store.save(client)
        #expect(try !holds("ECHO-CLIENT"))
        try store.deleteFolder(client.id)
        #expect(try !holds("GOLF-CLIENT"))
        #expect(try holds("HOTEL-CLIENT"))
    }
}
