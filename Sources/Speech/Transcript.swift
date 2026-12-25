import Contracts
import Foundation

/// Turns words with their times into the texts of files and meetings. Word for word: nothing is cleaned up.
public enum Transcript {
    private static let paragraphPause = 2.0
    private static let turnPause = 1.0
    // What makes words under "Me" an echo of "Them". All of it must hold, because when unsure, a word is kept.
    private static let shortestEcho = 4
    private static let matching = 0.8
    /// A stretch with a word that doesn't match needs this many that do: "move the party to next" is 4 of 5 against
    /// "move the launch to next", and may well be my own sentence.
    private static let matchedAroundADifference = 5
    // An echo starts a little after what it repeats: up to 0.56 s was measured with a Bluetooth speaker.
    // It can't start before it, apart from the small error in word times.
    private static let latest = 0.7
    private static let earliest = -0.2
    /// Their words an echo may skip between two that match.
    private static let skipped = 2
    // A meeting on speakers, not headphones: this much of what they said is under "Me" too, in this many places.
    // Without that, matching words are two people saying the same thing, and everything is kept.
    private static let echoedShare = 0.2
    private static let echoedPlaces = 3
    private static let dictated = "[left out: you were dictating]"

    public static func paragraphs(_ words: [TimedWord]) -> String {
        grouped(words, pause: paragraphPause).map(text).joined(separator: "\n\n")
    }

    /// "Me" without what the microphone only heard from the speakers.
    public static func withoutEchoes(me: [TimedWord], them: [TimedWord]) -> [TimedWord] {
        let twin = twins(of: me, in: them)
        var isEcho = [Bool](repeating: false, count: me.count)
        var (places, echoed) = (0, 0)
        var first = 0
        while first < me.count {
            guard twin[first] != nil, let last = endOfEcho(from: first, me: me, twin: twin) else {
                first += 1
                continue
            }
            places += 1
            var before = first
            for i in first...last {
                guard let theirs = twin[i] else { continue }
                isEcho[i] = true
                echoed += 1
                // Words between two matches are misheard echoes when theirs has as many words in that place.
                // With more of mine than of theirs, some are my own, and there is no telling which.
                let mine = i - before - 1
                if mine > 0, mine <= theirs - twin[before]! - 1 {
                    for between in before + 1..<i where !isMark(me[between]) { isEcho[between] = true }
                }
                before = i
            }
            first = last + 1
        }
        let theirWords = them.count { !isMark($0) }
        guard places >= echoedPlaces, Double(echoed) >= echoedShare * Double(theirWords) else { return me }
        return me.indices.filter { !isEcho[$0] }.map { me[$0] }
    }

    public static func turns(me: [TimedWord], them: [TimedWord], leftOut: [LeftOut]) -> [Turn] {
        turns(me: me, them: them, speakers: [], leftOut: leftOut)
    }

    /// With more than one speaker in `speakers`, "Them" is split by who speaks.
    public static func turns(
        me: [TimedWord], them: [TimedWord], speakers: [SpeakerSpan], leftOut: [LeftOut]
    ) -> [Turn] {
        let who = Speakers.speakers(of: them, in: speakers)
        // Their words that belong together: one speaker, no long pause.
        var theirs: [(words: [TimedWord], speaker: Int?)] = []
        for (word, speaker) in zip(them, who) {
            if let last = theirs.last, last.speaker == speaker, word.start - last.words.last!.end < turnPause {
                theirs[theirs.count - 1].words.append(word)
            } else {
                theirs.append(([word], speaker))
            }
        }
        let mine = grouped(withoutEchoes(me: me, them: them), pause: turnPause)
        var all: [(turn: Turn, isMark: Bool)] = theirs.map {
            (Turn(side: .them, start: $0.words[0].start, text: text($0.words), speaker: $0.speaker), false)
        }
        all += mine.map { (Turn(side: .me, start: $0[0].start, text: text($0)), false) }
        all += leftOut.map { (Turn(side: .me, start: $0.start, text: dictated), true) }
        // At the same moment, theirs comes first.
        all.sort { ($0.turn.start, $0.turn.side == .me ? 1 : 0) < ($1.turn.start, $1.turn.side == .me ? 1 : 0) }
        var turns: [Turn] = []
        var mayGrow = false
        for (turn, isMark) in all {
            if mayGrow, !isMark, let last = turns.last, last.side == turn.side, last.speaker == turn.speaker {
                turns[turns.count - 1] = joined(last, turn)
            } else {
                turns.append(turn)
            }
            mayGrow = !isMark
        }
        return turns
    }

