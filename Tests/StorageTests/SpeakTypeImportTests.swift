import Contracts
import Foundation
import Testing

@testable import Storage

@Suite struct SpeakTypeImportTests {
    let good = """
        [{"createdAt":1766300000000,"wordCount":10,"durationSecs":4.5},
         {"createdAt":1766300001000,"wordCount":20,"durationSecs":5.25}]
        """
    let now = Date(timeIntervalSince1970: 1_766_300_100)

    func source(_ json: String, in folder: TempFolder) throws -> URL {
        let url = folder.url.appending(path: "stats.json")
        try Data(json.utf8).write(to: url)
        return url
    }

    @Test func importAddsStatisticsButNoText() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let result = try SpeakTypeImport.run(from: source(good, in: folder), into: store)
        #expect(result == (added: 2, skipped: 0))
        #expect(try store.recent(5).isEmpty)
        let report = try store.report(now: now)
        #expect(report.wordsTotal == 30)
        #expect(report.secondsTotal == 9.75)
        #expect(report.lastSevenDays.reduce(0) { $0 + $1.dictations } == 2)
    }

    @Test func importDoesNotPushOutSavedTexts() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        try store.save(dictation("mine", at: Date(timeIntervalSince1970: 1_700_000_000)))
        _ = try SpeakTypeImport.run(from: source(good, in: folder), into: store)
        #expect(try store.recent(5).map(\.text) == ["mine"])
    }

    @Test func importingTwiceAddsNothingTheSecondTime() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let url = try source(good, in: folder)
        _ = try SpeakTypeImport.run(from: url, into: store)
        #expect(try SpeakTypeImport.run(from: url, into: store) == (added: 0, skipped: 2))
        #expect(try store.report(now: now).wordsTotal == 30)
    }

    @Test func aLaterImportAddsOnlyTheNewEntries() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        _ = try SpeakTypeImport.run(from: source(good, in: folder), into: store)
        let longer = good.dropLast() + #","# + #"{"createdAt":1766300002000,"wordCount":3,"durationSecs":1}]"#
        #expect(try SpeakTypeImport.run(from: source(String(longer), in: folder), into: store) == (added: 1, skipped: 2))
        #expect(try store.report(now: now).wordsTotal == 33)
    }

    @Test func badEntriesAreSkippedAndCounted() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let json = """
            [{"createdAt":1766300000000,"wordCount":10,"durationSecs":4.5},
             {"createdAt":1766300000001,"durationSecs":4.5},
             {"createdAt":"yesterday","wordCount":10,"durationSecs":4.5},
             {"createdAt":1766300000002,"wordCount":-5,"durationSecs":4.5},
             {"createdAt":1766300000003,"wordCount":5,"durationSecs":-1},
             {"createdAt":1766300000004,"wordCount":9000000000000000000,"durationSecs":1},
             null, 7, "text", []]
            """
        #expect(try SpeakTypeImport.run(from: source(json, in: folder), into: store) == (added: 1, skipped: 9))
        #expect(try store.report(now: now).wordsTotal == 10)
    }

    @Test func importLeavesTheSourceFileUnchanged() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        let url = try source(good, in: folder)
        let old = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)

        #expect(try SpeakTypeImport.run(from: url, into: store).added == 2)
        #expect(try Data(contentsOf: url) == Data(good.utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.modificationDate] as? Date == old)
    }

    @Test func aMissingOrBrokenFileThrowsAndAddsNothing() throws {
        let folder = try TempFolder()
        let store = try makeStore(folder)
        #expect(throws: (any Error).self) {
            try SpeakTypeImport.run(from: folder.url.appending(path: "nope.json"), into: store)
        }
        let broken = try source(#"[{"createdAt":17663"#, in: folder)
        #expect(throws: (any Error).self) { try SpeakTypeImport.run(from: broken, into: store) }
        #expect(try store.report(now: now).wordsTotal == 0)
    }

    /// Reads this Mac's own file, read-only, into a temporary database. Prints numbers only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REAL_IMPORT"] == "1"))
    func realImportMatchesADirectSum() throws {
        let url = URL.applicationSupportDirectory.appending(path: "com.2048labs.speaktype/stats.json")
        let entries = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        let words = entries.reduce(0) { $0 + ($1["wordCount"] as? Int ?? 0) }

        let folder = try TempFolder()
        let store = try makeStore(folder)
        let result = try SpeakTypeImport.run(from: url, into: store)
        let imported = try store.report(now: Date()).wordsTotal
        print("source: \(entries.count) entries, \(words) words")
        print("import: \(result.added) added, \(result.skipped) skipped, \(imported) words")
        #expect(result == (added: entries.count, skipped: 0))
        #expect(imported == words)
    }
}
