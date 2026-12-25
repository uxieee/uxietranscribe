import Contracts
import FluidAudio
import Foundation

/// One dictation. Transcribes finished parts while the user is still talking, so little is left at stop.
public actor LiveSession: SpeechSession {
    public typealias Transcribe = @Sendable ([Float], BatchWindowReuseContext?) async throws -> String

    private enum Heard {
        case text(String), nothing, failed
        /// The model answered, but without words. `finish` decides what that means.
        case empty

        var isEmpty: Bool { if case .empty = self { true } else { false } }
        var isText: Bool { if case .text = self { true } else { false } }
    }

    private static let longestWindow = 15 * 16_000
    private static let silenceInFront = 4_800  // 0.3 s
    private static let repeatAfter = 13 * 16_000
    private static let wakeEvery = 2 * 16_000

    private let transcribe: Transcribe
    private var segmenter: PauseSegmenter
    /// Kept until `finish` returns, so any part can be tried again.
    private var samples: [Float] = []
    private var parts: [(range: Range<Int>, work: Task<Heard, Never>)] = []
    private var isCancelled = false

    // The part that is still open.
    private var openStart = 0
    private var memory: BatchWindowReuseContext?
    private var rehearsal: Task<Void, Never>?
    private var isRehearsing = false
    private var rehearsedTo = 0

    // Keeping the model in memory during a long dictation.
    private let wake: @Sendable () async -> Void
    private let pause: @Sendable () async throws -> Void
    private var nextWake = 0
    private var waker: Task<Void, Error>?

    public init(transcribe: @escaping Transcribe, mode: JoinMode) {
        self.init(transcribe: transcribe, segmenter: PauseSegmenter(mode: mode))
    }

    /// `wake` is called at the first sound and every 2 s of it, after `pause`. The last sound of a recording
    /// arrives just before `finish`, so the pause lets `finish` drop a wake that would run after stop.
    init(
        transcribe: @escaping Transcribe, segmenter: PauseSegmenter, wake: @escaping @Sendable () async -> Void = {},
        pause: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for: .milliseconds(200)) }
    ) {
        self.transcribe = transcribe
        self.segmenter = segmenter
        self.wake = wake
        self.pause = pause
    }

    var samplesHeld: Int { samples.count }

    public func append(_ new: [Float]) {
        guard !isCancelled else { return }
        samples += new
        wakeIfDue()
        for part in segmenter.append(new) { close(part) }
        rehearseIfLong()
    }

    public func finish() async -> SpeechOutcome {
        waker?.cancel()
        if !isCancelled, let last = segmenter.finish() { close(last) }
        var heard: [Heard] = []
        let ranges = parts.map(\.range)
        for part in parts { heard.append(await part.work.value) }
        await judgeEmptyParts(&heard, ranges)
        let wasCancelled = isCancelled
        release()
        return wasCancelled ? .quiet : Self.outcome(of: heard)
    }

    public func cancel() {
        isCancelled = true
        waker?.cancel()
        for part in parts { part.work.cancel() }
        rehearsal?.cancel()
        release()
    }

    private func release() {
        samples = []
        parts = []
        memory = nil
        rehearsal = nil
    }

    private func wakeIfDue() {
        guard samples.count > nextWake else { return }
        nextWake = samples.count + Self.wakeEvery - 1
        waker = Task { [wake, pause] in
            try await pause()
            try Task.checkCancellation()
            await wake()
        }
    }

    // MARK: Parts

    private func close(_ part: Range<Int>) {
        let (memory, rehearsal) = (memory, rehearsal)
        parts.append((part, Task { await self.hear(part, memory: memory, after: rehearsal) }))
        openStart = part.upperBound
        rehearsedTo = openStart
        self.memory = nil
        self.rehearsal = nil
        isRehearsing = false
    }

    private func hear(_ part: Range<Int>, memory: BatchWindowReuseContext?, after rehearsal: Task<Void, Never>?) async -> Heard {
        await rehearsal?.value
        for _ in 1...2 {
            guard !isCancelled else { return .nothing }
            let sound = Array(samples[part])
            guard SpeechGate.hasAnySound(sound) else { return .nothing }
            guard let answer = try? await transcribe(sound, memory) else { continue }
            let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .empty : .text(text)
        }
        return isCancelled ? .nothing : .failed
    }

    /// Noise gives no words, and that is right. A part as loud as the voice should have some: it gets a second try,
    /// with a little silence in front, and counts as failed when it stays empty.
    private func judgeEmptyParts(_ heard: inout [Heard], _ ranges: [Range<Int>]) async {
        for i in heard.indices where heard[i].isEmpty && !isCancelled && soundsLikeVoice(ranges[i], heard, ranges) {
            let sound = [Float](repeating: 0, count: Self.silenceInFront) + samples[ranges[i]]
            let answer = (try? await transcribe(sound, nil))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !answer.isEmpty { heard[i] = .text(answer) }
        }
        guard !isCancelled else { return }
        let voices = heard.indices.map { heard[$0].isEmpty && soundsLikeVoice(ranges[$0], heard, ranges) }
        for i in heard.indices where heard[i].isEmpty { heard[i] = voices[i] ? .failed : .nothing }
    }

    /// Compared with the parts that gave text. Without any, clear sound is enough.
    private func soundsLikeVoice(_ part: Range<Int>, _ heard: [Heard], _ ranges: [Range<Int>]) -> Bool {
        let spoken = heard.indices.filter { heard[$0].isText }.map { ranges[$0] }
        guard !spoken.isEmpty else { return SpeechGate.hasClearSound(Array(samples[part])) }
        return SpeechGate.loudestTenth(of: samples, in: [part]) >= SpeechGate.loudestTenth(of: samples, in: spoken) - 12
    }

    private static func outcome(of heard: [Heard]) -> SpeechOutcome {
        var words: [String] = []
        var (hasText, hasGap) = (false, false)
        for part in heard {
            switch part {
            case .text(let text):
                words.append(text)
                hasText = true
            case .failed:
                words.append("[missing]")
                hasGap = true
            case .nothing, .empty:
                break
            }
        }
        if hasText { return .text(SpokenText(text: words.joined(separator: " "), hasGap: hasGap)) }
        return hasGap ? .failed : .quiet
    }

    // MARK: A part longer than the model's window

    /// Transcribes the open part every 13 s. The text is thrown away, but the memory keeps the finished windows,
    /// so the real pass at the end only has the newest sound left to do.
    private func rehearseIfLong() {
        let end = samples.count
        guard end - openStart > Self.longestWindow, !isRehearsing,
            rehearsedTo == openStart || end - rehearsedTo >= Self.repeatAfter
        else { return }
        let memory = memory ?? BatchWindowReuseContext(maximumEntries: 32)
        self.memory = memory
        let start = openStart
        rehearsedTo = end
        isRehearsing = true
        let sound = Array(samples[start..<end])
        rehearsal = Task {
            _ = try? await transcribe(sound, memory)
            if openStart == start { isRehearsing = false }
        }
    }
}
