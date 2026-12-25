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

    @Test func turnsAlternateByTime() {
        let turns = Transcript.turns(
            me: said("yes I can", at: 3) + said("see you then", at: 9),
            them: said("can you come on Monday", at: 0) + said("great", at: 6), leftOut: [])
        #expect(turns == [
            Turn(side: .them, start: 0, text: "can you come on Monday"), Turn(side: .me, start: 3, text: "yes I can"),
            Turn(side: .them, start: 6, text: "great"), Turn(side: .me, start: 9, text: "see you then"),
        ])
    }

    /// A pause of 1 s splits a side's words, so the other side can come in between. Alone, they stay one turn.
    @Test func neighboursFromOneSideAreOneTurn() {
        let turns = Transcript.turns(me: said("first", at: 0) + said("second", at: 5), them: [], leftOut: [])
        #expect(turns == [Turn(side: .me, start: 0, text: "first second")])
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
        #expect(Transcript.turns(me: me, them: [], leftOut: []) == [Turn(side: .me, start: 0, text: "[missing]")])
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
        #expect(turns == [
            Turn(side: .me, start: 0, text: "before"), Turn(side: .me, start: 5, text: mark),
            Turn(side: .them, start: 6, text: "still talking"), Turn(side: .me, start: 12, text: mark),
            Turn(side: .me, start: 20, text: "after"),
        ])
    }

    @Test func oneSideOnlyWorks() {
        #expect(Transcript.turns(me: [], them: said("hello there", at: 1), leftOut: [])
            == [Turn(side: .them, start: 1, text: "hello there")])
        #expect(Transcript.turns(me: said("hello there", at: 1), them: [], leftOut: [])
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
