import Contracts
import Foundation

/// Who said which words, who a voice sounds like, and what may be learned from a name.
public enum Speakers {
    private static let paragraphPause = 2.0
    /// Words this close touch; the model's times come in steps of 0.08 s. Measured on made-up conversations.
    private static let touching = 0.25
    private static let clearlyCloser = 0.2
    /// Under this much voice, nobody is recognised and nothing is learned.
    private static let shortestVoice = 10.0
    private static let mostPrints = 5
    /// How far a voice may be from a person's print (1 minus the cosine), and how much farther the next person must
    /// be. Measured on 80 real public voices: with these, no stranger got a name in 6320 pairs, and 77 of 80 people
    /// were recognised again.
    private static let nearEnough: Float = 0.35
    private static let clearlyNearer: Float = 0.15

    // MARK: Words

    /// The words in paragraphs, each with its speaker. Never changes a word. With one speaker there are no names.
    public static func assign(_ words: [TimedWord], to spans: [SpeakerSpan]) -> [Paragraph] {
        let speakers = speakers(of: words, in: spans)
        var paragraphs: [Paragraph] = []
        var text: [String] = []
        for (i, word) in words.enumerated() {
            text.append(word.text)
            let isLast = i == words.count - 1
            if isLast || speakers[i + 1] != speakers[i] || words[i + 1].start - word.end >= paragraphPause {
                let first = words[i - text.count + 1]
                let these = Array(words[(i - text.count + 1)...i])
                paragraphs.append(
                    Paragraph(
                        start: first.start, speaker: speakers[i], text: text.joined(separator: " "),
                        marks: Transcript.marks(these), phrases: Transcript.phrases(these)))
                text = []
            }
        }
        return paragraphs
    }

    /// For each word, the speaker whose spans cover most of it. Nil when nobody's cover any of it, and for every
    /// word when there is only one speaker.
    static func speakers(of words: [TimedWord], in spans: [SpeakerSpan]) -> [Int?] {
        guard Set(spans.map(\.speaker)).count > 1 else { return [Int?](repeating: nil, count: words.count) }
        let spans = spans.sorted { $0.start < $1.start }
        var first = 0  // spans before this one are over
        let covering: [Int?] = words.map { word in
            while first < spans.count, spans[first].end <= word.start { first += 1 }
            var covered: [Int: Double] = [:]
            var i = first
            while i < spans.count, spans[i].start <= word.end {
                let overlap = min(word.end, spans[i].end) - max(word.start, spans[i].start)
                // A word with no length is covered by the span it lies in.
                if overlap > 0 || word.end == word.start && overlap == 0 {
                    covered[spans[i].speaker, default: 0] += overlap
                }
                i += 1
            }
            return covered.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
        }
        return withEdgesFilled(withStraysFilled(covering, words), words)
    }

    /// One or two words that nobody covers, with the same speaker right before and after and no pause, are theirs.
    private static func withStraysFilled(_ speakers: [Int?], _ words: [TimedWord]) -> [Int?] {
        var filled = speakers
        var i = 1
        while i < speakers.count - 1 {
            guard speakers[i] == nil, let before = speakers[i - 1] else {
                i += 1
                continue
            }
            var after = i + 1
            while after < speakers.count, speakers[after] == nil { after += 1 }
            if after - i <= 2, after < speakers.count, speakers[after] == before,
                (i...after).allSatisfy({ words[$0].start - words[$0 - 1].end < paragraphPause })
            {
                for stray in i..<after { filled[stray] = before }
            }
            i = after
        }
        return filled
    }

