import Contracts
import Foundation

/// Texts from files and meetings, in tables of their own. They stay until deleted and are in no statistics.
extension Store: LibraryStore {
    static func createLibraryTables(in database: Database) throws {
        try database.run(
            """
            CREATE TABLE IF NOT EXISTS files(
              id TEXT PRIMARY KEY, added_at_ms INTEGER NOT NULL, url TEXT NOT NULL, state TEXT NOT NULL,
              body TEXT NOT NULL)
            """)
        // A name of its own table: the version before writes exactly five values into `files`, and must still work.
        try database.run("CREATE TABLE IF NOT EXISTS file_names(id TEXT PRIMARY KEY, name TEXT NOT NULL)")
        // Who speaks in a file, for the same reason in a table of its own. Never what anyone sounds like.
        try database.run("CREATE TABLE IF NOT EXISTS file_speakers(id TEXT PRIMARY KEY, body TEXT NOT NULL)")
        // The version before deletes a file without knowing this table.
        try database.run("DELETE FROM file_speakers WHERE id NOT IN (SELECT id FROM files)")
        // A file's size and date when it was added, again in a table of its own.
        try database.run(
            """
            CREATE TABLE IF NOT EXISTS file_originals(
              id TEXT PRIMARY KEY, size INTEGER NOT NULL, changed_ms INTEGER NOT NULL)
            """)
        try database.run("DELETE FROM file_originals WHERE id NOT IN (SELECT id FROM files)")
        try database.run(
            """
            CREATE TABLE IF NOT EXISTS meetings(
              id TEXT PRIMARY KEY, started_at_ms INTEGER NOT NULL, body TEXT NOT NULL)
            """)
        try createFolderTables(in: database)
    }

    /// Newest first. A row that can't be read is left out, and stays where it is.
    public func files() throws -> [FileText] {
        try database.withLock { database in
            try database.query(
                """
                SELECT files.id, added_at_ms, url, state, files.body, name, file_speakers.body, size, changed_ms
                FROM files
                LEFT JOIN file_names ON file_names.id = files.id
                LEFT JOIN file_speakers ON file_speakers.id = files.id
                LEFT JOIN file_originals ON file_originals.id = files.id
                ORDER BY added_at_ms DESC, files.rowid DESC
                """
            ) { row -> FileText? in
                guard let id = UUID(uuidString: row.text(0)), let url = URL(string: row.text(2)),
                    let state = try? decode(WorkState.self, row.text(3))
                else { return nil }
                // Empty when there is no row for it.
                let name = row.text(5)
                var file = FileText(
                    id: id, url: url, addedAt: Date(milliseconds: row.int(1)), state: state, text: row.text(4),
                    name: name.isEmpty ? nil : name)
                // Left out when there is none, when it can't be read, or when it belongs to an earlier text.
                if let found = try? decode(FileSpeakers.self, row.text(6)), found.textLength == file.text.utf8.count {
                    (file.speakers, file.spans, file.paragraphs) = (found.speakers, found.spans, found.paragraphs)
                }
                // A date of 0 is no date: there is no row for it.
                if row.int(8) != 0 { file.original = FileFacts(size: row.int(7), changed: Date(milliseconds: row.int(8))) }
                return file
            }.compactMap(\.self)
        }
    }

    /// Every id in the table, also of rows that can't be read. Throws when the table can't be.
    public func fileIDs() throws -> Set<UUID> {
        try database.withLock { database in
            Set(try database.query("SELECT id FROM files") { UUID(uuidString: $0.text(0)) }.compactMap(\.self))
        }
    }

