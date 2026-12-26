import Contracts
import Foundation
import Testing

@testable import Storage

@Suite struct LibraryStorageTests {
    let start = Date(timeIntervalSince1970: 1_766_400_000)

    func file(
        _ name: String = "talk.mp4", at date: Date, state: WorkState = .done, text: String = "Made-up file text"
    ) -> FileText {
        FileText(id: UUID(), url: URL(filePath: "/Made Up/\(name)"), addedAt: date, state: state, text: text)
    }

    func meeting(at date: Date, state: WorkState = .done, words: String = "Made-up meeting words") -> Meeting {
        Meeting(
            id: UUID(), name: "Meeting", startedAt: date, seconds: 61.5, hasVideo: true, missing: [.them],
            stopReason: .silence, state: state, turns: [Turn(side: .me, start: 1.25, text: words)],
            peaksMe: [0, 0.5], peaksThem: [1], leftOut: [LeftOut(start: 2, end: 3)], triedByItself: true)
    }

    /// Today's two tables, written the way the installed version writes them.
    @Test func anOldDatabaseOpensWithEverythingInIt() throws {
        let folder = try TempFolder()
        let url = folder.url.appending(path: "data.sqlite")
        do {
            let old = try Database(url: url)
            try old.run("PRAGMA journal_mode = WAL")
            try old.run(
                """
                CREATE TABLE dictations(
                  id TEXT PRIMARY KEY, created_at_ms INTEGER NOT NULL, words INTEGER NOT NULL,
                  seconds REAL NOT NULL, source TEXT NOT NULL,
                  UNIQUE(source, created_at_ms, words, seconds))
                """)
            try old.run("CREATE TABLE texts(id TEXT PRIMARY KEY, body TEXT NOT NULL)")
            let id = UUID().uuidString
            try old.run("INSERT INTO dictations VALUES (?, 1766400000000, 7, 2.5, 'app')", [.text(id)])
            try old.run("INSERT INTO texts VALUES (?, 'Old made-up text')", [.text(id)])
            try old.run("INSERT INTO dictations VALUES ('x', 1766300000000, 100, 60, 'imported')")
        }
        let store = try Store(url: url, calendar: { .current })
        let report = try store.report(now: start)
        #expect(report.wordsTotal == 107)
        #expect(report.secondsTotal == 62.5)
        #expect(try store.recent(5).map(\.text) == ["Old made-up text"])
        #expect(try store.files().isEmpty)
        #expect(try store.meetings().isEmpty)
    }

    @Test func whatIsSavedComesBackAfterReopening() throws {
        let folder = try TempFolder()
        let one = file("the café talk?#%.m4a", at: start, state: .failed("This file can't be opened."), text: "")
        let two = meeting(at: start)
        do {
            let store = try makeStore(folder)
            try store.save(one)
            try store.save(two)
        }
        let store = try makeStore(folder)
        #expect(try store.files() == [one])
        #expect(try store.files().first?.url.path(percentEncoded: false) == "/Made Up/the café talk?#%.m4a")
        #expect(try store.meetings() == [two])
    }

    @Test func theNameSurvivesARestart() throws {
        let folder = try TempFolder()
        var one = file(at: start)
        one.name = "Made-up interview"
        do { try makeStore(folder).save(one) }
        let store = try makeStore(folder)
        #expect(try store.files() == [one])
        #expect(try store.files().first?.title == "Made-up interview")
        // Taken away again: the file's own name shows.
        one.name = nil
        try store.save(one)
        #expect(try store.files().first?.title == "talk.mp4")
        #expect(try names(folder).isEmpty)
    }

    @Test func deletingAFileDeletesItsName() throws {
        let folder = try TempFolder()
        var (one, two) = (file(at: start), file(at: start.addingTimeInterval(1)))
        (one.name, two.name) = ("Made-up first", "Made-up second")
        let store = try makeStore(folder)
        try store.save(one)
        try store.save(two)
        try store.deleteFile(one.id)
        #expect(try names(folder) == ["Made-up second"])
    }