    /// The model's spans often begin just after a turn's first word, or end just before its last: one or two words
    /// that nobody covers, between two different speakers, go with the speech they touch. Where neither side is
    /// clearly nearer, with the side their sentence is on. A sentence by itself stays without a name.
    private static func withEdgesFilled(_ speakers: [Int?], _ words: [TimedWord]) -> [Int?] {
        var filled = speakers
        var i = 0
        while i < speakers.count {
            guard speakers[i] == nil else {
                i += 1
                continue
            }
            var after = i + 1
            // Where a sentence ends, what follows is placed by itself.
            while after < speakers.count, speakers[after] == nil, !endsSentence(words[after - 1]) { after += 1 }
            defer { i = after }
            var last = after
            while last < speakers.count, speakers[last] == nil { last += 1 }
            var first = i
            while first > 0, speakers[first - 1] == nil { first -= 1 }
            let previous = i > 0 ? speakers[i - 1] : nil
            let next = after < speakers.count ? speakers[after] : nil
            guard last - first <= 2, previous != next else { continue }
            let before = previous == nil ? .infinity : words[i].start - words[i - 1].end
            let behind = next == nil ? .infinity : words[after].start - words[after - 1].end
            let starts = i == 0 || endsSentence(words[i - 1])
            let ends = endsSentence(words[after - 1])
            guard !(starts && ends), min(before, behind) <= touching else { continue }
            let whose: Int? =
                if behind <= touching, before - behind >= clearlyCloser {
                    next
                } else if before <= touching, behind - before >= clearlyCloser {
                    previous
                } else if starts, behind <= touching {
                    next
                } else if ends, before <= touching {
                    previous
                } else {
                    nil
                }
            for stray in i..<after { filled[stray] = whose }
        }
        return filled
    }

    private static func endsSentence(_ word: TimedWord) -> Bool {
        word.text.last.map { ".?!".contains($0) } ?? false
    }

    // MARK: Recognising

    /// The speakers who clearly sound like someone known, as guesses. A person is one speaker at most.
    public static func recognise(_ voices: [Int: VoiceNumbers], among people: [Person]) -> [Int: SpeakerName] {
        recognise(voices, among: people, near: nearEnough, margin: clearlyNearer)
    }

    /// With the two limits given, for measuring them.
    static func recognise(
        _ voices: [Int: VoiceNumbers], among people: [Person], near limit: Float, margin: Float
    ) -> [Int: SpeakerName] {
        var matches: [(speaker: Int, person: Person, distance: Float)] = []
        for (speaker, voice) in voices where voice.seconds >= shortestVoice {
            let near = people.compactMap { person in
                person.prints.map { distance(voice.numbers, $0.numbers) }.min().map { (person, $0) }
            }.sorted { $0.1 < $1.1 }
            guard let best = near.first, best.1 <= limit,
                near.count < 2 || near[1].1 - best.1 >= margin
            else { continue }
            matches.append((speaker, best.0, best.1))
        }
        var found: [Int: SpeakerName] = [:]
        var taken: Set<UUID> = []
        for match in matches.sorted(by: { ($0.distance, $0.speaker) < ($1.distance, $1.speaker) })
        where taken.insert(match.person.id).inserted {
            found[match.speaker] = SpeakerName(name: match.person.name, person: match.person.id, isGuess: true)
        }
        return found
    }

