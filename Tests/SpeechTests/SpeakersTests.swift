import Contracts
import Foundation
import Testing

@testable import Speech

/// Words one after another, 0.4 s each with 0.1 s between.
private func words(_ text: String, from: Double) -> [TimedWord] {
    text.split(separator: " ").enumerated().map {
        TimedWord(text: String($1), start: from + Double($0) * 0.5, end: from + Double($0) * 0.5 + 0.4)
    }
}

private func span(_ speaker: Int, _ start: Double, _ end: Double) -> SpeakerSpan {
    SpeakerSpan(speaker: speaker, start: start, end: end)
}

/// A voice pointing `degrees` away from the first one, so distances are easy to choose.
private func voice(_ degrees: Double, seconds: Double = 30) -> VoiceNumbers {
    let radians = degrees * .pi / 180
    return VoiceNumbers(numbers: [Float(cos(radians)), Float(sin(radians))], seconds: seconds)
}

private func saved(_ degrees: Double, recording: UUID = UUID(), speaker: Int = 1, seconds: Double = 30) -> VoicePrint {
    VoicePrint(
        numbers: voice(degrees).numbers, seconds: seconds,
        source: PrintSource(recording: recording, speaker: speaker))
}

private func person(_ name: String, _ prints: [VoicePrint]) -> Person {
    Person(id: UUID(), name: name, prints: prints)
}

private func meeting(_ turns: [Turn], _ speakers: [Int: SpeakerName]) -> Meeting {
    Meeting(
        id: UUID(), name: "Made up", startedAt: Date(timeIntervalSince1970: 0), seconds: 60, hasVideo: false,
        missing: [], stopReason: .user, state: .done, turns: turns, peaksMe: [], peaksThem: [], leftOut: [],
        triedByItself: false, speakers: speakers)
}

@Suite struct SpeakersTests {
    // MARK: Words to speakers

    @Test func theWordsStayTheSame() {
        let talk = words("so we meet again on Monday", from: 0) + words("that works for me", from: 3.1)
            + words("and one more thing", from: 9)
        let spans = [span(1, 0, 2.9), span(2, 3, 5.2)]
        let paragraphs = Speakers.assign(talk, to: spans)
        #expect(paragraphs.map(\.text).joined(separator: " ") == talk.map(\.text).joined(separator: " "))
        #expect(Speakers.assign(talk, to: []).map(\.text).joined(separator: "\n\n") == Transcript.paragraphs(talk))
    }

