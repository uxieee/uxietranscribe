import Contracts
import Foundation
import Testing

@testable import Storage

/// Numbers that can be searched for in a file: each person's are their own.
private func numbers(_ mark: Int) -> [Float] { (0..<4).map { Float(mark) + Float($0) / 8 + 0.0625 } }

private func person(_ name: String, _ mark: Int) -> Person {
    Person(
        id: UUID(), name: name,
        prints: [VoicePrint(numbers: numbers(mark), seconds: 30, source: PrintSource(recording: UUID(), speaker: 1))])
}

/// The text of every file under the folder, hidden ones too.
private func everything(in folder: TempFolder) throws -> String {
    let files = FileManager.default.enumerator(at: folder.url, includingPropertiesForKeys: [.isRegularFileKey])!
    return try files.compactMap { $0 as? URL }
        .filter { try $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true }
        .map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) }
        .joined()
}

private func holdsNumbers(_ text: String, of mark: Int) -> Bool {
    numbers(mark).contains { text.contains("\($0)") }
}

@Suite struct PeopleFileTests {
    let start = Date(timeIntervalSince1970: 1_766_400_000)

    private func people(_ folder: TempFolder) throws -> (PeopleFile, Store) {
        let store = try makeStore(folder)
        return (PeopleFile(data: folder.url, library: store), store)
    }

    private func meeting(_ speakers: [Int: SpeakerName]) -> Meeting {
        Meeting(
            id: UUID(), name: "Meeting", startedAt: start, seconds: 60, hasVideo: false, missing: [],
            stopReason: .user, state: .done, turns: [Turn(side: .them, start: 1, text: "Made-up words", speaker: 1)],
            peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false, speakers: speakers,
            spans: [SpeakerSpan(speaker: 1, start: 0, end: 4)])
    }

    private func file(_ speakers: [Int: SpeakerName]) -> FileText {
        var file = FileText(
            id: UUID(), url: URL(filePath: "/Made Up/talk.mp4"), addedAt: start, state: .done, text: "Made-up text")
        file.speakers = speakers
        file.spans = [SpeakerSpan(speaker: 1, start: 0, end: 4), SpeakerSpan(speaker: 2, start: 4, end: 9)]
        file.paragraphs = [
            Paragraph(start: 0, speaker: 1, text: "Made-up"), Paragraph(start: 4, speaker: 2, text: "paragraph"),
        ]
        return file
    }

    @Test func whatIsSavedComesBack() throws {
        let folder = try TempFolder()
        let anna = person("Anna", 1)
        var ben = person("Ben", 2)
        do {
            let (file, _) = try people(folder)
            #expect(try file.people().isEmpty)
            try file.save(anna)
            try file.save(ben)
            ben.name = "Benjamin"
            try file.save(ben)
        }
        #expect(try people(folder).0.people() == [anna, ben])
    }