    public func save(_ f: FileText) throws {
        let state = try encode(f.state)
        let found = FileSpeakers(
            speakers: f.speakers, spans: f.spans, paragraphs: f.paragraphs, textLength: f.text.utf8.count)
        let speakers = f.speakers.isEmpty && f.spans.isEmpty && f.paragraphs.isEmpty ? nil : try encode(found)
        try database.withLock { database in
            try database.run(
                """
                INSERT INTO files VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET url = excluded.url, state = excluded.state, body = excluded.body
                """,
                [
                    .text(f.id.uuidString), .int(f.addedAt.milliseconds), .text(f.url.absoluteString), .text(state),
                    .text(f.text),
                ])
            if let name = f.name {
                try database.run(
                    "INSERT INTO file_names VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET name = excluded.name",
                    [.text(f.id.uuidString), .text(name)])
            } else {
                try database.run("DELETE FROM file_names WHERE id = ?", [.text(f.id.uuidString)])
            }
            if let speakers {
                try database.run(
                    "INSERT INTO file_speakers VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET body = excluded.body",
                    [.text(f.id.uuidString), .text(speakers)])
            } else {
                try database.run("DELETE FROM file_speakers WHERE id = ?", [.text(f.id.uuidString)])
            }
            if let original = f.original {
                try database.run(
                    """
                    INSERT INTO file_originals VALUES (?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET size = excluded.size, changed_ms = excluded.changed_ms
                    """, [.text(f.id.uuidString), .int(original.size), .int(original.changed.milliseconds)])
            } else {
                try database.run("DELETE FROM file_originals WHERE id = ?", [.text(f.id.uuidString)])
            }
        }
    }

    /// Throws in the same cases as deleting a dictation's text.
    public func deleteFile(_ id: UUID) throws {
        try delete(id, from: "files", "file_names", "file_speakers", "file_originals")
    }

    /// Newest first, leaving out rows that can't be read, like the files.
    public func meetings() throws -> [Meeting] {
        try database.withLock { database in
            try database.query("SELECT body FROM meetings ORDER BY started_at_ms DESC, rowid DESC") { row in
                try? decode(Meeting.self, row.text(0))
            }.compactMap(\.self)
        }
    }

    public func save(_ m: Meeting) throws {
        let body = try encode(m)
        try database.withLock { database in
            try database.run(
                "INSERT INTO meetings VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET body = excluded.body",
                [.text(m.id.uuidString), .int(m.startedAt.milliseconds), .text(body)])
        }
    }

    public func deleteMeeting(_ id: UUID) throws { try delete(id, from: "meetings") }

    /// Takes the names that were only guessed out of every meeting and file: of one person, or with nil of anyone.
    /// Names the user gave or confirmed stay.
    func forgetGuesses(of person: UUID?) throws {
        func kept(_ names: [Int: SpeakerName]) -> [Int: SpeakerName] {
            names.filter { !$0.value.isGuess || person != nil && $0.value.person != person }
        }
        try database.withLock { database in
            try database.transaction {
                for (id, body) in try database.query("SELECT id, body FROM meetings", row: { ($0.text(0), $0.text(1)) }) {
                    guard var meeting = try? decode(Meeting.self, body), kept(meeting.speakers) != meeting.speakers
                    else { continue }
                    meeting.speakers = kept(meeting.speakers)
                    try database.run("UPDATE meetings SET body = ? WHERE id = ?", [.text(try encode(meeting)), .text(id)])
                }
                let files = try database.query("SELECT id, body FROM file_speakers", row: { ($0.text(0), $0.text(1)) })
                for (id, body) in files {
                    guard var found = try? decode(FileSpeakers.self, body), kept(found.speakers) != found.speakers
                    else { continue }
                    found.speakers = kept(found.speakers)
                    try database.run(
                        "UPDATE file_speakers SET body = ? WHERE id = ?", [.text(try encode(found)), .text(id)])
                }
            }
            try? database.eraseDeletedText()
        }
    }

    private func delete(_ id: UUID, from tables: String...) throws {
        try database.withLock { database in
            for table in tables { try database.run("DELETE FROM \(table) WHERE id = ?", [.text(id.uuidString)]) }
            try database.run("DELETE FROM folder_items WHERE item = ?", [.text(id.uuidString)])
            try database.eraseDeletedText()
        }
    }
}

/// What is kept about the speakers of one file.
private struct FileSpeakers: Codable {
    var speakers: [Int: SpeakerName]
    let spans: [SpeakerSpan]
    let paragraphs: [Paragraph]
    /// Of the text they belong to, so they are never shown with another.
    let textLength: Int
}

private func encode(_ value: some Encodable) throws -> String {
    String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
}

private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}