    /// The installed version writes exactly five values into `files` and reads the same five.
    @Test func theInstalledVersionStillOpensTheDatabase() throws {
        let folder = try TempFolder()
        var one = file(at: start)
        one.name = "Made-up interview"
        try makeStore(folder).save(one)
        let old = try Database(url: folder.url.appending(path: "data.sqlite"))
        try old.run(
            """
            INSERT INTO files VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET url = excluded.url, state = excluded.state, body = excluded.body
            """,
            [.text(UUID().uuidString), .int(1), .text("file:///Made%20Up/b.mp3"), .text("{\"done\":{}}"), .text("Old")])
        let rows = try old.query("SELECT id, added_at_ms, url, state, body FROM files") { $0.text(4) }
        #expect(rows.sorted() == ["Made-up file text", "Old"])
        #expect(try makeStore(folder).files().map(\.title) == ["Made-up interview", "b.mp3"])
    }

    private func names(_ folder: TempFolder) throws -> [String] {
        try Database(url: folder.url.appending(path: "data.sqlite")).query("SELECT name FROM file_names") { $0.text(0) }
    }

    @Test func filesDoNotCountInStatistics() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        try store.save(file(at: start))
        try store.save(meeting(at: start))
        let report = try store.report(now: start.addingTimeInterval(10))
        #expect(report.wordsTotal == 0)
        #expect(report.secondsTotal == 0)
        #expect(report.lastSevenDays.last?.dictations == 0)
    }

    @Test func filesDoNotPushOutDictations() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        for n in 1...5 { try store.save(dictation("text \(n)", at: start.addingTimeInterval(Double(n)))) }
        for n in 1...8 {
            try store.save(file(at: start.addingTimeInterval(Double(100 + n))))
            try store.save(meeting(at: start.addingTimeInterval(Double(100 + n))))
        }
        #expect(try store.recent(100).count == 5)
        // And dictations don't push out files.
        try store.save(dictation("text 6", at: start.addingTimeInterval(200)))
        #expect(try store.files().count == 8)
        #expect(try store.meetings().count == 8)
    }

    @Test func savingAgainUpdates() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        var one = file(at: start, state: .waiting, text: "")
        var two = meeting(at: start, state: .waiting)
        try store.save(one)
        try store.save(two)
        (one.state, one.text) = (.done, "Made-up result")
        (two.state, two.name) = (.done, "Renamed")
        try store.save(one)
        try store.save(two)
        #expect(try store.files() == [one])
        #expect(try store.meetings() == [two])
    }

    @Test func newestFirst() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let times = [2.0, 3, 1]
        for t in times {
            try store.save(file("\(Int(t)).mp3", at: start.addingTimeInterval(t)))
            try store.save(meeting(at: start.addingTimeInterval(t), words: "\(Int(t))"))
        }
        #expect(try store.files().map(\.url.lastPathComponent) == ["3.mp3", "2.mp3", "1.mp3"])
        #expect(try store.meetings().map { $0.turns[0].text } == ["3", "2", "1"])
    }

    @Test func deletedTextIsGoneFromTheFiles() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let one = file("GOLF-NAME.mp4", at: start, text: "ECHO-SECRET")
        let two = meeting(at: start, words: "FOXTROT-SECRET")
        try store.save(one)
        try store.save(two)
        try store.save(file(at: start.addingTimeInterval(1), text: "HOTEL-SECRET"))
        func holds(_ text: String) throws -> Bool { try folder.rawBytes().range(of: Data(text.utf8)) != nil }
        for text in ["ECHO-SECRET", "GOLF-NAME", "FOXTROT-SECRET"] { #expect(try holds(text), "\(text)") }

        try store.deleteFile(one.id)
        try store.deleteMeeting(two.id)
        for text in ["ECHO-SECRET", "GOLF-NAME", "FOXTROT-SECRET"] { #expect(try !holds(text), "\(text)") }
        #expect(try holds("HOTEL-SECRET"))
        #expect(try store.files().map(\.text) == ["HOTEL-SECRET"])
        #expect(try store.meetings().isEmpty)
    }

    /// So a start can see what was running.
    @Test func workingIsSavedAsWorking() throws {
        let folder = try TempFolder()
        do {
            let store = try makeStore(folder)
            try store.save(file(at: start, state: .working(0.4)))
            try store.save(meeting(at: start, state: .working(0.7)))
        }
        let store = try makeStore(folder)
        #expect(try store.files().map(\.state) == [.working(0.4)])
        #expect(try store.meetings().map(\.state) == [.working(0.7)])
    }

    /// A damaged or newer row is left alone: it hides only itself.
    @Test func anUnreadableRowHidesOnlyItself() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let one = file(at: start)
        let two = meeting(at: start)
        try store.save(one)
        try store.save(two)
        let other = try Database(url: folder.database)
        try other.run("INSERT INTO files VALUES (?, 1, 'file:///x.mp3', 'not json', '')", [.text(UUID().uuidString)])
        try other.run("INSERT INTO files VALUES ('not an id', 2, 'file:///y.mp3', '{\"done\":{}}', '')")
        try other.run("INSERT INTO meetings VALUES (?, 1, '{\"id\":1}')", [.text(UUID().uuidString)])
        #expect(try store.files() == [one])
        #expect(try store.meetings() == [two])
        // Still there, for a version that can read them.
        #expect(try other.query("SELECT COUNT(*) FROM files") { $0.int(0) } == [3])
        #expect(try other.query("SELECT COUNT(*) FROM meetings") { $0.int(0) } == [2])
    }

    /// What tells later whether a file is still the same one, kept in a table of its own that 1.2 doesn't know.
    @Test func theOriginalsSizeAndDateSurviveARestart() throws {
        let folder = try TempFolder()
        let changed = start.addingTimeInterval(-90.4567)
        var one = file(at: start)
        one.original = FileFacts(size: 5_200_000_000, changed: changed)
        do {
            let store = try makeStore(folder)
            try store.save(one)
            try store.save(file(at: start.addingTimeInterval(1)))
        }
        let back = try makeStore(folder).files()
        #expect(back.map(\.original?.size) == [nil, 5_200_000_000])
        let read = try #require(back.last?.original?.changed)
        #expect(abs(read.timeIntervalSince(changed)) <= 0.001, "\(read) for \(changed)")
    }

    @Test func theOriginalsSizeAndDateGoWithTheFile() throws {
        let folder = try TempFolder()
        var one = file(at: start)
        var two = file(at: start.addingTimeInterval(1))
        var three = file(at: start.addingTimeInterval(2))
        (one.original, two.original, three.original) = (
            FileFacts(size: 1, changed: start), FileFacts(size: 2, changed: start), FileFacts(size: 3, changed: start))
        let store = try makeStore(folder)
        for file in [one, two, three] { try store.save(file) }
        let other = try Database(url: folder.database)
        func sizes() throws -> [Int64] { try other.query("SELECT size FROM file_originals ORDER BY size") { $0.int(0) } }
        #expect(try sizes() == [1, 2, 3])
        one.original = nil
        try store.save(one)
        try store.deleteFile(two.id)
        #expect(try sizes() == [3])
        // The version before deletes a file without knowing this table.
        try other.run("DELETE FROM files WHERE id = ?", [.text(three.id.uuidString)])
        _ = try makeStore(folder)
        #expect(try sizes() == [])
    }

    /// A kept video has no owner only when no row names its file, one that can be read or one that can't.
    @Test func everyFileIdIsListedAlsoOfARowThatCantBeRead() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        #expect(try store.fileIDs() == [])
        let one = file(at: start)
        try store.save(one)
        let broken = UUID()
        let other = try Database(url: folder.database)
        try other.run("INSERT INTO files VALUES (?, 1, 'file:///x.mp3', 'not json', '')", [.text(broken.uuidString)])
        try other.run("INSERT INTO files VALUES ('not an id', 2, 'file:///y.mp3', '{\"done\":{}}', '')")
        #expect(try store.files() == [one])
        #expect(try store.fileIDs() == [one.id, broken])
    }

    /// `OLD_DATABASE_COPY=<a copy>`: opens it and prints numbers only, never a text.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["OLD_DATABASE_COPY"] != nil))
    func aCopyOfARealDatabaseOpens() throws {
        let path = try #require(ProcessInfo.processInfo.environment["OLD_DATABASE_COPY"])
        let store = try Store(url: URL(filePath: path), calendar: { .current })
        let report = try store.report(now: Date())
        print(
            "OPENED words=\(report.wordsTotal) seconds=\(Int(report.secondsTotal.rounded())) "
                + "texts=\(try store.recent(Store.keptTexts).count) files=\(try store.files().count) "
                + "meetings=\(try store.meetings().count)")
    }
}
