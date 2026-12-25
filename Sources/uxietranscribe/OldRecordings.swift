import Foundation

/// SpeakType's old recordings, for the speed test. They are only read, straight into memory.
/// SpeakType kept most dictations as pieces of about four seconds, so the pieces are put together again.
struct OldRecordings {
    private struct Dictation {
        var seconds: Double
        var end: Double
        var lastPiece: Double
        var files: [URL]
    }
    private let dictations: [Dictation]

    init(folder: URL) throws {
        let pieces = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .compactMap { url -> (began: Double, seconds: Double, url: URL)? in
                let name = url.deletingPathExtension().lastPathComponent
                guard url.pathExtension == "wav", let began = Double(name.dropFirst("chunk-".count)) else { return nil }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                return (began, Double(max(0, size - 4_096)) / 32_000, url)
            }
            .sorted { $0.began < $1.began }
        var found: [Dictation] = []
        for piece in pieces {
            if let last = found.last, last.lastPiece >= 3.9, abs(piece.began - last.end) < 0.35 {
                found[found.count - 1].seconds += piece.seconds
                found[found.count - 1].end = piece.began + piece.seconds
                found[found.count - 1].lastPiece = piece.seconds
                found[found.count - 1].files.append(piece.url)
            } else {
                found.append(
                    Dictation(seconds: piece.seconds, end: piece.began + piece.seconds, lastPiece: piece.seconds, files: [piece.url]))
            }
        }
        dictations = found
    }

    /// The dictations closest to a length. For ten minutes: first the long one from a noisy room, which has few pauses,
    /// then several shorter ones put one after the other. Each is read only when it is its turn.
    func sounds(_ count: Int, near seconds: Double) -> [() -> [Float]] {
        func closest(to length: Double) -> [Dictation] {
            dictations.sorted { abs($0.seconds - length) < abs($1.seconds - length) }
        }
        guard seconds > 120 else {
            return closest(to: seconds).prefix(count).map { d in { d.files.flatMap(Self.samples) } }
        }
        guard let noisy = closest(to: 920).first else { return [] }
        var rest = dictations.filter { $0.seconds > 20 && $0.files != noisy.files }.makeIterator()
        let joined: [[[URL]]] = (1..<count).map { _ in
            var files: [[URL]] = []
            var total = 0.0
            while total < seconds, let next = rest.next() {
                files.append(next.files)
                total += next.seconds + 1
            }
            return files
        }
        return ([[noisy.files]] + joined).map { files in
            {
                let all = files.flatMap { $0.flatMap(Self.samples) + [Float](repeating: 0, count: 16_000) }
                return Array(all.prefix(Int(seconds * 16_000)))
            }
        }
    }

    /// 16-bit, 16 kHz, mono.
    private static func samples(_ url: URL) -> [Float] {
        guard let file = try? Data(contentsOf: url), let mark = file.range(of: Data("data".utf8)) else { return [] }
        return file[(mark.upperBound + 4)...].withUnsafeBytes { bytes in
            (0..<bytes.count / 2).map { Float(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32_768 }
        }
    }
}

/// Rows of the speed test: numbers only.
final class SpeedResults {
    private struct Row {
        let kind: String
        let number: Int
        let took: Double?
        let load: Double
    }
    private let file: FileHandle
    private var rows: [Row] = []

    init(file url: URL) throws {
        let path = url.path(percentEncoded: false)
        if !FileManager.default.fileExists(atPath: path) {
            try Data("run,number,length_s,stop_to_text_ms,load\n".utf8).write(to: url)
        }
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n").dropFirst() {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard cells.count == 5, let number = Int(cells[1]), let load = Double(cells[4]) else { continue }
            rows.append(Row(kind: cells[0], number: number, took: Double(cells[3]), load: load))
        }
        file = try FileHandle(forWritingTo: url)
        try file.seekToEnd()
    }

    func has(_ kind: String, _ number: Int) -> Bool { rows.contains { $0.kind == kind && $0.number == number } }

    func add(_ kind: String, _ number: Int, length: Double, took: Double?, load: Double) {
        rows.append(Row(kind: kind, number: number, took: took, load: load))
        let time = took.map { String(format: "%.0f", $0) } ?? "no text"
        let line = "\(kind),\(number),\(String(format: "%.1f", length)),\(time),\(String(format: "%.1f", load))\n"
        try? file.write(contentsOf: Data(line.utf8))
        try? file.synchronize()
        print(line, terminator: "")
        fflush(stdout)
    }

    /// The first of the ten-minute ones is from a noisy room with few pauses, so it gets a line of its own.
    func printSummary(_ kind: String) {
        let mine = rows.filter { $0.kind == kind }
        guard kind == "600" else { return printLine("\(kind) s", mine) }
        printLine("600 s, noisy room", mine.filter { $0.number == 0 })
        printLine("600 s, the others", mine.filter { $0.number != 0 })
    }

    private func printLine(_ name: String, _ mine: [Row]) {
        let times = mine.compactMap(\.took).sorted()
        guard let slowest = times.last else { return print("summary \(name): no results") }
        let loads = mine.map(\.load)
        print(
            String(
                format: "summary %@: %d with text, %d without, median %.0f ms, slowest 5%% %.0f ms, slowest %.0f ms, load %.1f to %.1f",
                name, times.count, mine.count - times.count, times[times.count / 2],
                times[min(times.count - 1, Int(Double(times.count) * 0.95))], slowest, loads.min() ?? 0, loads.max() ?? 0))
        fflush(stdout)
    }
}
