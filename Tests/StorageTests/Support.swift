import Contracts
import Foundation
import Synchronization

@testable import Storage

/// A folder that removes itself when the test ends.
final class TempFolder {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appending(path: "uxie-storage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    var database: URL { url.appending(path: "data.sqlite") }

    /// Every byte of the database, its WAL and its shared memory file.
    func rawBytes() throws -> Data {
        try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("data.sqlite") }
            .reduce(into: Data()) { $0.append(try Data(contentsOf: $1)) }
    }
}

/// The Mac's time zone, which a test can change while the store is open.
final class Zone: Sendable {
    private let name: Mutex<String>

    init(_ name: String) { self.name = Mutex(name) }

    func move(to newName: String) { name.withLock { $0 = newName } }

    var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: name.withLock { $0 })!
        return calendar
    }

    func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }
}

func makeStore(_ folder: TempFolder, zone: Zone = Zone("Asia/Tokyo")) throws -> Store {
    try Store(url: folder.database, calendar: { zone.calendar })
}

func dictation(_ text: String, at date: Date, words: Int = 3, seconds: Double = 2) -> Dictation {
    Dictation(id: UUID(), createdAt: date, seconds: seconds, words: words, text: text)
}