    /// With the names given to speakers. A guess keeps its question mark.
    public static func file(_ m: Meeting) -> String {
        var lines: [(turn: Turn, name: String, person: UUID?)] = []
        for turn in m.turns {
            let named = turn.speaker.flatMap { m.speakers[$0] }
            let name =
                if turn.side == .me { "Me" }
                else if let named { named.isGuess ? named.name + "?" : named.name }
                else if let speaker = turn.speaker { "Speaker \(speaker)" }
                else { "Them" }
            // Two speakers given the same name are one, unless they are two people who share it.
            if named != nil, let last = lines.last, last.turn.speaker != turn.speaker, last.name == name,
                last.person == named?.person
            {
                lines[lines.count - 1].turn = joined(last.turn, turn)
            } else {
                lines.append((turn, name, named?.person))
            }
        }
        return lines.map { "\(clock($0.turn.start)) \($0.name): \($0.turn.text)" }.joined(separator: "\n\n")
    }

    private static func joined(_ first: Turn, _ then: Turn) -> Turn {
        Turn(side: first.side, start: first.start, text: first.text + " " + then.text, speaker: first.speaker)
    }

    public static func clock(_ seconds: Double) -> String {
        let all = Int(max(0, seconds))
        let (hours, minutes, rest) = (all / 3_600, all / 60 % 60, all % 60)
        let two = { (number: Int) in number < 10 ? "0\(number)" : "\(number)" }
        return hours > 0 ? "\(hours):\(two(minutes)):\(two(rest))" : "\(minutes):\(two(rest))"
    }

    // MARK: Words

    private static func text(_ words: [TimedWord]) -> String { words.map(\.text).joined(separator: " ") }

    /// Words that belong together until a pause this long.
    private static func grouped(_ words: [TimedWord], pause: Double) -> [[TimedWord]] {
        var groups: [[TimedWord]] = []
        for word in words {
            if let last = groups.last?.last, word.start - last.end < pause {
                groups[groups.count - 1].append(word)
            } else {
                groups.append([word])
            }
        }
        return groups
    }

    /// "[missing]" and the like stand for something that isn't a word.
    private static func isMark(_ word: TimedWord) -> Bool { word.text.hasPrefix("[") }

    private static func plain(_ word: TimedWord) -> String {
        isMark(word) ? "" : word.text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    // MARK: Echoes

    /// For each of my words, their word that it repeats: the most matches that keep both orders, each starting
    /// about as late after its twin as an echo does. Their words are in time order, so only a few are near each of mine.
    private static func twins(of me: [TimedWord], in them: [TimedWord]) -> [Int?] {
        let theirs = them.map(plain)
        // The longest run of pairs rising in both: `ends[n]` is the pair ending the best run of length n + 1.
        var pairs: [(mine: Int, theirs: Int, previous: Int?)] = []
        var ends: [Int] = []
        var from = 0
        for (i, word) in me.enumerated() {
            let mine = plain(word)
            while from < them.count, them[from].start < word.start - latest { from += 1 }
            guard !mine.isEmpty else { continue }
            var to = from
            while to < them.count, them[to].start <= word.start - earliest { to += 1 }
            // Latest first, so one word of mine is never used twice in a run.
            for j in (from..<to).reversed() where theirs[j] == mine {
                var (low, high) = (0, ends.count)
                while low < high {
                    let middle = (low + high) / 2
                    if pairs[ends[middle]].theirs < j { low = middle + 1 } else { high = middle }
                }
                pairs.append((i, j, low > 0 ? ends[low - 1] : nil))
                if low == ends.count { ends.append(pairs.count - 1) } else { ends[low] = pairs.count - 1 }
            }
        }
        var twin = [Int?](repeating: nil, count: me.count)
        var next = ends.last
        while let pair = next {
            twin[pairs[pair].mine] = pairs[pair].theirs
            next = pairs[pair].previous
        }
        return twin
    }

    /// The last word of the longest echo that starts at `first`, which has a twin. Nil when there is none.
    private static func endOfEcho(from first: Int, me: [TimedWord], twin: [Int?]) -> Int? {
        var matched = 0
        var theirs = twin[first]!
        var best: Int?
        for i in first..<me.count {
            if i > first, me[i].start - me[i - 1].end >= turnPause { break }
            guard let j = twin[i] else { continue }
            guard j - theirs <= skipped + 1 + unmatched(before: i, from: first, twin: twin) else { break }
            theirs = j
            matched += 1
            let length = i - first + 1
            let isClose = matched == length
                || matched >= matchedAroundADifference && Double(matched) >= matching * Double(length)
            if length >= shortestEcho, isClose { best = i }
        }
        return best
    }

    /// My words without a twin just before `i`.
    private static func unmatched(before i: Int, from first: Int, twin: [Int?]) -> Int {
        var count = 0
        while i - count - 1 > first, twin[i - count - 1] == nil { count += 1 }
        return count
    }
}
