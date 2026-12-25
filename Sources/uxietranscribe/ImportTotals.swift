import AppKit
import CryptoKit
import SQLite3
import Storage

/// `--import-totals`: brings in SpeakType's totals again and prints counts only. Never changes SpeakType's file.
@MainActor enum ImportTotals {
    static func run() {
        defer { NSApp.terminate(nil) }
        let places = Places.chosen, file = Places.speakType
        let database = places.data.appending(path: "data.sqlite")
        do {
            try FileManager.default.createDirectory(at: places.data, withIntermediateDirectories: true)
            let before = try fingerprint(file)
            let store = try Store(url: database, calendar: { .current })
            let result = try SpeakTypeImport.run(from: file, into: store)
            let theirs = try speakType(file), ours = try imported(database)
            print("added: \(result.added), skipped: \(result.skipped)")
            print("SpeakType: \(theirs.dictations) dictations, \(theirs.words) words")
            print("uxietranscribe, from SpeakType: \(ours.dictations) dictations, \(ours.words) words")
            print("the same: \(theirs == ours ? "yes" : "NO")")
            print("SpeakType's file is unchanged: \(try fingerprint(file) == before ? "yes" : "NO")")
        } catch {
            print("The import failed.")
        }
        fflush(stdout)
    }

    private struct Totals: Equatable { var dictations: Int, words: Int }
    private struct Unreadable: Error {}

    private static func fingerprint(_ file: URL) throws -> String {
        let changed = try FileManager.default.attributesOfItem(atPath: file.path(percentEncoded: false))[.modificationDate] as? Date
        let digest = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        return "\(digest) \(changed?.timeIntervalSince1970 ?? 0)"
    }

    /// Counted straight from the file, not by the importer.
    private static func speakType(_ file: URL) throws -> Totals {
        guard let entries = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]] else {
            throw Unreadable()
        }
        return Totals(dictations: entries.count, words: entries.reduce(0) { $0 + (($1["wordCount"] as? Int) ?? 0) })
    }

    private static func imported(_ database: URL) throws -> Totals {
        var connection: OpaquePointer?, statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
            sqlite3_close(connection)
        }
        let query = "SELECT COUNT(*), COALESCE(SUM(words), 0) FROM dictations WHERE source = 'speaktype'"
        guard sqlite3_open_v2(database.path(percentEncoded: false), &connection, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
            sqlite3_prepare_v2(connection, query, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW
        else { throw Unreadable() }
        return Totals(dictations: Int(sqlite3_column_int64(statement, 0)), words: Int(sqlite3_column_int64(statement, 1)))
    }
}