    @Test func onlyTheUserCanReadIt() throws {
        let folder = try TempFolder()
        let (file, _) = try people(folder)
        try file.save(person("Anna", 1))
        try file.save(person("Ben", 2))  // again, over the first
        func permissions(_ url: URL) throws -> Int {
            try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! Int
        }
        #expect(try permissions(folder.url.appending(path: "People")) == 0o700)
        #expect(try permissions(folder.url.appending(path: "People/people.json")) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.appending(path: "People").path)
            == ["people.json"])
    }

    @Test func leftOutOfBackups() throws {
        let folder = try TempFolder()
        let (file, _) = try people(folder)
        try file.save(person("Anna", 1))
        try file.save(person("Ben", 2))
        for path in ["People", "People/people.json"] {
            let url = URL(filePath: folder.url.appending(path: path).path)  // nothing cached
            #expect(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true, "\(path)")
        }
    }

    @Test func forgettingLeavesNoNumbers() throws {
        let folder = try TempFolder()
        let (file, store) = try people(folder)
        let (anna, ben, carla) = (person("Anna", 1), person("Ben", 2), person("Carla", 3))
        try file.save(anna)
        try file.save(ben)
        try file.save(carla)
        // Anna is named in a meeting and a file; the other two speakers have no name.
        let named = [1: SpeakerName(name: "Anna", person: anna.id, isGuess: false)]
        try store.save(meeting(named))
        try store.save(self.file(named))
        let before = try everything(in: folder)
        #expect(holdsNumbers(before, of: 1) && holdsNumbers(before, of: 2), "the search can find them")
        #expect(!holdsNumbers(String(decoding: try folder.rawBytes(), as: UTF8.self), of: 1), "never in the database")
        try file.forget(anna.id)
        #expect(try file.people() == [ben, carla])
        #expect(!holdsNumbers(try everything(in: folder), of: 1))
        try file.forgetAll()
        #expect(try file.people().isEmpty)
        let after = try everything(in: folder)
        #expect(!holdsNumbers(after, of: 1) && !holdsNumbers(after, of: 2) && !holdsNumbers(after, of: 3))
        // The name the user confirmed stays in the meeting.
        #expect(try store.meetings()[0].speakers == named)
    }

    @Test func anUnreadableFileIsKeptAside() throws {
        let folder = try TempFolder()
        let (file, _) = try people(folder)
        let people = folder.url.appending(path: "People")
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try Data("not json 1".utf8).write(to: people.appending(path: "people.json"))
        #expect(try file.people().isEmpty)
        try file.save(person("Anna", 1))
        #expect(try file.people().map(\.name) == ["Anna"])
        // A second one doesn't overwrite the first.
        try Data("not json 2".utf8).write(to: people.appending(path: "people.json"))
        #expect(try file.people().isEmpty)
        let kept = try everything(in: folder)
        #expect(kept.contains("not json 1") && kept.contains("not json 2"))
    }

    @Test func savingOverAnUnreadableFileKeepsItFirst() throws {
        let folder = try TempFolder()
        let (file, _) = try people(folder)
        let people = folder.url.appending(path: "People")
        try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
        try Data("not json 1".utf8).write(to: people.appending(path: "people.json"))
        try file.save(person("Anna", 1))
        #expect(try everything(in: folder).contains("not json 1"))
    }

    @Test func forgettingAlsoClearsTheCopyKeptAside() throws {
        let folder = try TempFolder()
        let (file, _) = try people(folder)
        let people = folder.url.appending(path: "People")
        for all in [false, true] {
            try FileManager.default.createDirectory(at: people, withIntermediateDirectories: true)
            try Data("damaged, with \(numbers(7))".utf8).write(to: people.appending(path: "people.json"))
            #expect(try file.people().isEmpty)
            let anna = person("Anna", 1)
            try file.save(anna)
            #expect(holdsNumbers(try everything(in: folder), of: 7))
            if all { try file.forgetAll() } else { try file.forget(anna.id) }
            #expect(!holdsNumbers(try everything(in: folder), of: 7))
        }
    }

    @Test func aForgottenGuessBecomesANumber() throws {
        let folder = try TempFolder()
        let (file, store) = try people(folder)
        let (anna, ben) = (person("Anna", 1), person("Ben", 2))
        try file.save(anna)
        try file.save(ben)
        let names = [
            1: SpeakerName(name: "Anna", person: anna.id, isGuess: true),
            2: SpeakerName(name: "Ben", person: ben.id, isGuess: true),
        ]
        let confirmed = [1: SpeakerName(name: "Anna", person: anna.id, isGuess: false)]
        try store.save(meeting(names))
        try store.save(self.file(names))
        try store.save(meeting(confirmed))
        try file.forget(anna.id)
        #expect(try store.meetings().map(\.speakers) == [confirmed, [2: names[2]!]])
        #expect(try store.files()[0].speakers == [2: names[2]!])
        #expect(try store.files()[0].paragraphs.count == 2)
        try file.forgetAll()
        #expect(try store.meetings().map(\.speakers) == [confirmed, [:]])
        #expect(try store.files()[0].speakers == [:])
    }

    @Test func renamingChangesNoOldTranscript() throws {
        let folder = try TempFolder()
        let (file, store) = try people(folder)
        var anna = person("Anna", 1)
        try file.save(anna)
        let names = [1: SpeakerName(name: "Anna", person: anna.id, isGuess: false)]
        try store.save(meeting(names))
        anna.name = "Anne"
        try file.save(anna)
        #expect(try store.meetings()[0].speakers == names)
    }

    @Test func deletingAMeetingForgetsNobody() throws {
        let folder = try TempFolder()
        let (file, store) = try people(folder)
        let anna = person("Anna", 1)
        try file.save(anna)
        let one = meeting([1: SpeakerName(name: "Anna", person: anna.id, isGuess: false)])
        try store.save(one)
        try store.deleteMeeting(one.id)
        #expect(try file.people() == [anna])
    }

    @Test func fileSpeakersAreSavedAndDeleted() throws {
        let folder = try TempFolder()
        var one = file([1: SpeakerName(name: "Made-up Anna", person: UUID(), isGuess: false)])
        do { try makeStore(folder).save(one) }
        let store = try makeStore(folder)
        #expect(try store.files() == [one])
        // Speakers taken away again: nothing is left of them.
        (one.speakers, one.spans, one.paragraphs) = ([:], [], [])
        try store.save(one)
        #expect(try store.files() == [one])
        #expect(try rows(folder) == 0)
        one = file([1: SpeakerName(name: "Made-up Anna", person: nil, isGuess: false)])
        try store.save(one)
        try store.deleteFile(one.id)
        #expect(try rows(folder) == 0)
        #expect(!String(decoding: try folder.rawBytes(), as: UTF8.self).contains("Made-up Anna"))
    }

    /// The version before deletes a file without knowing the new table, and may write a file's text anew.
    @Test func whatTheInstalledVersionLeavesBehindIsNotShown() throws {
        let folder = try TempFolder()
        let names = [1: SpeakerName(name: "Made-up Anna", person: nil, isGuess: false)]
        let (gone, changed) = (file(names), file(names))
        do {
            let store = try makeStore(folder)
            try store.save(gone)
            try store.save(changed)
        }
        do {
            let old = try Database(url: folder.database)
            try old.run("DELETE FROM files WHERE id = ?", [.text(gone.id.uuidString)])
            try old.run("UPDATE files SET body = 'Another made-up text' WHERE id = ?", [.text(changed.id.uuidString)])
        }
        let store = try makeStore(folder)
        #expect(try rows(folder) == 1, "the deleted file's row is gone")
        #expect(try store.files()[0].paragraphs.isEmpty, "speakers of the old text are not put on the new one")
    }

    private func rows(_ folder: TempFolder) throws -> Int {
        try Database(url: folder.database).query("SELECT COUNT(*) FROM file_speakers") { Int($0.int(0)) }[0]
    }
}
