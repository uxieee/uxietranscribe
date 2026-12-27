import Contracts
import Foundation
import Testing

@testable import Speech

/// Words said one after another from `start`, each 0.25 s long with 0.05 s between them.
private func said(_ text: String, at start: Double) -> [TimedWord] {
    text.split(separator: " ").enumerated().map {
        TimedWord(text: String($1), start: start + Double($0) * 0.3, end: start + Double($0) * 0.3 + 0.25)
    }
}

/// The words each phrase stands for.
private func lines(_ text: String, _ phrases: [Phrase]?) -> [String] {
    let words = text.components(separatedBy: " ")
    let phrases = phrases ?? []
    return phrases.indices.map {
        let end = $0 + 1 < phrases.count ? phrases[$0 + 1].word : words.count
        return words[phrases[$0].word..<end].joined(separator: " ")
    }
}

private func meeting(_ turns: [Turn]) -> Meeting {
    Meeting(
        id: UUID(), name: "Made up", startedAt: Date(timeIntervalSince1970: 0), seconds: 100, hasVideo: false,
        missing: [], stopReason: nil, state: .done, turns: turns, peaksMe: [], peaksThem: [], leftOut: [],
        triedByItself: false)
}

private func meeting(me: [TimedWord] = [], them: [TimedWord] = []) -> Meeting {
    meeting(Transcript.turns(me: me, them: them, leftOut: []))
}

private func file(_ paragraphs: [Paragraph]) -> FileText {
    FileText(
        id: UUID(), url: URL(filePath: "/made-up.wav"), addedAt: Date(timeIntervalSince1970: 0), state: .done,
        text: paragraphs.map(\.text).joined(separator: "\n\n"), paragraphs: paragraphs)
}

/// Sixty words with no full stop, comma or pause.
private let endless = (0..<60).map { "word\($0)" }.joined(separator: " ")

struct PhraseTests {
    @Test func aSentenceAndAPauseEndAPhrase() {
        let words = said("One two three.", at: 1) + said("Four five", at: 1.9) + said("six seven", at: 3.2)
        let phrases = Transcript.phrases(words)
        #expect(lines(words.map(\.text).joined(separator: " "), phrases) == ["One two three.", "Four five", "six seven"])
        #expect(phrases.map(\.word) == [0, 3, 5])
        #expect(phrases.map(\.start) == [1 + 0.2, 1.9 + 0.2, 3.2 + 0.2])
        #expect(phrases.map(\.end) == [words[2].end, words[4].end, words[6].end])
    }

    /// The model hears a word a little early, and holds a last word on: often through the pause after a full stop.
    /// Measured on made-up speech in seven voices.
    @Test func theModelsTimesAreCorrected() {
        let stretched = [TimedWord(text: "there.", start: 1, end: 4)]
        #expect(Transcript.phrases(stretched) == [Phrase(word: 0, start: 1 + 0.2, end: 1 + 0.3 + 0.04 * 5)])
        // A word the model gives hardly any time still starts no later than it ends.
        let short = [TimedWord(text: "a", start: 1, end: 1.08)]
        #expect(Transcript.phrases(short) == [Phrase(word: 0, start: 1.08, end: 1.08)])
    }

    @Test func aLongSentenceIsCutIntoEvenPieces() {
        let text = "we should move the launch to next week because the tests are still far too slow to trust"
        let cut = lines(text, Transcript.phrases(said(text, at: 0)))
        #expect(cut.count == 3)
        #expect(cut.allSatisfy { $0.count <= 42 })
        #expect(cut.allSatisfy { $0.count >= 20 }, "no word left alone: \(cut)")
        #expect(cut.joined(separator: " ") == text)
    }

    @Test func aCommaIsAGoodPlaceToCut() {
        let text = "when the numbers come in on Friday, we will look at them together and decide"
        #expect(lines(text, Transcript.phrases(said(text, at: 0))).first == "when the numbers come in on Friday,")
    }

    @Test func aWordLongerThanALineStandsAlone() {
        let long = String(repeating: "a", count: 60)
        let text = "it is \(long) indeed"
        #expect(lines(text, Transcript.phrases(said(text, at: 0))) == ["it is", long, "indeed"])
    }

