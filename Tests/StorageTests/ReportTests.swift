import Contracts
import Foundation
import Testing

@testable import Storage

@Suite struct ReportTests {
    @Test func todayIsRightAt2359And0001() throws {
        let folder = try TempFolder()
        let zone = Zone("Asia/Tokyo")
        let store = try makeStore(folder, zone: zone)
        try store.save(dictation("late", at: zone.date(2026, 12, 22, 23, 58), words: 7))

        let before = try store.report(now: zone.date(2026, 12, 22, 23, 59))
        #expect(before.wordsToday == 7)
        #expect(before.lastSevenDays.last?.day == zone.date(2026, 12, 22))

        let after = try store.report(now: zone.date(2026, 12, 23, 0, 1))
        #expect(after.wordsToday == 0)
        #expect(after.lastSevenDays.last?.day == zone.date(2026, 12, 23))
        #expect(after.lastSevenDays.map(\.words) == [0, 0, 0, 0, 0, 7, 0])
    }

    @Test func sevenDaysEndTodayAndLeaveOutTheEighth() throws {
        let folder = try TempFolder()
        let zone = Zone("Asia/Tokyo")
        let store = try makeStore(folder, zone: zone)
        for day in 15...22 {
            try store.save(dictation("day", at: zone.date(2026, 12, day), words: day, seconds: 60))
        }
        try store.save(dictation("again", at: zone.date(2026, 12, 22, 9), words: 100, seconds: 60))

        let report = try store.report(now: zone.date(2026, 12, 22, 12))
        #expect(report.lastSevenDays.map(\.day) == (16...22).map { zone.date(2026, 12, $0) })
        #expect(report.lastSevenDays.map(\.words) == [16, 17, 18, 19, 20, 21, 122])
        #expect(report.lastSevenDays.map(\.dictations) == [1, 1, 1, 1, 1, 1, 2])
        #expect(report.wordsToday == 122)
        #expect(report.wordsThisWeek == 233)
        #expect(report.wordsTotal == 248)
        #expect(report.secondsTotal == 540)
    }

    @Test func todayFollowsAMoveFromTokyoToNewYork() throws {
        let folder = try TempFolder()
        let zone = Zone("Asia/Tokyo")
        let store = try makeStore(folder, zone: zone)
        // 09:00 on the 22nd in Tokyo is 19:00 on the 21st in New York.
        try store.save(dictation("morning", at: zone.date(2026, 12, 22, 9), words: 9))
        let now = zone.date(2026, 12, 22, 15)  // 01:00 on the 22nd in New York
        #expect(try store.report(now: now).wordsToday == 9)

        zone.move(to: "America/New_York")
        let report = try store.report(now: now)
        #expect(report.wordsToday == 0)
        #expect(report.lastSevenDays.map(\.words) == [0, 0, 0, 0, 0, 9, 0])
        #expect(report.lastSevenDays.last?.day == zone.date(2026, 12, 22))
        #expect(report.wordsTotal == 9)
    }

    @Test func todayIsRightWhenTheClocksGoBack() throws {
        let folder = try TempFolder()
        let zone = Zone("America/New_York")
        let store = try makeStore(folder, zone: zone)
        // 1 November 2026 lasts 25 hours in New York.
        try store.save(dictation("first", at: zone.date(2026, 11, 1, 0, 1), words: 1))
        try store.save(dictation("last", at: zone.date(2026, 11, 1, 23, 58), words: 2))
        #expect(try store.report(now: zone.date(2026, 11, 1, 23, 59)).wordsToday == 3)

        let next = try store.report(now: zone.date(2026, 11, 2, 0, 1))
        #expect(next.wordsToday == 0)
        #expect(next.lastSevenDays.map(\.words) == [0, 0, 0, 0, 0, 3, 0])
    }

    @Test func todayIsRightWhenTheClocksGoForward() throws {
        let folder = try TempFolder()
        let zone = Zone("America/New_York")
        let store = try makeStore(folder, zone: zone)
        // 8 March 2026 lasts 23 hours in New York.
        try store.save(dictation("day before", at: zone.date(2026, 3, 7, 23, 58), words: 4))
        try store.save(dictation("first", at: zone.date(2026, 3, 8, 0, 1), words: 1))
        try store.save(dictation("day after", at: zone.date(2026, 3, 9, 0, 1), words: 2))

        let report = try store.report(now: zone.date(2026, 3, 9, 12))
        #expect(report.wordsToday == 2)
        #expect(report.lastSevenDays.map(\.words) == [0, 0, 0, 0, 4, 1, 2])
        #expect(report.lastSevenDays.map(\.day) == (3...9).map { zone.date(2026, 3, $0) })
    }

    @Test func anEmptyStoreReportsSevenEmptyDays() throws {
        let folder = try TempFolder()
        let report = try makeStore(folder).report(now: Date())
        #expect(report.lastSevenDays.count == 7)
        #expect(report.wordsTotal == 0)
        #expect(report.secondsTotal == 0)
    }
}
