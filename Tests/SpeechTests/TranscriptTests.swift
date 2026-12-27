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

/// Without the finer times, which have their own tests (SubtitleTests): the rest is as it was before them.
extension [Turn] {
    var withoutPhrases: [Turn] {
        map {
            var turn = $0
            turn.phrases = nil
            return turn
        }
    }
}

extension [Paragraph] {
    var withoutPhrases: [Paragraph] {
        map {
            var paragraph = $0
            paragraph.phrases = nil
            return paragraph
        }
    }
}

private func texts(_ words: [TimedWord]) -> String { words.map(\.text).joined(separator: " ") }

/// What is left of "Me" in a meeting on speakers: echoes in three other places, so echoes are looked for at all.
private func onSpeakers(_ me: [TimedWord], _ them: [TimedWord]) -> [TimedWord] {
    let elsewhere = [100.0, 200, 300].flatMap { said("this part of the call is heard by both of us", at: $0) }
    return Transcript.withoutEchoes(me: me + elsewhere, them: them + elsewhere)
}

struct TranscriptTests {
    let long = "we should move the launch to next week because the tests are slow"

    @Test func aPauseOf2SecondsStartsAParagraph() {
        let words = [
            TimedWord(text: "One.", start: 0, end: 1), TimedWord(text: "Two.", start: 2.9, end: 3),
            TimedWord(text: "Three.", start: 5, end: 6),
        ]
        #expect(Transcript.paragraphs(words) == "One. Two.\n\nThree.")
        #expect(Transcript.paragraphs([]) == "")
    }