    @Test func aNewSpeakerOrAPauseStartsAParagraph() {
        let talk = words("one two", from: 0) + words("three", from: 1.1) + words("four", from: 5)
        let paragraphs = Speakers.assign(talk, to: [span(1, 0, 1), span(2, 1, 6)])
        #expect(paragraphs.withoutPhrases == [
            Paragraph(start: 0, speaker: 1, text: "one two"), Paragraph(start: 1.1, speaker: 2, text: "three"),
            Paragraph(start: 5, speaker: 2, text: "four"),
        ])
    }

    @Test func oneSpeakerLooksAsNoSpeakers() {
        let talk = words("just me talking here", from: 0)
        #expect(Speakers.assign(talk, to: [span(1, 0, 5)]).withoutPhrases == [
            Paragraph(start: 0, speaker: nil, text: "just me talking here")
        ])
    }

    @Test func aShortAnswerGetsItsSpeaker() {
        let talk = words("can you come on Friday", from: 0) + words("yes", from: 2.6) + words("good then", from: 3.2)
        let paragraphs = Speakers.assign(talk, to: [span(1, 0, 2.5), span(2, 2.55, 3.05), span(1, 3.1, 5)])
        #expect(paragraphs.map(\.speaker) == [1, 2, 1])
        #expect(paragraphs[1].text == "yes")
    }

    @Test func aWordNobodyCoversHasNoName() {
        let talk = words("hello there", from: 0) + words("hm", from: 1.5) + words("right", from: 2.5)
        let paragraphs = Speakers.assign(talk, to: [span(1, 0, 1), span(2, 2.4, 4)])
        #expect(paragraphs.map(\.speaker) == [1, nil, 2])
    }

    @Test func aStrayWordDoesntSplitAParagraph() {
        let talk = words("so we", from: 0) + words("um well", from: 1) + words("meet on Monday", from: 2)
        let spans = [span(1, 0, 0.95), span(1, 2, 4), span(2, 20, 30)]
        #expect(Speakers.assign(talk, to: spans).withoutPhrases == [
            Paragraph(start: 0, speaker: 1, text: "so we um well meet on Monday")
        ])
        // Three uncovered words are more than a stray one or two.
        let three = words("so we", from: 0) + words("um well then", from: 1) + words("Monday", from: 2.5)
        #expect(Speakers.assign(three, to: [span(1, 0, 0.95), span(1, 2.5, 4), span(2, 20, 30)]).map(\.speaker)
            == [1, nil, 1])
        // Between two different speakers it stays without a name.
        #expect(Speakers.assign(talk, to: [span(1, 0, 0.95), span(2, 2, 4)]).map(\.speaker) == [1, nil, 2])
        // A pause of 2 s before or after it: nobody's.
        let apart = words("so we", from: 0) + words("um", from: 3) + words("meet", from: 3.5)
        #expect(Speakers.assign(apart, to: [span(1, 0, 0.95), span(1, 3.5, 4), span(2, 20, 30)]).map(\.speaker)
            == [1, nil, 1])
    }

    /// Words with their own times, as the model gives them: often no time at all between two.
    private func timed(_ words: (String, Double, Double)...) -> [TimedWord] {
        words.map { TimedWord(text: $0.0, start: $0.1, end: $0.2) }
    }

    /// The model's spans often begin just after a turn's first word, or end just before its last.
    @Test func aWordAtATurnsEdgeGoesWithTheSpeechItTouches() {
        let spans = [span(1, 0, 1), span(2, 1.9, 3)]
        // A pause before it and none after: the next speaker's first word.
        let first = timed(("door.", 0.5, 1), ("The", 1.4, 1.9), ("museum", 1.9, 2.5))
        #expect(Speakers.assign(first, to: spans).map(\.speaker) == [1, 2])
        // And the other way round: the last word of the one before.
        let last = timed(("the", 0.5, 1), ("beach.", 1, 1.5), ("Then", 1.9, 2.5))
        #expect(Speakers.assign(last, to: spans).map(\.text) == ["the beach.", "Then"])
        #expect(Speakers.assign(last, to: spans).map(\.speaker) == [1, 2])
        // Two words, and no time on either side: the sentence they belong to says whose they are.
        let sentence = timed(("window.", 0.5, 1), ("I", 1, 1.5), ("would", 1.5, 1.9), ("rather", 1.9, 2.5))
        #expect(Speakers.assign(sentence, to: spans).map(\.text) == ["window.", "I would rather"])
        // The end of one turn and the start of the next, both uncovered: each to its own.
        let both = timed(("with", 0.5, 1), ("you.", 1, 1.5), ("The", 1.9, 2.4), ("museum", 2.4, 2.9))
        #expect(Speakers.assign(both, to: [span(1, 0, 1), span(2, 2.4, 3)]).map(\.text) == ["with you.", "The museum"])
        // At the very start and end of a recording.
        #expect(Speakers.assign(timed(("An", 1.4, 1.9), ("engineer", 1.9, 2.5)), to: spans).map(\.speaker) == [2])
        #expect(Speakers.assign(timed(("so", 0.5, 1), ("yes", 1.1, 1.5)), to: spans).map(\.speaker) == [1])
    }

    /// Better no name than a wrong one.
    @Test func aWordThatMayStandAloneKeepsNoName() {
        let spans = [span(1, 0, 1), span(2, 1.9, 3)]
        func speakers(_ words: [TimedWord]) -> [Int?] { Speakers.assign(words, to: spans).map(\.speaker) }
        // A whole sentence by itself is an answer of someone's, whoever it touches.
        #expect(speakers(timed(("ready?", 0.5, 1), ("Yes.", 1.4, 1.9), ("Then", 1.9, 2.5))) == [1, nil, 2])
        // A pause on both sides.
        #expect(speakers(timed(("so", 0.5, 1), ("well", 1.3, 1.6), ("we", 1.9, 2.5))) == [1, nil, 2])
        // In the middle of a sentence, as near the one as the other.
        #expect(speakers(timed(("so", 0.5, 1), ("well", 1.1, 1.8), ("we", 1.9, 2.5))) == [1, nil, 2])
        // Three words are more than an edge.
        let three = timed(("door.", 0.5, 1), ("And", 1, 1.3), ("so", 1.3, 1.6), ("the", 1.6, 1.9), ("museum", 1.9, 2.5))
        #expect(speakers(three) == [1, nil, 2])
    }

    @Test func aWordBetweenTwoGoesToTheOneWhoCoversMoreOfIt() {
        let talk = [TimedWord(text: "and", start: 1, end: 2)]
        #expect(Speakers.assign(talk, to: [span(1, 0, 1.3), span(2, 1.3, 3)]).map(\.speaker) == [2])
    }

    // MARK: Recognising

    @Test func aNearVoiceIsAGuess() {
        let anna = person("Anna", [saved(0)])
        let found = Speakers.recognise([2: voice(10)], among: [anna, person("Ben", [saved(120)])])
        #expect(found == [2: SpeakerName(name: "Anna", person: anna.id, isGuess: true)])
    }

    @Test func twoLikelyPeopleMeanNoName() {
        let people = [person("Anna", [saved(0)]), person("Ann", [saved(20)])]
        #expect(Speakers.recognise([1: voice(9)], among: people) == [:])
    }

    @Test func aVoiceFarFromEveryoneHasNoName() {
        #expect(Speakers.recognise([1: voice(90)], among: [person("Anna", [saved(0)])]) == [:])
        #expect(Speakers.recognise([1: voice(0)], among: []) == [:])
    }

    @Test func aShortVoiceIsNotRecognised() {
        #expect(Speakers.recognise([1: voice(0, seconds: 9)], among: [person("Anna", [saved(0)])]) == [:])
    }

    @Test func onePersonIsOneSpeakerPerRecording() {
        let anna = person("Anna", [saved(0)])
        let found = Speakers.recognise([1: voice(20), 2: voice(5)], among: [anna])
        #expect(Set(found.keys) == [2])
    }

    @Test func theNearestOfAPersonsPrintsCounts() {
        let anna = person("Anna", [saved(80), saved(0)])
        #expect(Speakers.recognise([1: voice(2)], among: [anna])[1]?.person == anna.id)
    }

    @Test func aGuessIsNeverLearned() {
        let people = [person("Anna", [saved(0)])]
        let found = Speakers.recognise([1: voice(10)], among: people)
        #expect(found[1]?.isGuess == true)
        #expect(people[0].prints.count == 1, "recognising changes nobody")
    }

    // MARK: Learning

    @Test func aShortVoiceIsNotLearned() {
        let anna = person("Anna", [])
        #expect(Speakers.learn(saved(0, seconds: 9.9), for: anna) == anna)
    }

    @Test func atMostFivePrintsTheNewestKept() {
        var anna = person("Anna", [])
        let prints = (0..<7).map { saved(Double($0)) }
        for print in prints { anna = Speakers.learn(print, for: anna) }
        #expect(anna.prints == Array(prints.suffix(5)))
    }

    @Test func aCorrectedNameIsUnlearned() {
        let source = PrintSource(recording: UUID(), speaker: 2)
        let wrong = saved(50, recording: source.recording, speaker: 2)
        let anna = Speakers.learn(wrong, for: person("Anna", [saved(0)]))
        let after = Speakers.unlearn(source, from: anna)
        #expect(after.prints.count == 1 && after.prints[0].source != source)
        #expect(Speakers.recognise([1: voice(50)], among: [after]) == [:])
    }

    @Test func anUndoneConfirmationIsUnlearned() {
        let anna = person("Anna", [saved(0)])
        let confirmed = saved(12)
        let after = Speakers.unlearn(confirmed.source, from: Speakers.learn(confirmed, for: anna))
        #expect(after == anna)
    }

    @Test func oneLineIsNeverLearned() {
        // One line given to someone else makes no speaker of theirs, however long it is, so there is nothing to learn
        // from for them. And it no longer counts for the speaker it was taken from.
        let spans = [span(1, 0, 40)]
        #expect(Speakers.spansToLearn(speaker: 2, spans: spans, turnsMovedAway: [10..<25]) == [])
        #expect(Speakers.spansToLearn(speaker: 1, spans: spans, turnsMovedAway: [10..<25])
            == [span(1, 0, 10), span(1, 25, 40)])
    }

    @Test func movedLinesAreNotLearned() {
        let spans = [span(1, 0, 20), span(2, 20, 25), span(1, 25, 40)]
        #expect(Speakers.spansToLearn(speaker: 1, spans: spans, turnsMovedAway: [5..<8, 30..<50])
            == [span(1, 0, 5), span(1, 8, 20), span(1, 25, 30)])
        #expect(Speakers.spansToLearn(speaker: 1, spans: spans, turnsMovedAway: [0..<19, 25..<40]) == [])
    }

    @Test func movingALineLaterRemakesThePrint() {
        let source = PrintSource(recording: UUID(), speaker: 1)
        let first = saved(30, recording: source.recording)
        let anna = Speakers.learn(first, for: person("Anna", [saved(0)]))
        let again = saved(3, recording: source.recording, seconds: 22)
        let after = Speakers.learn(again, for: anna)
        #expect(after.prints.filter { $0.source == source } == [again])
        #expect(after.prints.count == 2)
    }

    @Test func transcribingAgainStartsCleanly() {
        let recording = UUID()
        var anna = person("Anna", [saved(0)])
        anna = Speakers.learn(saved(5, recording: recording, speaker: 2), for: anna)
        // The speakers are numbered anew: take back this recording's prints, then learn from the names that stay.
        for source in anna.prints.map(\.source) where source.recording == recording {
            anna = Speakers.unlearn(source, from: anna)
        }
        anna = Speakers.learn(saved(5, recording: recording, speaker: 1), for: anna)
        #expect(anna.prints.filter { $0.source.recording == recording }.map(\.source.speaker) == [1])
    }

    // MARK: A name already known

    @Test func aNearVoiceIsTheSamePerson() {
        let anna = person("Anna", [saved(0)])
        #expect(Speakers.compare(voice(20), with: anna) == .same)
        #expect(Speakers.compare(voice(49), with: anna) == .same)  // 0.34 away
    }

    @Test func aFarVoiceIsClearlyAnotherPerson() {
        let anna = person("Anna", [saved(0)])
        #expect(Speakers.compare(voice(74), with: anna) == .another)  // 0.72 away
        #expect(Speakers.compare(voice(120), with: anna) == .another)
    }

    @Test func inBetweenNobodyCanTell() {
        let anna = person("Anna", [saved(0)])
        #expect(Speakers.compare(voice(50), with: anna) == .cantTell)  // 0.36 away
        #expect(Speakers.compare(voice(73), with: anna) == .cantTell)  // 0.71 away
    }

    @Test func theNearestPrintDecides() {
        let anna = person("Anna", [saved(0), saved(100)])
        #expect(Speakers.compare(voice(95), with: anna) == .same)
        #expect(Speakers.compare(voice(180), with: anna) == .another)
    }

    @Test func withoutAPrintOrEnoughVoiceNobodyCanTell() {
        #expect(Speakers.compare(voice(0), with: person("Anna", [])) == .cantTell)
        let anna = person("Anna", [saved(0)])
        #expect(Speakers.compare(nil, with: anna) == .cantTell)
        #expect(Speakers.compare(voice(120, seconds: 9.9), with: anna) == .cantTell)
        #expect(Speakers.compare(voice(0, seconds: 9.9), with: anna) == .cantTell)
        // Numbers that can't be compared say nothing about who it is.
        let odd = VoicePrint(numbers: [1, 0, 0], seconds: 30, source: PrintSource(recording: UUID(), speaker: 1))
        #expect(Speakers.compare(voice(0), with: person("Anna", [odd])) == .cantTell)
    }

    // MARK: Finding again

    private func given(_ name: String, _ person: UUID? = nil) -> SpeakerName {
        SpeakerName(name: name, person: person, isGuess: false)
    }

    @Test func namesFollowTheirSpeakersInAnotherOrder() {
        let old = [span(1, 0, 10), span(2, 10, 30), span(1, 30, 40)]
        let new = [span(2, 0, 10), span(1, 10.4, 30), span(2, 30, 39)]
        let names = [1: given("Anna", UUID()), 2: given("Ben")]
        let carried = Speakers.carry(names, from: old, to: new)
        #expect(carried.names == [2: names[1]!, 1: names[2]!])
        #expect(carried.notPlaced == [])
    }

    @Test func aSpeakerSplitInTwoKeepsTheNameOnlyWithMoreThanHalf() {
        let anna = [1: given("Anna")]
        let old = [span(1, 0, 20)]
        #expect(Speakers.carry(anna, from: old, to: [span(1, 0, 11), span(2, 11, 20)]).names == [1: anna[1]!])
        // Exactly half each: nobody gets it, and it is said.
        let halves = Speakers.carry(anna, from: old, to: [span(1, 0, 10), span(2, 10, 20)])
        #expect(halves.names == [:])
        #expect(halves.notPlaced == [anna[1]!])
    }

    @Test func twoJoinedIntoOne() {
        let old = [span(1, 0, 10), span(2, 10, 20)]
        let new = [span(1, 0, 20)]
        // Two different people claim one speaker: neither gets it.
        let two = [1: given("Anna", UUID()), 2: given("Ben", UUID())]
        let both = Speakers.carry(two, from: old, to: new)
        #expect(both.names == [:])
        #expect(both.notPlaced == [two[1]!, two[2]!])
        // The same person twice is one claim.
        let id = UUID()
        let same = Speakers.carry([1: given("Anna", id), 2: given("Anna", id)], from: old, to: new)
        #expect(same.names == [1: given("Anna", id)] && same.notPlaced == [])
        let typed = Speakers.carry([1: given("Anna"), 2: given("Anna")], from: old, to: new)
        #expect(typed.names == [1: given("Anna")] && typed.notPlaced == [])
        // Two people who share a name are two.
        let namesakes = Speakers.carry([1: given("Anna", UUID()), 2: given("Anna", UUID())], from: old, to: new)
        #expect(namesakes.names == [:] && namesakes.notPlaced.count == 2)
    }

    @Test func onePersonMayLandOnTwoSpeakers() {
        let id = UUID()
        let spans = [span(1, 0, 10), span(2, 10, 20)]
        let names = [1: given("Anna", id), 2: given("Anna", id)]
        #expect(Speakers.carry(names, from: spans, to: spans).names == names)
        // Found once and missed once: the person was found, so nothing is said to be lost.
        let once = Speakers.carry(names, from: spans, to: [span(1, 0, 10)])
        #expect(once.names == [1: given("Anna", id)] && once.notPlaced == [])
    }

    @Test func aGuessIsDropped() {
        let spans = [span(1, 0, 10)]
        let carried = Speakers.carry([1: SpeakerName(name: "Anna", person: UUID(), isGuess: true)], from: spans, to: spans)
        #expect(carried.names == [:] && carried.notPlaced == [])
    }

    @Test func aNameWithNoOverlapOrNoSpansIsNotPlaced() {
        let names = [1: given("Anna"), 7: given("Ben")]  // 7 was given to one line only: it has no spans
        let carried = Speakers.carry(names, from: [span(1, 0, 10)], to: [span(1, 50, 60)])
        #expect(carried.names == [:])
        #expect(carried.notPlaced == [names[1]!, names[7]!])
        #expect(Speakers.carry(names, from: [], to: []).notPlaced == [names[1]!, names[7]!])
    }

    // MARK: Meetings

    @Test func meetingTurnsSplitThemAndKeepEchoesOut() {
        let them = words("the budget is due on Friday", from: 0) + words("I will send it tomorrow", from: 4)
            + words("please check the figures twice", from: 8) + words("we can do that together", from: 12)
        // The microphone hears all of it from the speakers, a little late, and then my own answer.
        let me = them.map { TimedWord(text: $0.text, start: $0.start + 0.2, end: $0.end + 0.2) }
            + words("sounds fine to me", from: 16)
        let spans = [span(1, 0, 3.5), span(2, 3.5, 11), span(1, 11, 15)]
        let turns = Transcript.turns(me: me, them: them, speakers: spans, leftOut: [])
        #expect(turns.map(\.side) == [.them, .them, .them, .me])
        #expect(turns.map(\.speaker) == [1, 2, 1, nil])
        #expect(turns[3].text == "sounds fine to me")
        #expect(turns[1].text == "I will send it tomorrow please check the figures twice")
    }

    @Test func oneOtherVoiceStaysThem() {
        let turns = Transcript.turns(
            me: [], them: words("hello", from: 0), speakers: [span(1, 0, 2)], leftOut: [])
        #expect(turns.withoutPhrases == [Turn(side: .them, start: 0, text: "hello")])
    }

    @Test func theFileUsesTheNames() {
        let turns = [
            Turn(side: .them, start: 1, text: "Hello", speaker: 1), Turn(side: .me, start: 2, text: "Hi"),
            Turn(side: .them, start: 3, text: "Morning", speaker: 2), Turn(side: .them, start: 4, text: "All", speaker: 3),
        ]
        let text = Transcript.file(meeting(turns, [
            1: SpeakerName(name: "Anna", person: nil, isGuess: false),
            2: SpeakerName(name: "Ben", person: UUID(), isGuess: true),
        ]))
        #expect(text == "0:01 Anna: Hello\n\n0:02 Me: Hi\n\n0:03 Ben?: Morning\n\n0:04 Speaker 3: All")
    }

    @Test func sameNameJoinsSpeakers() {
        let anna = SpeakerName(name: "Anna", person: nil, isGuess: false)
        let turns = [
            Turn(side: .them, start: 1, text: "So", speaker: 1), Turn(side: .them, start: 2, text: "then", speaker: 2),
        ]
        #expect(Transcript.file(meeting(turns, [1: anna, 2: anna])) == "0:01 Anna: So then")
        // Two different people can have the same name.
        let one = SpeakerName(name: "Anna", person: UUID(), isGuess: false)
        let other = SpeakerName(name: "Anna", person: UUID(), isGuess: false)
        #expect(Transcript.file(meeting(turns, [1: one, 2: other])) == "0:01 Anna: So\n\n0:02 Anna: then")
    }
}
