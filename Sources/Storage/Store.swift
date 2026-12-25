import Contracts
import Foundation
import SQLite3
import Synchronization

/// Statistics for every dictation, kept forever, and the text of the newest five.
public final class Store: DictationStore {
    public static let keptTexts = 5

    let database: Mutex<Database>
    private let calendar: @Sendable () -> Calendar

    /// `calendar` is asked every time, so "today" follows a change of time zone.
    public init(url: URL, calendar: @escaping @Sendable () -> Calendar) throws {
        self.calendar = calendar
        let database = try Database(url: url)
        try database.run("PRAGMA journal_mode = WAL")
        try database.run("PRAGMA secure_delete = ON")
        try database.run("PRAGMA temp_store = MEMORY")
        try database.run(
            """
            CREATE TABLE IF NOT EXISTS dictations(
              id TEXT PRIMARY KEY, created_at_ms INTEGER NOT NULL, words INTEGER NOT NULL,
              seconds REAL NOT NULL, source TEXT NOT NULL,
              UNIQUE(source, created_at_ms, words, seconds))
            """)
        try database.run("CREATE TABLE IF NOT EXISTS texts(id TEXT PRIMARY KEY, body TEXT NOT NULL)")
        try Self.createLibraryTables(in: database)
        // Finishes the clean-up if the app stopped between a deletion and its checkpoint.
        // It must not stop the app from opening: every save and deletion does it again.
        try? database.eraseDeletedText()
        self.database = Mutex(database)
    }

    public func save(_ d: Dictation) throws {
        try database.withLock { database in
            try database.transaction {
                try database.run(
                    "INSERT INTO dictations VALUES (?, ?, ?, ?, 'app')",
                    [
                        .text(d.id.uuidString), .int(d.createdAt.milliseconds), .int(Int64(d.words)),
                        .double(d.seconds),
                    ])
                try database.run("INSERT INTO texts VALUES (?, ?)", [.text(d.id.uuidString), .text(d.text)])
                try database.run(
                    """
                    DELETE FROM texts WHERE id NOT IN (
                      SELECT texts.id FROM texts JOIN dictations USING (id)
                      ORDER BY created_at_ms DESC, dictations.rowid DESC LIMIT ?)
                    """, [.int(Int64(Self.keptTexts))])
            }
            // The dictation is saved by now, so a failed clean-up must not look like a failed save.
            // The next save, deletion or launch does it again.
            try? database.eraseDeletedText()
        }
    }

    /// Newest first.
    public func recent(_ limit: Int) throws -> [Dictation] {
        try database.withLock { database in
            try database.query(
                """
                SELECT id, created_at_ms, seconds, words, body FROM texts JOIN dictations USING (id)
                ORDER BY created_at_ms DESC, dictations.rowid DESC LIMIT ?
                """, [.int(Int64(max(0, limit)))]
            ) { row in
                Dictation(
                    id: UUID(uuidString: row.text(0)) ?? UUID(), createdAt: Date(milliseconds: row.int(1)),
                    seconds: row.double(2), words: Int(row.int(3)), text: row.text(4))
            }
        }
    }

    /// Deletes the text only. Its statistics stay.
    /// Throws if the text is gone from History but could not be erased from the files yet.
    public func delete(_ id: UUID) throws {
        try database.withLock { database in
            try database.run("DELETE FROM texts WHERE id = ?", [.text(id.uuidString)])
            try database.eraseDeletedText()
        }
    }

    /// Deletes every text. Statistics stay. Throws in the same cases as `delete`.
    public func deleteAllText() throws {
        try database.withLock { database in
            try database.run("DELETE FROM texts")
            try database.eraseDeletedText()
        }
    }

    public func report(now: Date) throws -> StatsReport {
        let days = DayRange.lastSeven(endingAt: now, calendar: calendar())
        return try database.withLock { database in
            let totals = try database.query(
                "SELECT COALESCE(SUM(words), 0), COALESCE(SUM(seconds), 0) FROM dictations"
            ) { (words: Int($0.int(0)), seconds: $0.double(1)) }
            let week = try days.map { day in
                try database.query(
                    """
                    SELECT COUNT(*), COALESCE(SUM(words), 0) FROM dictations
                    WHERE created_at_ms >= ? AND created_at_ms < ?
                    """, [.int(day.start.milliseconds), .int(day.end.milliseconds)]
                ) { (day: day.start, dictations: Int($0.int(0)), words: Int($0.int(1))) }[0]
            }
            return StatsReport(
                wordsToday: week.last?.words ?? 0, wordsThisWeek: week.reduce(0) { $0 + $1.words },
                wordsTotal: totals[0].words, secondsTotal: totals[0].seconds, lastSevenDays: week)
        }
    }

    /// Adds statistics without text. Entries already there are left alone. Returns how many were new.
    func addStatistics(
        _ entries: [(createdAtMs: Int64, words: Int64, seconds: Double)], source: String
    ) throws -> Int {
        try database.withLock { database in
            try database.transaction {
                var added = 0
                for entry in entries {
                    try database.run(
                        """
                        INSERT INTO dictations VALUES (?, ?, ?, ?, ?)
                        ON CONFLICT(source, created_at_ms, words, seconds) DO NOTHING
                        """,
                        [
                            .text(UUID().uuidString), .int(entry.createdAtMs), .int(entry.words),
                            .double(entry.seconds), .text(source),
                        ])
                    added += database.changes
                }
                return added
            }
        }
    }
}

extension Database {
    /// `secure_delete` overwrites deleted text in the main file; this empties the WAL, which still holds it.
    func eraseDeletedText() throws {
        // SQLite reports a blocked checkpoint in the first column, not as an error.
        let blocked = try query("PRAGMA wal_checkpoint(TRUNCATE)") { $0.int(0) != 0 }.first ?? true
        if blocked { throw DatabaseError(code: SQLITE_BUSY, message: "Deleted text is not erased yet") }
    }
}

extension Date {
    var milliseconds: Int64 { Int64((timeIntervalSince1970 * 1_000).rounded()) }
    init(milliseconds: Int64) { self.init(timeIntervalSince1970: Double(milliseconds) / 1_000) }
}