    @Test func aMarkIsAPhraseOfItsOwn() {
        let words = said("before it", at: 0) + [TimedWord(text: "[missing]", start: 0.6, end: 9)] + said("after", at: 9)
        #expect(Transcript.phrases(words).map(\.word) == [0, 2, 3])
        #expect(Transcript.phrases([]) == [])
    }

    @Test func paragraphsOfAFileCarryPhrases() {
        let words = said("One two three.", at: 0) + said("Four five six.", at: 5)
        let parts = Transcript.timedParagraphs(words)
        #expect(parts.map { lines($0.text, $0.phrases) } == [["One two three."], ["Four five six."]])
        #expect(parts.map { $0.phrases?.map(\.start) } == [[0.2], [5 + 0.2]])
    }

    @Test func paragraphsWithSpeakersCarryPhrases() {
        let words = said("One two three.", at: 0) + said("Four five. Six.", at: 2)
        let spans = [SpeakerSpan(speaker: 1, start: 0, end: 1), SpeakerSpan(speaker: 2, start: 2, end: 3)]
        let parts = Speakers.assign(words, to: spans)
        #expect(parts.map(\.speaker) == [1, 2])
        #expect(parts.map { lines($0.text, $0.phrases) } == [["One two three."], ["Four five.", "Six."]])
    }

    /// Turns that are joined count their words on from the first one's.
    @Test func turnsCarryPhrasesAndTheDictationMarkHasNone() {
        let them = said("One two three.", at: 0) + said("Four five.", at: 2.5)
        let turns = Transcript.turns(
            me: said("Yes I agree.", at: 10), them: them, leftOut: [LeftOut(start: 20, end: 25)])
        #expect(turns.map(\.side) == [.them, .me, .me])
        #expect(lines(turns[0].text, turns[0].phrases) == ["One two three.", "Four five."])
        #expect(turns[0].phrases?.map(\.start) == [0.2, 2.5 + 0.2])
        #expect(lines(turns[1].text, turns[1].phrases) == ["Yes I agree."])
        #expect(turns[2].phrases == [])
    }

    /// Only the one key is added, and what was written without it opens as it is.
    @Test func phrasesAreOneMoreKeyAndOldTextOpensWithoutThem() throws {
        let turn = Turn(side: .me, start: 1, text: "One two.", phrases: [Phrase(word: 0, start: 1, end: 1.5)])
        var before = turn
        before.phrases = nil
        func keys(_ turn: Turn) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(turn)) as? [String: Any])
        }
        var now = try keys(turn)
        #expect(now.removeValue(forKey: "phrases") != nil)
        #expect(NSDictionary(dictionary: now) == NSDictionary(dictionary: try keys(before)))
        #expect(try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(before)) == before)
        let paragraph = Paragraph(start: 1, speaker: nil, text: "One two.")
        let data = try JSONEncoder().encode(paragraph)
        #expect(!String(decoding: data, as: UTF8.self).contains("phrases"))
        #expect(try JSONDecoder().decode(Paragraph.self, from: data).phrases == nil)
    }
}

struct SubtitleTests {
    /// Two short sentences that can't be read one after another.
    @Test func shortSentencesShareALine() {
        let subtitles = Transcript.subtitles(meeting(them: said("The price page. People ask about it first.", at: 4)))
        #expect(subtitles.map(\.text) == ["The price page. People ask about it first."])
        #expect(subtitles.first?.start == 4 + 0.2)
        #expect(subtitles.first?.side == .them)
    }

