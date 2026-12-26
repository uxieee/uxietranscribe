import Contracts
import Foundation

/// A folder for meetings and files. It is only a name in the database: nothing on the disk moves.
public struct Folder: Identifiable, Hashable, Sendable {
    public let id: UUID
    public var name: String
    public var isOpen: Bool

    public init(id: UUID = UUID(), name: String, isOpen: Bool = true) {
        (self.id, self.name, self.isOpen) = (id, name, isOpen)
    }
}

public enum FolderError: Error, Equatable {
    case noName
    case nameTaken
}

/// In tables of their own, which 1.2 doesn't know: it renames and deletes without touching them.
extension Store {
    static func createFolderTables(in database: Database) throws {
        try database.run(
            "CREATE TABLE IF NOT EXISTS folders(id TEXT PRIMARY KEY, name TEXT NOT NULL, is_open INTEGER NOT NULL)")
        try database.run("CREATE TABLE IF NOT EXISTS folder_items(item TEXT PRIMARY KEY, folder TEXT NOT NULL)")
        // What 1.2 deleted leaves its mark behind. An item is a meeting or a file, so both are asked.
        try database.run(
            "DELETE FROM folder_items WHERE item NOT IN (SELECT id FROM files) AND item NOT IN (SELECT id FROM meetings)")
    }

    public func folders() throws -> [Folder] {
        try database.withLock { database in
            try database.query("SELECT id, name, is_open FROM folders ORDER BY rowid") { row -> Folder? in
                guard let id = UUID(uuidString: row.text(0)) else { return nil }
                return Folder(id: id, name: row.text(1), isOpen: row.int(2) != 0)
            }.compactMap(\.self)
        }
    }

    /// Which folder each item is in. An item whose folder isn't there is in none.
    public func placements() throws -> [UUID: UUID] {
        try database.withLock { database in
            let found = try database.query(
                "SELECT item, folder FROM folder_items WHERE folder IN (SELECT id FROM folders)"
            ) { row in (UUID(uuidString: row.text(0)), UUID(uuidString: row.text(1))) }
            return found.reduce(into: [:]) { if let item = $1.0, let folder = $1.1 { $0[item] = folder } }
        }
    }

    /// Makes the folder, or renames, opens or closes it. A name that is empty or another folder's isn't taken.
    public func save(_ folder: Folder) throws {
        let name = folder.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { throw FolderError.noName }
        try database.withLock { database in
            var before: String?
            try database.transaction {
                let others = try database.query("SELECT id, name FROM folders") { ($0.text(0), $0.text(1)) }
                before = others.first { $0.0 == folder.id.uuidString }?.1
                if others.contains(where: { id, other in
                    id != folder.id.uuidString && other.compare(name, options: .caseInsensitive) == .orderedSame
                }) {
                    throw FolderError.nameTaken
                }
                try database.run(
                    """
                    INSERT INTO folders VALUES (?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET name = excluded.name, is_open = excluded.is_open
                    """, [.text(folder.id.uuidString), .text(name), .int(folder.isOpen ? 1 : 0)])
            }
            // The new name is saved by now; a failed clean-up is made good by the next one.
            if let before, before != name { try? database.eraseDeletedText() }
        }
    }

    /// The folder only: what was in it is in none. All in one step, and its name is wiped like a deleted text.
    public func deleteFolder(_ id: UUID) throws {
        try database.withLock { database in
            try database.transaction {
                try database.run("DELETE FROM folder_items WHERE folder = ?", [.text(id.uuidString)])
                try database.run("DELETE FROM folders WHERE id = ?", [.text(id.uuidString)])
            }
            try database.eraseDeletedText()
        }
    }

    /// Nil takes the item out. A folder that isn't there takes nothing, so the item stays where it was.
    public func put(_ item: UUID, in folder: UUID?) throws {
        try database.withLock { database in
            guard let folder else {
                try database.run("DELETE FROM folder_items WHERE item = ?", [.text(item.uuidString)])
                return
            }
            try database.run(
                """
                INSERT INTO folder_items SELECT ?, id FROM folders WHERE id = ?
                ON CONFLICT(item) DO UPDATE SET folder = excluded.folder
                """, [.text(item.uuidString), .text(folder.uuidString)])
        }
    }
}