    /// 0 for the same direction, 1 for unrelated, 2 for opposite. Voices that can't be compared are far apart.
    static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 2 }
        var (dot, aa, bb) = (Float(0), Float(0), Float(0))
        for (x, y) in zip(a, b) { (dot, aa, bb) = (dot + x * y, aa + x * x, bb + y * y) }
        let length = (aa * bb).squareRoot()
        return length > 0 ? 1 - dot / length : 2
    }

    // MARK: A name already known

    /// Whether a voice is that of a person already kept under the name being typed.
    public enum VoiceMatch: Equatable, Sendable { case same, another, cantTell }

    /// Farther than this from every print is clearly someone else: no one of 80 real voices was farther from their
    /// own print (the farthest was 0.71). Most strangers are: 19 in 20 were beyond 0.69.
    private static let clearlyAnother: Float = 0.71

    /// `voice` comes from `voice(in:spans:)`, which gives nil under 10 s.
    public static func compare(_ voice: VoiceNumbers?, with person: Person) -> VoiceMatch {
        guard let voice, voice.seconds >= shortestVoice,
            let nearest = person.prints.filter({ $0.numbers.count == voice.numbers.count })
                .map({ distance(voice.numbers, $0.numbers) }).min()
        else { return .cantTell }
        if nearest <= nearEnough { return .same }
        return nearest > clearlyAnother ? .another : .cantTell
    }

    // MARK: Finding again

    /// Which of the speakers found anew each name belongs to, and the names that found no place.
    public static func carry(
        _ names: [Int: SpeakerName], from old: [SpeakerSpan], to new: [SpeakerSpan]
    ) -> (names: [Int: SpeakerName], notPlaced: [SpeakerName]) {
        var claims: [Int: [SpeakerName]] = [:]  // new speaker to the names that fit it
        var lost: [SpeakerName] = []
        for (speaker, name) in names.sorted(by: { $0.key < $1.key }) where !name.isGuess {
            let theirs = old.filter { $0.speaker == speaker }
            let time = theirs.reduce(0) { $0 + $1.end - $1.start }
            var covered: [Int: Double] = [:]
            for span in theirs {
                for other in new {
                    covered[other.speaker, default: 0] += max(0, min(span.end, other.end) - max(span.start, other.start))
                }
            }
            let best = covered.max { ($0.value, $1.key) < ($1.value, $0.key) }
            if let best, best.value > time / 2 {
                claims[best.key, default: []].append(name)
            } else {
                lost.append(name)
            }
        }
        var placed: [Int: SpeakerName] = [:]
        for (speaker, claimed) in claims {
            // One person under two old numbers is one claim; two people for one speaker is no answer.
            if claimed.allSatisfy({ isSamePerson($0, claimed[0]) }) {
                placed[speaker] = claimed[0]
            } else {
                lost += claimed
            }
        }
        var notPlaced: [SpeakerName] = []
        for name in names.sorted(by: { $0.key < $1.key }).map(\.value) where lost.contains(name) {
            // Not lost when the same person was found somewhere, and said only once.
            let isKnown = (Array(placed.values) + notPlaced).contains { isSamePerson($0, name) }
            if !isKnown { notPlaced.append(name) }
        }
        return (placed, notPlaced)
    }

    private static func isSamePerson(_ a: SpeakerName, _ b: SpeakerName) -> Bool {
        a.person == b.person && (a.person != nil || a.name == b.name)
    }

    // MARK: Learning

    /// Only for a name the user gave or confirmed. A print from the same speaker of the same recording is replaced.
    public static func learn(_ print: VoicePrint, for person: Person) -> Person {
        guard print.seconds >= shortestVoice else { return person }
        var person = unlearn(print.source, from: person)
        person.prints = Array((person.prints + [print]).suffix(mostPrints))
        return person
    }

    public static func unlearn(_ source: PrintSource, from person: Person) -> Person {
        var person = person
        person.prints.removeAll { $0.source == source }
        return person
    }

    /// The stretches a speaker's print is made from: theirs, without the lines moved to someone else. Empty when
    /// under 10 s are left.
    public static func spansToLearn(
        speaker: Int, spans: [SpeakerSpan], turnsMovedAway: [Range<Double>]
    ) -> [SpeakerSpan] {
        var left = spans.filter { $0.speaker == speaker }
        for moved in turnsMovedAway {
            left = left.flatMap { span in
                [(span.start, min(span.end, moved.lowerBound)), (max(span.start, moved.upperBound), span.end)]
                    .filter { $0.1 > $0.0 }
                    .map { SpeakerSpan(speaker: speaker, start: $0.0, end: $0.1) }
            }
        }
        return left.reduce(0) { $0 + $1.end - $1.start } >= shortestVoice ? left : []
    }
}