    @Test func aSentenceThatCanBeReadStandsAlone() {
        let words = said("We will look at the numbers on Friday.", at: 0) + said("Then we decide.", at: 2.6)
        #expect(Transcript.subtitles(meeting(them: words)).map(\.text) == [
            "We will look at the numbers on Friday.", "Then we decide.",
        ])
    }

    @Test func twoLinesAtMostAndNothingLost() {
        let subtitles = Transcript.subtitles(meeting(them: said(endless, at: 0)))
        #expect(subtitles.count > 2)
        for subtitle in subtitles {
            let shown = subtitle.text.components(separatedBy: "\n")
            #expect(shown.count <= 2)
            #expect(shown.allSatisfy { $0.count <= 42 }, "\(shown)")
            #expect(subtitle.end - subtitle.start <= 7.001)
        }
        #expect(subtitles.map(\.text).joined(separator: " ").replacingOccurrences(of: "\n", with: " ") == endless)
        #expect(zip(subtitles, subtitles.dropFirst()).allSatisfy { $0.end <= $1.start })
    }

    /// Said slowly, two full lines are heard for longer than a subtitle may stand: each line stands alone.
    @Test func twoLinesShareOneOnlyWhileTheyAreHeardFor7SecondsAtMost() {
        let words = endless.split(separator: " ").enumerated().map {
            TimedWord(text: String($1), start: Double($0) * 0.7, end: Double($0) * 0.7 + 0.4)
        }
        let subtitles = Transcript.subtitles(meeting(them: words))
        #expect(subtitles.allSatisfy { $0.end - $0.start <= 7.001 }, "\(subtitles.map { $0.end - $0.start })")
        #expect(subtitles.allSatisfy { !$0.text.contains("\n") })
        #expect(subtitles.map(\.text).joined(separator: " ") == endless)
    }

    @Test func aPauseStartsANewSubtitle() {
        let words = said("and then", at: 0) + said("we go home", at: 3)
        #expect(Transcript.subtitles(meeting(them: words)).map(\.text) == ["and then", "we go home"])
    }

    @Test func aShortOneStandsLongEnoughToBeRead() throws {
        let alone = try #require(Transcript.subtitles(meeting(them: said("Yes.", at: 10))).first)
        #expect(alone.end == alone.start + 1.2)
        let long = "Antidisestablishmentarianism, unquestionably."
        let read = try #require(Transcript.subtitles(meeting(them: said(long, at: 0))).first)
        #expect(abs(read.end - read.start - Double(long.count) / 17) < 0.001)
    }

    /// But never into the next one of the same voice.
    @Test func theSameVoiceNeverShowsTwo() {
        let words = said("Yes.", at: 0) + said("No.", at: 1.1)
        let turns = [
            Turn(side: .them, start: 0, text: "Yes.", phrases: Transcript.phrases([words[0]])),
            Turn(side: .them, start: 1.1, text: "No.", phrases: Transcript.phrases([words[1]])),
        ]
        #expect(Transcript.subtitles(meeting(turns)).map(\.end) == [1.1 + 0.2, 1.1 + 0.2 + 1.2])
    }

    @Test func twoPeopleAtOnceAreTwoSubtitles() throws {
        let me = said("Then the price goes in the main menu.", at: 0.3)
        let them = said("I would keep it where it is today.", at: 0)
        let subtitles = Transcript.subtitles(meeting(me: me, them: them))
        #expect(subtitles.map(\.side) == [.them, .me])
        try #require(subtitles.count == 2)
        #expect(subtitles[0].end > subtitles[1].start)
    }

    @Test func threePeopleAtOnceAreThreeSubtitles() {
        let turns = [("I would keep it.", Side.them, 1), ("No, move it.", Side.them, 2), ("Wait a moment.", Side.me, nil)]
            .enumerated().map { n, turn in
                let words = said(turn.0, at: Double(n) * 0.2)
                return Turn(
                    side: turn.1, start: words[0].start, text: turn.0, speaker: turn.2,
                    phrases: Transcript.phrases(words))
            }
        let subtitles = Transcript.subtitles(meeting(turns))
        #expect(subtitles.map(\.speaker) == [1, 2, nil])
        #expect(subtitles.allSatisfy { $0.start < 0.7 && $0.end > 1 })
    }

    /// Two voices the user gave one name are one person, whose subtitle never runs into their next.
    @Test func twoVoicesWithOneNameAreOnePerson() {
        let turns = [("Yes.", 1, 0.0), ("No.", 2, 0.6)].map {
            Turn(
                side: .them, start: $0.2, text: $0.0, speaker: $0.1,
                phrases: Transcript.phrases(said($0.0, at: $0.2)))
        }
        var named = meeting(turns)
        #expect(Transcript.subtitles(named).map(\.end) == [0.2 + 1.2, 0.6 + 0.2 + 1.2])
        let maya = SpeakerName(name: "Maya", person: nil, isGuess: false)
        named.speakers = [1: maya, 2: maya]
        #expect(Transcript.subtitles(named).map(\.end) == [0.6 + 0.2, 0.6 + 0.2 + 1.2])
    }

    @Test func aWordLongerThanALineIsShownWhole() {
        let long = String(repeating: "a", count: 100)
        let subtitles = Transcript.subtitles(meeting(them: said("it is \(long) indeed", at: 0)))
        #expect(subtitles.map(\.text).joined(separator: " ").split(whereSeparator: \.isWhitespace).map(String.init)
            == ["it", "is", long, "indeed"])
        #expect(subtitles.allSatisfy { $0.text.components(separatedBy: "\n").count <= 2 })
    }

    /// One talks on while the other says something: what comes of the longer turn starts after the shorter one.
    @Test func subtitlesComeInTheOrderTheyStart() {
        let subtitles = Transcript.subtitles(meeting(me: said("Yes I agree.", at: 1), them: said(endless, at: 0)))
        #expect(subtitles.prefix(2).map(\.side) == [.them, .me])
        #expect(subtitles.map(\.start) == subtitles.map(\.start).sorted())
    }

    @Test func aFilesSubtitlesComeFromItsParagraphs() {
        let words = said("One two three.", at: 0) + said("Four five six.", at: 5)
        let spans = [SpeakerSpan(speaker: 1, start: 0, end: 1), SpeakerSpan(speaker: 2, start: 5, end: 6)]
        var paragraphs = Speakers.assign(words, to: spans)
        #expect(Transcript.subtitles(file(paragraphs)).map(\.speaker) == [1, 2])
        // A line moved to another speaker on the page.
        paragraphs[1].speaker = 1
        #expect(Transcript.subtitles(file(paragraphs)).map(\.speaker) == [1, 1])
        #expect(Transcript.subtitles(file(Transcript.timedParagraphs(words))).map(\.speaker) == [nil, nil])
    }

    @Test func marksAreNeverShown() {
        let words = said("before it", at: 0) + [TimedWord(text: "[missing]", start: 0.6, end: 9)] + said("after", at: 9)
        #expect(Transcript.subtitles(meeting(them: words)).map(\.text) == ["before it", "after"])
        let dictated = Transcript.turns(me: [], them: [], leftOut: [LeftOut(start: 1, end: 2)])
        #expect(Transcript.subtitles(meeting(dictated)).isEmpty)
    }

    @Test func textFromBeforeHasNone() {
        let old = meeting([Turn(side: .me, start: 0, text: "Hello there.")])
        #expect(!Transcript.hasSubtitles(old))
        #expect(Transcript.subtitles(old).isEmpty)
        #expect(!Transcript.hasSubtitles(meeting([])))
        #expect(!Transcript.hasSubtitles(file([Paragraph(start: 0, speaker: nil, text: "Hello there.")])))
        #expect(!Transcript.hasSubtitles(file([])))
        #expect(Transcript.hasSubtitles(meeting(them: said("Hello there.", at: 0))))
        #expect(Transcript.hasSubtitles(file(Transcript.timedParagraphs(said("Hello there.", at: 0)))))
    }

    @Test func oneTurnOrParagraphWithFinerTimesIsNotEnough() {
        let phrases = [Phrase(word: 0, start: 2, end: 3)]
        let turns = [
            Turn(side: .me, start: 0, text: "Hello there."),
            Turn(side: .them, start: 2, text: "Good morning.", phrases: phrases),
        ]
        #expect(!Transcript.hasSubtitles(meeting(turns)))
        let paragraphs = [
            Paragraph(start: 0, speaker: nil, text: "Hello there."),
            Paragraph(start: 2, speaker: nil, text: "Good morning.", phrases: phrases),
        ]
        #expect(!Transcript.hasSubtitles(file(paragraphs)))
    }

    /// Phrases that don't fit their text are passed over. In a process of its own: a crash is then this test's
    /// failure, not the end of the whole run.
    @Test func phrasesThatDontFitTheTextAreSkipped() async {
        await #expect(processExitsWith: .success) {
            let turn = Turn(
                side: .them, start: 0, text: "one two",
                phrases: [Phrase(word: 0, start: 0, end: 1), Phrase(word: 7, start: 1, end: 2)])
            #expect(Transcript.subtitles(meeting([turn])).map(\.text) == ["one two"])
        }
    }
}
