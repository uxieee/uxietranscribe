import Contracts
import Foundation

/// A line or two on the picture, and when.
public struct Subtitle: Equatable, Sendable {
    public let start, end: Double
    public let side: Side
    public let speaker: Int?
    /// One line, or two with "\n" between.
    public let text: String
}

/// Phrases, the finer times kept inside a turn or a paragraph, and the subtitles made of them.
extension Transcript {
    private static let lineLength = 42
    /// A pause this long ends a phrase, and this long a subtitle.
    private static let breath = 0.5
    private static let silence = 1.0
    private static let longestShown = 7.0
    private static let shortestShown = 1.2
    private static let lettersReadPerSecond = 17.0
    // What the model's times are off by, measured on made-up speech in seven voices: it hears a word a little early,
    // and holds a last word on, often through the pause after a full stop.
    private static let heardEarly = 0.2
    private static let heldOn = 0.3
    private static let perLetter = 0.04

    // MARK: Phrases

    /// A few words each, a line at most, ended where a sentence or the voice stops.
    static func phrases(_ words: [TimedWord]) -> [Phrase] {
        var phrases: [Phrase] = []
        var together: [(word: TimedWord, index: Int)] = []
        var index = 0
        for word in words {
            if let last = together.last?.word,
                word.start - last.end >= breath || endsSentence(last.text) || isMark(last) || isMark(word)
            {
                phrases += cut(together)
                together = []
            }
            together.append((word, index))
            index += word.text.components(separatedBy: " ").count
        }
        return phrases + cut(together)
    }

    /// Words that belong together, in as few lines as they take, each about as long as the others, and rather cut
    /// after a comma. A word longer than a line has one to itself.
    private static func cut(_ words: [(word: TimedWord, index: Int)]) -> [Phrase] {
        // For the words from `i` on: what they cost at least, and where their first line ends.
        var best = [(cost: Int, end: Int)](repeating: (0, words.count), count: words.count + 1)
        for i in words.indices.reversed() {
            var length = -1
            best[i].cost = .max
            for j in i..<words.count {
                let text = words[j].word.text
                length += 1 + text.count
                guard length <= lineLength || j == i else { break }
                let short = max(0, lineLength - length)
                let cost = 10_000 + short * short - (endsClause(text) ? 200 : 0) + best[j + 1].cost
                if cost < best[i].cost { best[i] = (cost, j + 1) }
            }
        }
        var phrases: [Phrase] = []
        var i = 0
        while i < words.count {
            let end = best[i].end
            let last = words[end - 1].word
            let letters = last.text.count { $0.isLetter || $0.isNumber }
            let until = min(last.end, last.start + heldOn + perLetter * Double(letters))
            phrases.append(
                Phrase(word: words[i].index, start: min(words[i].word.start + heardEarly, until), end: until))
            i = end
        }
        return phrases
    }

    private static func endsClause(_ word: String) -> Bool { word.last.map { ",;:".contains($0) } ?? false }

    // MARK: Subtitles

    /// Whether the text has the finer times subtitles need. One written before they were kept has none to show.
    public static func hasSubtitles(_ meeting: Meeting) -> Bool {
        !meeting.turns.isEmpty && meeting.turns.allSatisfy { $0.phrases != nil }
    }

    public static func hasSubtitles(_ file: FileText) -> Bool {
        !file.paragraphs.isEmpty && file.paragraphs.allSatisfy { $0.phrases != nil }
    }

    /// In the order they start. Those of two people overlap where both talk.
    public static func subtitles(_ meeting: Meeting) -> [Subtitle] {
        readable(
            spoken(meeting.turns.map { ($0.side, $0.speaker, $0.text, $0.phrases) }), names: meeting.speakers)
    }

    public static func subtitles(_ file: FileText) -> [Subtitle] {
        readable(spoken(file.paragraphs.map { (.them, $0.speaker, $0.text, $0.phrases) }), names: file.speakers)
    }

    /// The subtitles, each up for as long as it is heard. A turn's or a paragraph's phrases share one while they fit
    /// two lines, and past the end of a sentence only when that sentence is too short to be read by itself.
    static func spoken(_ parts: [(side: Side, speaker: Int?, text: String, phrases: [Phrase]?)]) -> [Subtitle] {
        var all: [Subtitle] = []
        for part in parts {
            let words = part.text.components(separatedBy: " ")
            let phrases = (part.phrases ?? []).filter { $0.word < words.count }
            var current: (start: Double, end: Double, text: String)?
            func show() {
                guard let shown = current else { return }
                all.append(
                    Subtitle(
                        start: shown.start, end: shown.end, side: part.side, speaker: part.speaker,
                        text: laidOut(shown.text) ?? shown.text))
                current = nil
            }
            for (i, phrase) in phrases.enumerated() {
                let end = i + 1 < phrases.count ? phrases[i + 1].word : words.count
                guard phrase.word < end else { continue }
                let text = words[phrase.word..<end].joined(separator: " ")
                // "[missing]" and the like are in the text, not in the sound.
                if text.hasPrefix("[") {
                    show()
                } else if let shown = current, phrase.start - shown.end < silence,
                    phrase.end - shown.start <= longestShown,
                    !(endsSentence(shown.text) && phrase.start - shown.start >= timeToRead(shown.text)),
                    laidOut(shown.text + " " + text) != nil
                {
                    current = (shown.start, phrase.end, shown.text + " " + text)
                } else {
                    show()
                    current = (phrase.start, phrase.end, text)
                }
            }
            show()
        }
        return all.sorted { $0.start < $1.start }
    }

    /// The text as it fits: one line, or two of about the same length, rather cut after a sentence or a comma. Nil
    /// when it takes more.
    private static func laidOut(_ text: String) -> String? {
        guard text.count > lineLength else { return text }
        let words = text.components(separatedBy: " ")
        var best: (cost: Int, text: String)?
        for count in 1..<words.count {
            let first = words[..<count].joined(separator: " "), second = words[count...].joined(separator: " ")
            guard first.count <= lineLength, second.count <= lineLength else { continue }
            let uneven = first.count - second.count
            let cost = uneven * uneven - (endsSentence(first) ? 400 : endsClause(first) ? 200 : 0)
            if cost < best?.cost ?? .max { best = (cost, first + "\n" + second) }
        }
        return best?.text
    }

    private static func timeToRead(_ text: String) -> Double {
        max(shortestShown, Double(text.count) / lettersReadPerSecond)
    }

    /// Who a subtitle is of. Two voices the user gave one name are one person.
    private struct Speaking: Hashable {
        let side: Side
        let number: Int?
        let name: String?
        let person: UUID?
    }

    /// Each stays up long enough to be read, but never into the next one of the same person.
    private static func readable(_ spoken: [Subtitle], names: [Int: SpeakerName]) -> [Subtitle] {
        var next: [Speaking: Double] = [:]
        return spoken.reversed().map { heard in
            let named = heard.speaker.flatMap { names[$0] }
            let who = Speaking(
                side: heard.side, number: named == nil ? heard.speaker : nil, name: named?.name,
                person: named?.person)
            var end = max(heard.end, heard.start + timeToRead(heard.text))
            if let following = next[who], following > heard.start { end = min(end, following) }
            next[who] = heard.start
            return Subtitle(
                start: heard.start, end: end, side: heard.side, speaker: heard.speaker, text: heard.text)
        }.reversed()
    }
}
