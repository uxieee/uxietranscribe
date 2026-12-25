import Foundation

/// How the parts of a long dictation are made.
public enum JoinMode: Sendable {
    /// Cut at a real pause every one to two minutes; inside a part FluidAudio splits and merges. Few cuts keep the
    /// words right, and a part this long still fits in FluidAudio's memory of 32 windows (see docs/joins.md).
    case pauses
    /// Almost everything by FluidAudio, with a cut only after 6 minutes. Slow at stop.
    case fluidAudio
    /// For files and meetings: as `pauses`, but never longer than 3 minutes. Music under a voice has no pause.
    case longMedia
}

/// Decides where a recording is cut. Only looks at how loud it is. Ranges count samples from the start.
public struct PauseSegmenter: Sendable {
    // Everything below is in blocks of 20 ms.
    private static let block = 320
    private static let second = 50
    private static let shortestPause = 15  // 0.3 s
    private static let around = 3 * second
    /// A pause is this much quieter than the voice around it.
    private static let drop: Float = 12

    /// Once this much is waiting, the longest pause after `earliest` is the cut. Without one, the next pause is.
    private let decision: Int
    private let earliest: Int
    /// No part gets longer than this. Without a real pause, the quietest moment after `decision` is the cut.
    private let limit: Int?
    private var levels: [Float] = []
    /// The level of the voice in the 3 s before each block.
    private var voice: [Float] = []
    private var start = 0
    private var rest: [Float] = []

    public init(mode: JoinMode) {
        switch mode {
        case .pauses: self.init(earliest: 60, decision: 120)
        case .fluidAudio: self.init(earliest: 6 * 60, decision: 6 * 60)
        case .longMedia: self.init(earliest: 60, decision: 120, limit: 180)
        }
    }

    init(earliest: Int, decision: Int, limit: Int? = nil) {
        self.limit = limit.map { $0 * Self.second }
        self.earliest = earliest * Self.second
        self.decision = decision * Self.second
    }

    /// Returns the parts that are finished now.
    public mutating func append(_ samples: [Float]) -> [Range<Int>] {
        rest += samples
        guard rest.count >= Self.block else { return [] }
        var parts: [Range<Int>] = []
        var used = 0
        while rest.count - used >= Self.block {
            voice.append(Self.voiceLevel(levels.suffix(Self.around)))
            levels.append(SpeechGate.level(rest[used..<used + Self.block]))
            used += Self.block
            if let cut = cut() {
                parts.append(start * Self.block..<cut * Self.block)
                start = cut
            }
        }
        rest.removeFirst(used)
        return parts
    }

    /// Everything after the last cut, or nil when there is nothing.
    public mutating func finish() -> Range<Int>? {
        let part = start * Self.block..<levels.count * Self.block + rest.count
        return part.isEmpty ? nil : part
    }

    private func cut() -> Int? {
        let pending = levels.count - start
        if pending == decision {
            return longestPause(in: start + min(earliest, decision - Self.around)..<levels.count)
        }
        // Late: twice a second, look back far enough to know the voice after the pause too.
        if pending > decision, pending % (Self.second / 2) == 0,
            let pause = longestPause(in: levels.count - 2 * Self.around..<levels.count)
        {
            return pause
        }
        return pending == limit ? quietestMoment(in: start + decision..<levels.count) : nil
    }

    /// The middle of the quietest 0.3 s.
    private func quietestMoment(in range: Range<Int>) -> Int {
        let loudness = { (from: Int) in levels[from..<from + Self.shortestPause].reduce(0) { $0 + pow(10, $1 / 10) } }
        let from = (range.lowerBound...range.upperBound - Self.shortestPause).min { loudness($0) < loudness($1) }!
        return from + Self.shortestPause / 2
    }

    /// The middle of the longest pause, or nil when there is none.
    ///
    /// The voice can change while someone talks, so a pause is measured against the voice on both sides of it: it must be
    /// 12 dB under the softer one. Soft words between loud ones can still pass, so it must also be about as quiet as
    /// the quietest moment in the range.
    private func longestPause(in range: Range<Int>) -> Int? {
        let isQuiet = range.map { levels[$0] <= min(voice[$0], voiceAfter($0)) - Self.drop }
        var quietest = Float.infinity
        for run in Self.runs(of: isQuiet) where run.count >= Self.shortestPause {
            for i in run.lowerBound...run.upperBound - Self.shortestPause {
                let moment = levels[range.lowerBound + i..<range.lowerBound + i + Self.shortestPause]
                quietest = min(quietest, moment.max()!)
            }
        }
        let limit = max(quietest + 6, SpeechGate.clearLevel - Self.drop)
        let pauses = Self.runs(of: isQuiet.indices.map { isQuiet[$0] && levels[range.lowerBound + $0] <= limit })
        guard let longest = pauses.max(by: { $0.count < $1.count }), longest.count >= Self.shortestPause else { return nil }
        return range.lowerBound + (longest.lowerBound + longest.upperBound) / 2
    }

    private static func runs(of flags: [Bool]) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var from = 0
        for i in 0...flags.count where i == flags.count || !flags[i] {
            if i > from { runs.append(from..<i) }
            from = i + 1
        }
        return runs
    }

    private func voiceAfter(_ i: Int) -> Float {
        i + Self.around < voice.count ? voice[i + Self.around] : Self.voiceLevel(levels[i...])
    }

    /// What the loudest tenth reaches, so short pauses and room noise don't change it.
    /// Below -45 dBFS nothing counts as a voice.
    private static func voiceLevel(_ levels: ArraySlice<Float>) -> Float {
        guard !levels.isEmpty else { return SpeechGate.clearLevel }
        return max(SpeechGate.clearLevel, levels.sorted()[levels.count * 9 / 10])
    }
}
