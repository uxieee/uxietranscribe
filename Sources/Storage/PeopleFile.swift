import Contracts
import Foundation
import Synchronization

public protocol SetAsidePeople {
    /// Voices are on the disk that the list doesn't show: a file that couldn't be read, or one half written.
    var hasSetAside: Bool { get }
}

/// The people the user named, and what their voices sound like. The only place voice numbers are ever written:
/// `People/people.json` in the data folder, readable by the user only and left out of backups.
public final class PeopleFile: PeopleStore, SetAsidePeople {
    private let folder: URL
    private let library: Store?
    private let lock = Mutex(())

    /// Forgetting someone also takes their unconfirmed names out of the meetings and files in `library`.
    public init(data: URL, library: Store?) {
        folder = data.appending(path: "People", directoryHint: .isDirectory)
        self.library = library
    }

    private var file: URL { folder.appending(path: "people.json") }

    public var hasSetAside: Bool {
        lock.withLock { _ in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            return names.contains { $0.hasPrefix("people.") && $0 != "people.json" }
        }
    }

    public func people() throws -> [Person] {
        try lock.withLock { _ in try read() }
    }

    public func save(_ p: Person) throws {
        try lock.withLock { _ in
            var people = try read()
            if let i = people.firstIndex(where: { $0.id == p.id }) { people[i] = p } else { people.append(p) }
            try write(people)
        }
    }

    public func forget(_ id: UUID) throws {
        try lock.withLock { _ in
            try write(try read().filter { $0.id != id })
            // Nobody can be taken out of a file that can't be read, so every other copy goes.
            try remove { $0 != "people.json" }
        }
        try library?.forgetGuesses(of: id)
    }

    public func forgetAll() throws {
        try lock.withLock { _ in try remove { _ in true } }
        try library?.forgetGuesses(of: nil)
    }

    /// A file that can't be understood is kept aside, so nothing is lost by accident.
    private func read() throws -> [Person] {
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        do {
            return try JSONDecoder().decode([Person].self, from: data)
        } catch is DecodingError {
            try FileManager.default.moveItem(
                at: file, to: folder.appending(path: "people.unreadable-\(UUID().uuidString).json"))
            return []
        }
    }

    /// Written whole, beside the old one, and then put in its place.
    private func write(_ people: [Person]) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        try leaveOutOfBackups(folder)
        let new = folder.appending(path: "people.new")
        try? files.removeItem(at: new)
        guard files.createFile(atPath: new.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try leaveOutOfBackups(new)
        let handle = try FileHandle(forWritingTo: new)
        defer { try? handle.close() }
        try handle.write(contentsOf: JSONEncoder().encode(people))
        try handle.synchronize()
        guard rename(new.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    private func leaveOutOfBackups(_ url: URL) throws {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func remove(_ goes: (String) -> Bool) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: folder.path) else { return }
        for name in try files.contentsOfDirectory(atPath: folder.path) where goes(name) {
            try files.removeItem(at: folder.appending(path: name))
        }
    }
}
