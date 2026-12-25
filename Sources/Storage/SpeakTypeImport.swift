import Foundation

/// Brings in SpeakType's totals. Only reads its file, and brings in no text.
public enum SpeakTypeImport {
    /// `skipped` counts entries that were unreadable or already imported, so both numbers add up to the whole file.
    public static func run(from url: URL, into store: Store) throws -> (added: Int, skipped: Int) {
        let entries = try JSONDecoder().decode([Lenient].self, from: Data(contentsOf: url))
        let good = entries.compactMap(\.entry).filter { $0.createdAt > 0 && $0.wordCount >= 0 && $0.durationSecs >= 0 }
        let added = try store.addStatistics(
            good.map { ($0.createdAt, Int64($0.wordCount), $0.durationSecs) }, source: "speaktype")
        return (added, entries.count - added)
    }

    private struct Entry: Decodable {
        let createdAt: Int64  // milliseconds
        let wordCount: Int32
        let durationSecs: Double
    }

    /// One bad entry must not stop the rest.
    private struct Lenient: Decodable {
        let entry: Entry?
        init(from decoder: any Decoder) throws { entry = try? Entry(from: decoder) }
    }
}
