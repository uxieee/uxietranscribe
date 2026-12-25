import Contracts
import Foundation
import Testing

@testable import Storage

@Suite struct StoreTests {
    let start = Date(timeIntervalSince1970: 1_766_400_000)

    @Test func savedDictationComesBackNewestFirstAfterReopening() throws {
        let folder = try TempFolder()
        let first = dictation("it's 100% done", at: start, words: 3, seconds: 1.25)
        let second = dictation("naïve café 👋", at: start.addingTimeInterval(1))
        do {
            let store = try makeStore(folder)
            try store.save(first)
            try store.save(second)
        }
        let recent = try makeStore(folder).recent(5)
        #expect(recent.map(\.text) == ["naïve café 👋", "it's 100% done"])
        #expect(recent.map(\.id) == [second.id, first.id])
        #expect(recent.last?.createdAt == first.createdAt)
        #expect(recent.last?.words == 3)
        #expect(recent.last?.seconds == 1.25)
    }

    @Test func recentReturnsAtMostTheLimit() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        for n in 1...5 { try store.save(dictation("text \(n)", at: start.addingTimeInterval(Double(n)))) }
        #expect(try store.recent(4).map(\.text) == ["text 5", "text 4", "text 3", "text 2"])
        #expect(try store.recent(0).isEmpty)
    }

    @Test func sixthSaveKeepsNewestFiveTextsAndAllTotals() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        for n in 1...6 {
            try store.save(dictation("text \(n)", at: start.addingTimeInterval(Double(n)), words: n, seconds: 2))
        }
        #expect(try store.recent(100).map(\.text) == ["text 6", "text 5", "text 4", "text 3", "text 2"])
        let report = try store.report(now: start.addingTimeInterval(10))
        #expect(report.wordsTotal == 21)
        #expect(report.secondsTotal == 12)
        #expect(report.lastSevenDays.last?.dictations == 6)
    }

    @Test func trimmedTextIsGoneFromTheRawFiles() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        // Different lengths, so texts share pages, move between pages and fill several pages.
        let lengths = [1, 40, 300, 2_000, 9_000, 90, 5_000, 700]
        for n in 1...80 {
            let text = "SECRET-\(1000 + n) " + String(repeating: "word\(1000 + n) ", count: lengths[n % 8] / 9 + 1)
            try store.save(dictation(text, at: start.addingTimeInterval(Double(n))))
        }
        let raw = try folder.rawBytes()
        for n in 76...80 { #expect(raw.range(of: Data("SECRET-\(1000 + n)".utf8)) != nil) }
        for n in 1...75 {
            #expect(raw.range(of: Data("SECRET-\(1000 + n)".utf8)) == nil)
            #expect(raw.range(of: Data("word\(1000 + n)".utf8)) == nil)
        }
    }

    @Test func deletedTextIsGoneFromTheRawFiles() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let one = dictation("ALPHA-SECRET", at: start)
        try store.save(one)
        try store.save(dictation("BRAVO-SECRET", at: start.addingTimeInterval(1)))
        #expect(try folder.rawBytes().range(of: Data("ALPHA-SECRET".utf8)) != nil)

        try store.delete(one.id)
        #expect(try folder.rawBytes().range(of: Data("ALPHA-SECRET".utf8)) == nil)
        #expect(try folder.rawBytes().range(of: Data("BRAVO-SECRET".utf8)) != nil)

        try store.deleteAllText()
        #expect(try folder.rawBytes().range(of: Data("BRAVO-SECRET".utf8)) == nil)
    }

    @Test func deletingOneTextLeavesTotalsUnchanged() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let one = dictation("one", at: start, words: 10, seconds: 4)
        try store.save(one)
        try store.save(dictation("two", at: start.addingTimeInterval(1), words: 5, seconds: 3))
        try store.delete(one.id)
        #expect(try store.recent(5).map(\.text) == ["two"])
        let report = try store.report(now: start.addingTimeInterval(5))
        #expect(report.wordsTotal == 15)
        #expect(report.secondsTotal == 7)
    }

    @Test func deletingAllTextLeavesTotalsUnchanged() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        try store.save(dictation("one", at: start, words: 10, seconds: 4))
        try store.save(dictation("two", at: start.addingTimeInterval(1), words: 5, seconds: 3))
        try store.deleteAllText()
        #expect(try store.recent(5).isEmpty)
        let report = try store.report(now: start.addingTimeInterval(5))
        #expect(report.wordsTotal == 15)
        #expect(report.secondsTotal == 7)
    }

    @Test func aBlockedCleanUpIsReportedAndFinishedLater() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let one = dictation("ALPHA-SECRET", at: start)
        try store.save(one)

        // Another connection reading the database stops SQLite from emptying the WAL.
        let reader = try Database(url: folder.database)
        try reader.run("BEGIN")
        try reader.query("SELECT COUNT(*) FROM texts") { _ in }
        #expect(throws: DatabaseError.self) { try store.delete(one.id) }

        // A dictation is still saved, and the store still opens, while the clean-up is blocked.
        try store.save(dictation("BRAVO", at: start.addingTimeInterval(1)))
        #expect(try makeStore(folder).recent(5).map(\.text) == ["BRAVO"])

        try reader.run("COMMIT")
        try store.save(dictation("CHARLIE", at: start.addingTimeInterval(2)))
        #expect(try folder.rawBytes().range(of: Data("ALPHA-SECRET".utf8)) == nil)
    }

    @Test func createsItsFolderOnFirstUse() throws {
        let folder = try TempFolder()
        let url = folder.url.appending(path: "new/deeper/data.sqlite")
        let store = try Store(url: url, calendar: { Calendar(identifier: .gregorian) })
        try store.save(dictation("hello", at: start))
        #expect(try store.recent(1).map(\.text) == ["hello"])
    }

    @Test func aFileThatIsNotADatabaseThrows() throws {
        let folder = try TempFolder()
        try Data(String(repeating: "not a database ", count: 100).utf8).write(to: folder.database)
        #expect(throws: DatabaseError.self) { try makeStore(folder) }
    }
}