    @Test func timedParagraphsBreakWhereTheTextDoes() {
        let words = [
            TimedWord(text: "One.", start: 0.4, end: 1), TimedWord(text: "Two.", start: 2.9, end: 3),
            TimedWord(text: "Three.", start: 5, end: 6),
        ]
        let parts = Transcript.timedParagraphs(words)
        #expect(parts.withoutPhrases == [
            Paragraph(start: 0.4, speaker: nil, text: "One. Two."), Paragraph(start: 5, speaker: nil, text: "Three."),
        ])
        #expect(parts.map(\.text).joined(separator: "\n\n") == Transcript.paragraphs(words))
        #expect(Transcript.timedParagraphs([]) == [])
    }

    /// One word a second with no pause, and a sentence ending at the 10th, the 35th and the 101st.
    private var lecture: [TimedWord] {
        (0..<130).map {
            let text = [9: "w9.", 34: "w34.\"", 100: "w100?"][$0] ?? "w\($0)"
            return TimedWord(text: text, start: Double($0), end: Double($0) + 0.5)
        }
    }

    /// The first end of a sentence once 30 s have passed, and after 60 s without one, between two words.
    private let lectureMarks = [TimeMark(word: 35, time: 35), TimeMark(word: 95, time: 95)]

    @Test func someoneWhoTalksForLongGetsMoreThanOneTime() throws {
        let paragraph = try #require(Transcript.timedParagraphs(lecture).first)
        #expect(paragraph.marks == lectureMarks)
        let lines = Transcript.lines(paragraph)
        #expect(lines.map(\.start) == [0, 35, 95])
        #expect(lines.map(\.text).joined(separator: " ") == paragraph.text)
        #expect(lines.first?.text.hasSuffix("w34.\"") == true)
        #expect(Transcript.paragraphs(lecture) == paragraph.text)

        let turns = Transcript.turns(me: [], them: lecture, leftOut: [])
        #expect(turns.map(\.marks) == [lectureMarks])
        #expect(Transcript.lines(turns[0]).map(\.start) == [0, 35, 95])
        #expect(Speakers.assign(lecture, to: []).map(\.marks) == [lectureMarks])
        // A short turn has its start and nothing else.
        #expect(Transcript.turns(me: said("yes I can.", at: 3), them: [], leftOut: []).map(\.marks) == [nil])
        #expect(Transcript.lines(Turn(side: .me, start: 3, text: "Yes.")) == [.init(start: 3, text: "Yes.")])
    }

    /// A mark that points outside the text is passed over.
    @Test func aMarkOutsideTheTextIsIgnored() {
        let turn = Turn(side: .me, start: 1, text: "a b", marks: [TimeMark(word: 0, time: 2), TimeMark(word: 9, time: 3)])
        #expect(Transcript.lines(turn) == [.init(start: 1, text: "a b")])
    }

    private func meeting(_ turns: [Turn], _ speakers: [Int: SpeakerName]) -> Meeting {
        Meeting(
            id: UUID(), name: "Call", startedAt: .now, seconds: 4_000, hasVideo: false, missing: [], stopReason: .user,
            state: .done, turns: turns, peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false,
            speakers: speakers)
    }

    @Test func aMeetingsTextWithAndWithoutTimes() {
        let call = meeting(
            [
                Turn(side: .them, start: 7.6, text: "Hello. Again.", speaker: 1, marks: [TimeMark(word: 1, time: 41)]),
                Turn(side: .me, start: 3_723, text: "Hi."),
            ], [1: SpeakerName(name: "Anna", person: nil, isGuess: false)])
        // The name isn't said again on a later line of the same turn.
        #expect(Transcript.file(call) == "0:07 Anna: Hello.\n0:41 Again.\n\n1:02:03 Me: Hi.")
        #expect(Transcript.file(call, times: true) == Transcript.file(call))
        #expect(Transcript.file(call, times: false) == "Anna: Hello. Again.\n\nMe: Hi.")
    }

    /// Two voices under one name are written as one turn, and a time that far on isn't lost with the second.
    @Test func turnsMergedUnderOneNameKeepALaterTime() {
        let anna = SpeakerName(name: "Anna", person: nil, isGuess: false)
        let call = meeting(
            [
                Turn(side: .them, start: 0, text: "So", speaker: 1),
                Turn(side: .them, start: 40, text: "then we go. Now", speaker: 2, marks: [TimeMark(word: 3, time: 75)]),
            ], [1: anna, 2: anna])
        #expect(Transcript.file(call) == "0:00 Anna: So\n0:40 then we go.\n1:15 Now")
        #expect(Transcript.file(call, times: false) == "Anna: So then we go. Now")
    }

    private func made(_ paragraphs: [Paragraph], _ speakers: [Int: SpeakerName] = [:], text: String) -> FileText {
        FileText(
            id: UUID(), url: URL(filePath: "/a.m4a"), addedAt: .now, state: .done, text: text, speakers: speakers,
            paragraphs: paragraphs)
    }

    @Test func aFilesTextWithAndWithoutTimes() {
        let file = made(
            [
                Paragraph(start: 7, speaker: nil, text: "One. Two.", marks: [TimeMark(word: 1, time: 40)]),
                Paragraph(start: 3_723, speaker: nil, text: "Three."),
            ], text: "One. Two.\n\nThree.")
        #expect(Transcript.hasTimes(file))
        #expect(Transcript.file(file, times: true) == "0:07 One.\n0:40 Two.\n\n1:02:03 Three.")
        #expect(Transcript.file(file, times: false) == file.text)
    }

    /// As on the page: a name before each paragraph that has a speaker.
    @Test func aFilesTextWithSpeakers() {
        let file = made(
            [
                Paragraph(start: 7, speaker: 1, text: "Hello. There.", marks: [TimeMark(word: 1, time: 38)]),
                Paragraph(start: 49, speaker: 2, text: "Yes."), Paragraph(start: 52, speaker: nil, text: "Well."),
            ], [1: SpeakerName(name: "Anna", person: nil, isGuess: true)], text: "Hello. There. Yes. Well.")
        #expect(Transcript.file(file, times: true) == "0:07 Anna?: Hello.\n0:38 There.\n\n0:49 Speaker 2: Yes.\n\n0:52 Well.")
        #expect(Transcript.file(file, times: false) == "Anna?: Hello. There.\n\nSpeaker 2: Yes.\n\nWell.")
    }

    /// A file written before times were kept: with speakers it has paragraphs, but it is copied as it was.
    @Test func onlyAFileWhoseTimesWereKeptHasThem() {
        for paragraphs in [[], [Paragraph(start: 7, speaker: 1, text: "Hello.", marks: nil)]] {
            let file = made(paragraphs, text: "Hello. As it was.")
            #expect(!Transcript.hasTimes(file))
            #expect(Transcript.file(file, times: true) == file.text)
            #expect(Transcript.file(file, times: false) == file.text)
        }
    }

    /// What an earlier version wrote still reads, and a turn without marks is written as it wrote it.
    @Test func theTypesReadAndWriteAsBeforeWithoutMarks() throws {
        let turn = try JSONDecoder().decode(Turn.self, from: Data(#"{"side":"me","start":1,"text":"x"}"#.utf8))
        #expect(turn.marks == nil)
        #expect(try !String(decoding: JSONEncoder().encode(turn), as: UTF8.self).contains("marks"))
        let paragraph = try JSONDecoder().decode(Paragraph.self, from: Data(#"{"start":1,"text":"x"}"#.utf8))
        #expect(paragraph.marks == nil)
        let marked = Paragraph(start: 1, speaker: nil, text: "a b", marks: [TimeMark(word: 1, time: 40)])
        #expect(try JSONDecoder().decode(Paragraph.self, from: JSONEncoder().encode(marked)) == marked)
    }

    @Test func turnsAlternateByTime() {
        let turns = Transcript.turns(
            me: said("yes I can", at: 3) + said("see you then", at: 9),
            them: said("can you come on Monday", at: 0) + said("great", at: 6), leftOut: [])
        #expect(turns.withoutPhrases == [
            Turn(side: .them, start: 0, text: "can you come on Monday"), Turn(side: .me, start: 3, text: "yes I can"),
            Turn(side: .them, start: 6, text: "great"), Turn(side: .me, start: 9, text: "see you then"),
        ])
    }

    /// A pause of 1 s splits a side's words, so the other side can come in between. Alone, they stay one turn.
    @Test func neighboursFromOneSideAreOneTurn() {
        let turns = Transcript.turns(me: said("first", at: 0) + said("second", at: 5), them: [], leftOut: [])
        #expect(turns.withoutPhrases == [Turn(side: .me, start: 0, text: "first second")])
    }

    @Test func bothTalkingAtOnceKeepsEveryWord() {
        let me = said("I think that the price is far too high", at: 0.1)
        let them = said("so as you can see on this slide here", at: 0)
        #expect(onSpeakers(me, them) == me)
        let turns = Transcript.turns(me: me, them: them, leftOut: [])
        #expect(turns.map(\.side) == [.them, .me])
        #expect(turns[1].text == texts(me))
    }

    @Test func anEchoOfALongSentenceGoes() {
        let echo = said("We should move, the launch to next week because the tests are slow.", at: 0.2)
        #expect(onSpeakers(echo, said(long, at: 0)) == [])
    }

    @Test func okaySaidByBothStays() {
        for answer in ["okay", "yes that works", "yes yes yes"] {
            let me = said(answer, at: 0.3)
            #expect(onSpeakers(me, said(answer, at: 0)) == me, "\(answer)")
        }
    }

    @Test func repeatingThemLaterStays() {
        let me = said("move the launch to next week", at: 3)
        #expect(onSpeakers(me, said("move the launch to next week", at: 0)) == me)
    }

    @Test func myOwnRepeatStays() {
        // The echo goes. The same words said on purpose 2 s after them stay.
        let repeated = said(long, at: 6)
        let me = said(long, at: 0.2) + repeated
        #expect(onSpeakers(me, said(long, at: 0)) == repeated)
    }

    @Test func myWordsAroundAnEchoStay() {
        let before = said("hang on", at: 0)
        let after = said("I disagree", at: 4.6)
        let echo = said(long, at: 0.7)
        #expect(onSpeakers(before + echo + after, said(long, at: 0.5)) == before + after)
    }

    /// My word in the middle of an echo has nothing of theirs in its place.
    @Test func aWordOfMineInsideAnEchoStays() {
        var me = said("we should move the launch", at: 0.2)
        me.append(TimedWord(text: "no", start: 1.72, end: 1.74))
        me += said("to next week", at: 1.75)
        let left = onSpeakers(me, said("we should move the launch to next week", at: 0))
        #expect(texts(left) == "no")
    }

    @Test func garbledEchoesMostlyGo() {
        var me = said("we should move the lunch to next week because the pests are", at: 0.2)
        let them = said("we should move the launch to next week because the tests are", at: 0)
        #expect(onSpeakers(me, them) == [])
        // Also with a word lost on the way.
        me.remove(at: 7)
        #expect(onSpeakers(me, them) == [])
    }

    @Test func halfMatchingWordsStay() {
        let me = said("we could move the party to next month if you like", at: 0.1)
        #expect(onSpeakers(me, said("we should move the launch to next week", at: 0)) == me)
    }

    /// Four words that match and one that doesn't may be my own sentence.
    @Test func aShortSentenceWithMyOwnWordStays() {
        let me = said("move the party to next", at: 0.1)
        #expect(onSpeakers(me, said("move the launch to next", at: 0)) == me)
        // Four that all match are an echo, three are not enough.
        #expect(onSpeakers(said("move the launch to", at: 0.1), said("move the launch to", at: 0)) == [])
        let three = said("move the launch", at: 0.1)
        #expect(onSpeakers(three, said("move the launch", at: 0)) == three)
    }

    @Test func aMissingPartIsKeptAsAWord() {
        let me = [TimedWord(text: "[missing]", start: 0, end: 60)]
        let them = [TimedWord(text: "[missing]", start: 0, end: 60)]
        #expect(onSpeakers(me, them) == me)
        #expect(Transcript.turns(me: me, them: [], leftOut: []).withoutPhrases == [Turn(side: .me, start: 0, text: "[missing]")])
    }

    /// Said back as soon as they finished: mine, not an echo.
    @Test func aQuickRepeatStays() {
        for (theirs, mine) in [
            ("so we need all of it by Friday at noon", "by Friday at noon"),
            ("the number is five five two nine one three", "five five two nine one three"),
        ] {
            let them = said(theirs, at: 0)
            for gap in [0.05, 0.4] {
                let me = said(mine, at: them.last!.end + gap)
                #expect(onSpeakers(me, them) == me, "\(mine) after \(gap) s")
            }
        }
    }

    /// The speakers may be half a second late, but an echo is never ahead of what it repeats.
    @Test func anEchoIsALittleLateNeverEarly() {
        let them = said(long, at: 1)
        for delay in [-0.15, 0, 0.55, 0.69] {
            #expect(onSpeakers(said(long, at: 1 + delay), them) == [], "\(delay) s")
        }
        for delay in [-0.5, -0.25, 0.75, 1.2] {
            let me = said(long, at: 1 + delay)
            #expect(onSpeakers(me, them) == me, "\(delay) s")
        }
    }

    /// The microphone hears nothing from headphones, so what both said at once is mine.
    @Test func onHeadphonesNothingIsRemoved() {
        let them = said(long, at: 0) + said("see you on Monday", at: 10)
        let me = said("that is fine by me", at: 5) + said("see you on Monday", at: 10.1)
        #expect(Transcript.withoutEchoes(me: me, them: them) == me)
        #expect(Transcript.turns(me: me, them: them, leftOut: []).last?.text == "see you on Monday")
    }

    @Test func echoesInTwoPlacesAreNotEnough() {
        let them = said(long, at: 0) + said(long, at: 10) + said(long, at: 20)
        let two = said(long, at: 0.1) + said(long, at: 10.1)
        #expect(Transcript.withoutEchoes(me: two, them: them) == two)
        #expect(Transcript.withoutEchoes(me: two + said(long, at: 20.1), them: them) == [])
    }

    /// Three short echoes among much that the microphone never heard: fewer than 1 in 5 of their words.
    @Test func fewOfTheirWordsUnderMeAreNotEnough() {
        var them = [0.0, 10, 20].flatMap { said("see you on Monday", at: $0) }
        let me = [0.1, 10.1, 20.1].flatMap { said("see you on Monday", at: $0) }
        // 12 of 60 words are 1 in 5, and 12 of 61 are not.
        them += (0..<48).map { TimedWord(text: "other\($0)", start: 30 + Double($0), end: 30.5 + Double($0)) }
        #expect(Transcript.withoutEchoes(me: me, them: them) == [])
        them.append(TimedWord(text: "more", start: 90, end: 91))
        #expect(Transcript.withoutEchoes(me: me, them: them) == me)
    }

    @Test func aDictationIsMarked() {
        let turns = Transcript.turns(
            me: said("before", at: 0) + said("after", at: 20), them: said("still talking", at: 6),
            leftOut: [LeftOut(start: 5, end: 9), LeftOut(start: 12, end: 14)])
        let mark = "[left out: you were dictating]"
        #expect(turns.withoutPhrases == [
            Turn(side: .me, start: 0, text: "before"), Turn(side: .me, start: 5, text: mark),
            Turn(side: .them, start: 6, text: "still talking"), Turn(side: .me, start: 12, text: mark),
            Turn(side: .me, start: 20, text: "after"),
        ])
    }

    @Test func oneSideOnlyWorks() {
        #expect(Transcript.turns(me: [], them: said("hello there", at: 1), leftOut: []).withoutPhrases
            == [Turn(side: .them, start: 1, text: "hello there")])
        #expect(Transcript.turns(me: said("hello there", at: 1), them: [], leftOut: []).withoutPhrases
            == [Turn(side: .me, start: 1, text: "hello there")])
        #expect(Transcript.turns(me: [], them: [], leftOut: []) == [])
    }

    @Test func clockPassesAnHour() {
        #expect([7.9, 760, 3_727, 0, 3_600].map(Transcript.clock) == ["0:07", "12:40", "1:02:07", "0:00", "1:00:00"])
    }

    @Test func aFileHasTimesAndSpeakers() {
        let meeting = Meeting(
            id: UUID(), name: "Meeting", startedAt: Date(), seconds: 20, hasVideo: false, missing: [], stopReason: nil,
            state: .done, turns: [Turn(side: .them, start: 7, text: "Hello."), Turn(side: .me, start: 12, text: "Hi.")],
            peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
        #expect(Transcript.file(meeting) == "0:07 Them: Hello.\n\n0:12 Me: Hi.")
    }

    /// An hour of both sides, most of it echoed: quick, and only the echoes go.
    @Test(.timeLimit(.minutes(1))) func anHourIsQuick() {
        var me: [TimedWord] = [], them: [TimedWord] = [], mine: [TimedWord] = []
        for turn in 0..<500 {
            let at = Double(turn) * 7.2
            them += said(long, at: at)
            me += said(long, at: at + 0.1)
            let answer = said("that is fine by me", at: at + 5.3)
            me += answer
            mine += answer
        }
        let start = ContinuousClock.now
        #expect(Transcript.withoutEchoes(me: me, them: them) == mine)
        #expect(ContinuousClock.now - start < .seconds(10))
    }
}
