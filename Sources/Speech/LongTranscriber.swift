import Contracts
import FluidAudio
import Foundation

/// Turns a long video or audio file into words with their times. Every dictation goes first.
public actor LongTranscriber: LongTranscribing {
    typealias Transcribe = @Sendable ([Float], BatchWindowReuseContext?) async throws -> [TimedWord]

    private static let peakCount = 600
    private static let peakBlock = 1_600  // 0.1 s
    private static let longestClaim = 48.0 * 3_600

    private let model: @Sendable () async -> ModelID?
    private let transcribe: Transcribe
    private var isDictating = false
    private var running: [UUID: Task<[TimedWord], Error>] = [:]
    /// The most sound held at once, in samples.
    private(set) var mostHeld = 0

    public init(engine: Engine) {
        self.init(model: { await engine.model }, transcribe: { try await engine.transcribeTimed($0, reuse: $1) })
    }

    init(model: @escaping @Sendable () async -> ModelID?, transcribe: @escaping Transcribe) {
        self.model = model
        self.transcribe = transcribe
    }

    /// A part is being transcribed right now.
    var isWorking: Bool { !running.isEmpty }

    /// While on, nothing runs: the part being transcribed stops, and is done again afterwards.
    public func setDictating(_ on: Bool) {
        isDictating = on
        if on { for work in running.values { work.cancel() } }
    }

    public func transcribe(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LongText {
        var reported = 0.0
        // Starts over when the model changes, so one file is never the work of two models.
        while true {
            if let text = try await read(url, progress: progress, reported: &reported) {
                progress(1)
                return text
            }
        }
    }

    /// Nil when the model changed on the way.
    private func read(
        _ url: URL, progress: @Sendable (Double) -> Void, reported: inout Double
    ) async throws -> LongText? {
        try await waitForDictation()
        let reader = try await MediaReader(url: url)
        var segmenter = PauseSegmenter(mode: .longMedia)
        var held: [Float] = []  // the open part, from `start` on
        var start = 0
        var peaks: [Float] = []  // one per 0.1 s
        var (peak, inPeak, count) = (Float(0), 0, 0)
        var words: [TimedWord] = []
        var hasGap = false
        var used: ModelID?
        var isAtEnd = false
        var isBroken = false

        while !isAtEnd {
            try await waitForDictation()
            var parts: [Range<Int>] = []
            let piece: [Float]?
            do {
                piece = try await reader.next()
            } catch is MediaError where count > 0 {
                // A file that is cut off or damaged, or a drive that stopped answering: what was read is kept.
                try Task.checkCancellation()
                (piece, isBroken) = (nil, true)
            }
            if let piece {
                for sample in piece {
                    peak = max(peak, abs(sample))
                    inPeak += 1
                    if inPeak == Self.peakBlock {
                        peaks.append(peak)
                        (peak, inPeak) = (0, 0)
                    }
                }
                count += piece.count
                held += piece
                mostHeld = max(mostHeld, held.count)
                parts = segmenter.append(piece)
            } else {
                isAtEnd = true
                if let last = segmenter.finish() { parts = [last] }
                if inPeak > 0 { peaks.append(peak) }
            }
            for part in parts {
                let sound = Array(held[part.lowerBound - start..<part.upperBound - start])
                held.removeFirst(sound.count)
                start = part.upperBound
                guard SpeechGate.hasAnySound(sound) else { continue }
                let before = await model()
                let from = Double(part.lowerBound) / 16_000
                if let heard = try await hear(sound) {
                    words += heard.map { TimedWord(text: $0.text, start: from + $0.start, end: from + $0.end) }
                } else {
                    words.append(TimedWord(text: "[missing]", start: from, end: Double(part.upperBound) / 16_000))
                    hasGap = true
                }
                let after = await model()
                used = used ?? before ?? after
                if after != used { return nil }
                // Below 1 until everything is put together.
                let done = min(0.99, Double(part.upperBound) / max(1, reader.seconds * 16_000))
                if done > reported {
                    reported = done
                    progress(done)
                }
            }
        }
        var seconds = Double(count) / 16_000
        if isBroken {
            let end = Self.end(claimed: reader.seconds, read: seconds)
            words.append(TimedWord(text: "[missing]", start: seconds, end: end))
            peaks += [Float](repeating: 0, count: max(0, Int(end * 16_000) / Self.peakBlock - peaks.count))
            (seconds, hasGap) = (end, true)
        }
        return LongText(words: words, seconds: seconds, peaks: Self.spread(peaks), hasGap: hasGap)
    }

    /// Nil when it failed twice. A dictation stopping it is not a failure.
    private func hear(_ sound: [Float]) async throws -> [TimedWord]? {
        // Keeps the finished windows, so a stopped part doesn't do them again.
        let memory = BatchWindowReuseContext(maximumEntries: 32)
        var failures = 0
        while failures < 2 {
            try await waitForDictation()
            let id = UUID()
            let work = Task(priority: .utility) { [transcribe] in try await transcribe(sound, memory) }
            running[id] = work
            let result = await withTaskCancellationHandler { await work.result } onCancel: { work.cancel() }
            running[id] = nil
            try Task.checkCancellation()
            switch result {
            case .success(let words): return words
            case .failure(let error as EngineError): throw error
            case .failure: if !work.isCancelled { failures += 1 }
            }
        }
        return nil
    }

    private func waitForDictation() async throws {
        try Task.checkCancellation()
        while isDictating { try await Task.sleep(for: .milliseconds(20)) }
    }

    /// Where a file that stopped early ends: where it says, if that is a length a recording can have.
    static func end(claimed: Double, read: Double) -> Double {
        claimed > read && claimed <= longestClaim ? claimed : read
    }

    /// 600 loudest samples, each of its own stretch of the file.
    private static func spread(_ peaks: [Float]) -> [Float] {
        guard !peaks.isEmpty else { return [Float](repeating: 0, count: peakCount) }
        return (0..<peakCount).map { i in
            let from = i * peaks.count / peakCount
            let to = max(from + 1, (i + 1) * peaks.count / peakCount)
            return min(1, peaks[from..<to].max()!)
        }
    }
}
