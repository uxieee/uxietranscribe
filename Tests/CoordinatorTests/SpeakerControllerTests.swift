import Contracts
import Foundation
import Platform
import Testing
import os

@testable import Coordinator

/// Finds what a test says it finds. A voice is its speaker's number, so a test can tell which voice went where.
private final class FakeFinder: SpeakerFinding, Sendable {
    struct State {
        var spans: [SpeakerSpan] = []
        var fails = false
        var voiceFails = false
        /// Run once, while a search is under way.
        var whileFinding: (@Sendable () async -> Void)?
        /// The stretches each voice was asked for.
        var asked: [[SpeakerSpan]] = []
    }
    let state = OSAllocatedUnfairLock(initialState: State())

    func find(in url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> FoundSpeakers {
        let now = state.withLock {
            let now = $0
            $0.whileFinding = nil
            return now
        }
        await now.whileFinding?()
        if now.fails { throw MediaError.cannotOpen }
        return FoundSpeakers(spans: now.spans)
    }

    func voice(in url: URL, spans: [SpeakerSpan]) async throws -> VoiceNumbers? {
        state.withLock { $0.asked.append(spans) }
        if state.withLock({ $0.voiceFails }) { throw MediaError.cannotOpen }
        let seconds = spans.reduce(0) { $0 + $1.end - $1.start }
        guard seconds >= 10, let speaker = spans.first?.speaker else { return nil }
        return VoiceNumbers(numbers: [Float(speaker)], seconds: seconds)
    }
}

private final class FakePeople: PeopleStore, Sendable {
    let state = OSAllocatedUnfairLock(initialState: [Person]())
    func people() throws -> [Person] { state.withLock { $0 } }
    func save(_ p: Person) throws {
        state.withLock { people in
            if let i = people.firstIndex(where: { $0.id == p.id }) { people[i] = p } else { people.append(p) }
        }
    }
    func forget(_ id: UUID) throws { state.withLock { $0.removeAll { $0.id == id } } }
    func forgetAll() throws { state.withLock { $0 = [] } }
    var all: [Person] { state.withLock { $0 } }
    /// Every print, as "name speaker", sorted.
    var prints: [String] { all.flatMap { p in p.prints.map { "\(p.name) \($0.source.speaker)" } }.sorted() }
}

private final class FakeTranscriber: LongTranscribing, Sendable {
    let words = OSAllocatedUnfairLock(initialState: [String: [TimedWord]]())
    func transcribe(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LongText {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { throw MediaError.missing }
        let found = words.withLock { $0[url.lastPathComponent] ?? [] }
        return LongText(words: found, seconds: 60, peaks: [0.5], hasGap: false)
    }
}

private struct NoStore: LibraryStore {
    func files() throws -> [FileText] { [] }
    func fileIDs() throws -> Set<UUID> { [] }
    func save(_ f: FileText) throws {}
    func deleteFile(_ id: UUID) throws {}
    func meetings() throws -> [Meeting] { [] }
    func save(_ m: Meeting) throws {}
    func deleteMeeting(_ id: UUID) throws {}
}

@MainActor private final class SilentRecorder: MeetingRecording {
    var onLevels: ((Float, Float) -> Void)?
    var onSideLost: ((Side) -> Void)?
    var onSideBack: ((Side) -> Void)?
    var onWriteFailed: ((Side) -> Void)?
    var gaps: [Side: Int] = [:]
    var notWritten: Set<Side> = []
    func start(in folder: URL, microphoneUID: String?) async -> Set<Side> { [] }
    func leaveOutMicrophone(_ on: Bool) {}
    func stop() async -> Double { 0 }
}

/// Simple stand-ins for the rules in `Speech`, which have their own tests.
@MainActor private final class Recorded {
    var recognised: [[Int: VoiceNumbers]] = []
    var guesses: [Int: SpeakerName] = [:]
    /// What `carry` answers; nil keeps every name where it is.
    var carried: (names: [Int: SpeakerName], notPlaced: [SpeakerName])?
}

private func speaker(at time: Double, in spans: [SpeakerSpan]) -> Int? {
    guard Set(spans.map(\.speaker)).count > 1 else { return nil }
    return spans.first { $0.start <= time && time < $0.end }?.speaker
}

@MainActor private func rules(_ recorded: Recorded) -> SpeakerRules {
    SpeakerRules(
        turns: { me, them, spans, _ in
            (me.map { Turn(side: .me, start: $0.start, text: $0.text) }
                + them.map { Turn(side: .them, start: $0.start, text: $0.text, speaker: speaker(at: $0.start, in: spans)) })
                .sorted { $0.start < $1.start }
        },
        paragraphs: { words, spans in
            words.map { Paragraph(start: $0.start, speaker: speaker(at: $0.start, in: spans), text: $0.text) }
        },
        timed: { words in words.map { Paragraph(start: $0.start, speaker: nil, text: $0.text) } },
        fileText: { $0.map(\.text).joined(separator: " ") },
        recognise: { voices, _ in
            recorded.recognised.append(voices)
            return recorded.guesses
        },
        learn: { print, person in
            var person = person
            person.prints.removeAll { $0.source == print.source }
            person.prints.append(print)
            return person
        },
        unlearn: { source, person in
            var person = person
            person.prints.removeAll { $0.source == source }
            return person
        },
        spansToLearn: { speaker, spans, moved in
            var left = spans.filter { $0.speaker == speaker }
            for gone in moved {
                left = left.flatMap { span in
                    [(span.start, min(span.end, gone.lowerBound)), (max(span.start, gone.upperBound), span.end)]
                        .filter { $0.1 > $0.0 }.map { SpeakerSpan(speaker: speaker, start: $0.0, end: $0.1) }
                }
            }
            return left
        },
        carry: { names, _, _ in recorded.carried ?? (names.filter { !$0.value.isGuess }, []) },
        isSameVoice: { voice, person in
            guard let voice, let print = person.prints.first else { return nil }
            return voice.numbers == print.numbers
        })
}

/// A meeting with two others: speaker 1 from 0 to 20 and from 40 to 60, speaker 2 from 20 to 40.
@MainActor private final class World {
    let data = URL.temporaryDirectory.appending(path: "speakers-\(UUID().uuidString)")
    let library = Library()
    let finder = FakeFinder()
    let people = FakePeople()
    let transcriber = FakeTranscriber()
    let recorded = Recorded()
    var settings = AppSettings()
    var hasModel = true
    let meetings: MeetingController
    let files: FileQueue
    private(set) var speakers: SpeakerController!
    let id = UUID()

    nonisolated static let spans = [
        SpeakerSpan(speaker: 1, start: 0, end: 20), SpeakerSpan(speaker: 2, start: 20, end: 40),
        SpeakerSpan(speaker: 1, start: 40, end: 60),
    ]
    nonisolated static let them = [
        TimedWord(text: "one", start: 1, end: 2), TimedWord(text: "two", start: 21, end: 22),
        TimedWord(text: "three", start: 41, end: 42),
    ]

    init() {
        settings.findSpeakers = true
        finder.state.withLock { $0.spans = Self.spans }
        transcriber.words.withLock { $0 = ["them.mov": Self.them, "talk.wav": Self.them] }
        files = FileQueue(
            library: library, store: NoStore(), transcriber: transcriber, text: { $0.map(\.text).joined(separator: " ") },
            paragraphs: { words in words.map { Paragraph(start: $0.start, speaker: nil, text: $0.text) } })
        meetings = MeetingController(
            folder: data.appending(path: "Meetings"), library: library, store: NoStore(), recorder: SilentRecorder(),
            transcriber: transcriber, turns: { _, them, _ in them.map { Turn(side: .them, start: $0.start, text: $0.text) } },
            queue: { work in Task { await work() } }, clock: ContinuousClock(),
            mac: MeetingController.MacFacts(
                freeSpace: { .max }, canHear: { true }, microphoneAccess: { .allowed }, askForMicrophone: { true },
                keepAwake: { _ in }),
            microphoneUID: { nil })
        speakers = SpeakerController(
            library: library, meetings: meetings, files: files, finder: finder, people: people,
            transcriber: transcriber, rules: rules(recorded), settings: { [unowned self] in settings },
            hasModel: { [unowned self] in hasModel })
        files.hasModel = true
    }

    deinit { try? FileManager.default.removeItem(at: data) }

    var meeting: Meeting { library.meetings[0] }
    var file: FileText { library.files[0] }
    var names: [Int: String] { meeting.speakers.mapValues { $0.isGuess ? $0.name + "?" : $0.name } }

    private func folder() -> URL { data.appending(path: "Meetings/\(id.uuidString)") }

    /// A meeting that was recorded and waits for its text, as after a quit: written, then found again.
    func record() async throws {
        try FileManager.default.createDirectory(at: folder(), withIntermediateDirectories: true)
        try Data("sound".utf8).write(to: folder().appending(path: "them.mov"))
        let meeting = Meeting(
            id: id, name: "M", startedAt: Date(), seconds: 60, hasVideo: false, missing: [], stopReason: .user,
            state: .waiting, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
        try JSONEncoder().encode(meeting).write(to: folder().appending(path: "meeting.json"))
        meetings.recover()
        try await until { library.meetings.first?.state == .done }
        await speakers.settle()
    }

    func removeRecording() throws { try FileManager.default.removeItem(at: folder().appending(path: "them.mov")) }

    func written() throws -> Meeting {
        try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: folder().appending(path: "meeting.json")))
    }

    /// A file on the disk, added and transcribed.
    func addFile() async throws {
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let url = data.appending(path: "talk.wav")
        try Data("sound".utf8).write(to: url)
        files.add([url])
        try await until { library.files.first?.state == .done }
        await speakers.settle()
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<2000 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("never happened")
    }

    /// Transcribes the meeting again and returns once the speakers have had their turn. The text may take longer than
    /// any fixed wait: every test of the bundle shares the main thread.
    func again() async throws {
        meetings.transcribeAgain(id)
        try await until { meeting.state == .done }
        await speakers.settle()
    }

    func name(_ speaker: Int, _ name: String, person: UUID? = nil) async {
        speakers.name(id, speaker: speaker, name: name, person: person)
        await speakers.settle()
    }
}

@MainActor struct SpeakerControllerTests {
    @Test func aNewMeetingGetsItsSpeakers() async throws {
        let world = World()
        try await world.record()
        #expect(world.meeting.turns.map(\.speaker) == [1, 2, 1])
        #expect(world.meeting.spans == World.spans)
        #expect(try world.written().turns.map(\.speaker) == [1, 2, 1])
    }

    @Test func withTheSettingOffNothingIsLookedFor() async throws {
        let world = World()
        world.settings.findSpeakers = false
        try await world.record()
        #expect(world.meeting.spans.isEmpty)
        #expect(world.speakers.notes.isEmpty)
    }

    @Test func aFailureLeavesThemAndSaysWhy() async throws {
        let world = World()
        world.finder.state.withLock { $0.fails = true }
        try await world.record()
        #expect(world.meeting.turns.map(\.speaker) == [nil, nil, nil])
        #expect(world.meeting.state == .done)
        #expect(world.speakers.notes[world.id] == "The speakers couldn't be told apart.")
    }

    @Test func withoutTheModelItSaysSoAndDownloadsNothing() async throws {
        let world = World()
        world.hasModel = false
        try await world.record()
        #expect(world.meeting.spans.isEmpty)
        #expect(world.speakers.notes[world.id] == "The speaker model isn't downloaded. It's in Settings, under Speakers.")
    }

    @Test func oneVoiceStaysThem() async throws {
        let world = World()
        world.finder.state.withLock { $0.spans = [SpeakerSpan(speaker: 1, start: 0, end: 60)] }
        try await world.record()
        #expect(world.meeting.turns.map(\.speaker) == [nil, nil, nil])
        #expect(!world.meeting.spans.isEmpty)
        #expect(world.recorded.recognised.isEmpty)
    }

    @Test func recognisingUsesTheMeasuredVoices() async throws {
        let world = World()
        world.recorded.guesses = [2: SpeakerName(name: "Anna", person: UUID(), isGuess: true)]
        try await world.record()
        #expect(world.recorded.recognised.count == 1)
        #expect(world.recorded.recognised.first?.mapValues(\.numbers) == [1: [1], 2: [2]])
        #expect(world.names == [2: "Anna?"])
    }

    @Test func aGuessIsNeverLearned() async throws {
        let world = World()
        let anna = Person(id: UUID(), name: "Anna", prints: [])
        try world.people.save(anna)
        world.recorded.guesses = [2: SpeakerName(name: "Anna", person: anna.id, isGuess: true)]
        try await world.record()
        #expect(world.people.prints.isEmpty)
        // Saying it was right learns it.
        await world.name(2, "Anna", person: anna.id)
        #expect(world.people.prints == ["Anna 2"])
        #expect(world.names == [2: "Anna"])
    }

    @Test func aNewNameMakesAPersonWithTheirPrint() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        #expect(world.people.prints == ["Ben 1"])
        #expect(world.meeting.speakers[1]?.person == world.people.all.first?.id)
        #expect(try world.written().speakers[1]?.name == "Ben")
    }

    @Test func changingANameTakesThePrintBack() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        await world.name(1, "Cleo")
        #expect(world.people.prints == ["Cleo 1"])
    }

    @Test func withRememberVoicesOffNamingWorksAndNothingIsKept() async throws {
        let world = World()
        world.settings.rememberVoices = false
        try await world.record()
        await world.name(1, "Ben")
        #expect(world.names == [1: "Ben"])
        #expect(world.people.all.isEmpty)
        #expect(world.recorded.recognised.isEmpty)
    }

    @Test func oneLineIsNeverLearned() async throws {
        let world = World()
        try await world.record()
        world.speakers.nameLine(world.id, start: 21, name: "Dora", person: nil)
        await world.speakers.settle()
        #expect(world.meeting.turns.map(\.speaker) == [1, 3, 1])
        #expect(world.names == [3: "Dora"])
        #expect(world.people.all.isEmpty)
    }

    @Test func aLineGivenToSomeoneAlreadyThereTakesTheirNumber() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        world.speakers.nameLine(world.id, start: 21, name: "Ben", person: world.meeting.speakers[1]?.person)
        await world.speakers.settle()
        #expect(world.meeting.turns.map(\.speaker) == [1, 1, 1])
    }

    @Test func aLineMovedAwayIsLeftOutOfThePrint() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        // The last line, 41 s to the end, is someone else's: only 0 to 20 is left to learn from.
        world.speakers.nameLine(world.id, start: 41, name: "Dora", person: nil)
        await world.speakers.settle()
        #expect(world.people.prints == ["Ben 1"])
        #expect(world.people.all.first?.prints.first?.seconds == 20)
    }

    @Test func aLineMovedAwayFromAGuessedSpeakerTeachesNothing() async throws {
        let world = World()
        let anna = Person(id: UUID(), name: "Anna", prints: [])
        try world.people.save(anna)
        world.recorded.guesses = [1: SpeakerName(name: "Anna", person: anna.id, isGuess: true)]
        try await world.record()
        // Speaker 1 keeps 20 s after the line goes: enough to learn from, if the guess counted.
        world.speakers.nameLine(world.id, start: 41, name: "Dora", person: nil)
        await world.speakers.settle()
        #expect(world.names[1] == "Anna?")
        #expect(world.people.prints.isEmpty)
    }

    @Test func findingAgainNeverLeavesAnOldPrint() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        await world.name(2, "Cleo")
        let ben = world.meeting.speakers[1]!, cleo = world.meeting.speakers[2]!
        // The second time, the two come in the other order.
        world.finder.state.withLock {
            $0.spans = World.spans.map { SpeakerSpan(speaker: 3 - $0.speaker, start: $0.start, end: $0.end) }
        }
        world.recorded.carried = ([2: ben, 1: cleo], [])
        try await world.again()
        #expect(world.people.prints == ["Ben 2", "Cleo 1"])
        #expect(world.names == [1: "Cleo", 2: "Ben"])
        #expect(world.meeting.turns.map(\.speaker) == [2, 1, 2])
    }

    @Test func aNameThatFindsNoPlaceIsSaid() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        let ben = world.meeting.speakers[1]!
        world.recorded.carried = ([:], [ben])
        try await world.again()
        #expect(world.speakers.notes[world.id] == "Ben wasn't found again.")
        #expect(world.people.prints.isEmpty)
        #expect(world.people.all.map(\.name) == ["Ben"])
    }

    @Test func whenFindingAgainFailsNamesAndPrintsStay() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        world.finder.state.withLock { $0.fails = true }
        try await world.again()
        #expect(world.people.prints == ["Ben 1"])
        #expect(world.names == [1: "Ben"])
        #expect(world.meeting.turns.map(\.speaker) == [1, 2, 1])
    }

    @Test func forgettingTakesGuessesAndStopsAPrintStillBeingMade() async throws {
        let world = World()
        world.recorded.guesses = [2: SpeakerName(name: "Anna", person: UUID(), isGuess: true)]
        try await world.record()
        #expect(world.names == [2: "Anna?"])
        world.speakers.name(world.id, speaker: 1, name: "Ben", person: nil)
        try world.people.forgetAll()
        world.speakers.forgetGuesses(of: nil)
        await world.speakers.settle()
        #expect(world.people.all.isEmpty)
        #expect(world.names == [1: "Ben"])
    }

    @Test func forgettingTakesGuessesOutOfFilesToo() async throws {
        let world = World()
        world.recorded.guesses = [2: SpeakerName(name: "Anna", person: UUID(), isGuess: true)]
        try await world.addFile()
        #expect(world.file.speakers.count == 1)
        world.speakers.forgetGuesses(of: nil)
        #expect(world.file.speakers.isEmpty)
    }

    @Test func aFileGetsItsSpeakersAndKeepsItsText() async throws {
        let world = World()
        try await world.addFile()
        #expect(world.file.text == "one two three")
        #expect(world.file.paragraphs.map(\.speaker) == [1, 2, 1])
        #expect(world.file.spans == World.spans)
    }

    /// The new text has its own times, also when no speakers come of it.
    @Test func replacingAFilesTextReplacesItsTimes() async throws {
        let world = World()
        world.settings.findSpeakers = false
        try await world.addFile()
        #expect(world.file.paragraphs.map(\.text) == ["one", "two", "three"])
        world.settings.findSpeakers = true
        world.transcriber.words.withLock { $0["talk.wav"] = [TimedWord(text: "other", start: 5, end: 6)] }
        world.finder.state.withLock { $0.fails = true }
        world.speakers.findSpeakersReplacing(world.file.id)
        await world.speakers.settle()
        #expect(world.file.text == "other")
        #expect(world.file.paragraphs == [Paragraph(start: 5, speaker: nil, text: "other")])
    }

    /// Without the added file, its kept copy is what is searched.
    @Test func aFileThatIsGoneIsSearchedInItsKeptCopy() async throws {
        let world = World()
        world.settings.findSpeakers = false
        try await world.addFile()
        world.settings.findSpeakers = true
        let copy = world.data.appending(path: "copy.wav")
        try Data("sound".utf8).write(to: copy)
        try FileManager.default.removeItem(at: world.file.url)
        world.transcriber.words.withLock { $0["copy.wav"] = World.them }
        #expect(await world.speakers.findSpeakers(world.file.id) == .recordingGone)
        world.library.videos[world.file.id] = KeptVideo(state: .kept, bytes: 5, copy: copy, originalGone: true)
        #expect(await world.speakers.findSpeakers(world.file.id) == .done)
        #expect(world.file.spans == World.spans)
    }

    @Test func findSpeakersKeepsTheOldWords() async throws {
        let world = World()
        world.settings.findSpeakers = false
        try await world.record()
        world.settings.findSpeakers = true
        let result = await world.speakers.findSpeakers(world.id)
        #expect(result == .done)
        #expect(world.meeting.turns.map(\.speaker) == [1, 2, 1])
    }

    @Test func findSpeakersAsksBeforeWritingNewText() async throws {
        let world = World()
        world.settings.findSpeakers = false
        try await world.record()
        world.settings.findSpeakers = true
        world.transcriber.words.withLock { $0["them.mov"] = [TimedWord(text: "other", start: 1, end: 2)] }
        #expect(await world.speakers.findSpeakers(world.id) == .wouldReplaceText)
        #expect(world.meeting.turns.map(\.text) == ["one", "two", "three"])
        world.speakers.findSpeakersReplacing(world.id)
        await world.speakers.settle()
        #expect(world.meeting.turns.map(\.text) == ["other"])
        #expect(!world.meeting.spans.isEmpty)
    }

    @Test func findSpeakersNeedsTheRecording() async throws {
        let world = World()
        world.settings.findSpeakers = false
        try await world.record()
        try world.removeRecording()
        #expect(await world.speakers.findSpeakers(world.id) == .recordingGone)
    }

    @Test func aKnownNameIsComparedByVoice() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        let ben = world.people.all[0].id
        #expect(await world.speakers.sameVoice(world.id, speaker: 1, person: ben) == true)
        #expect(await world.speakers.sameVoice(world.id, speaker: 2, person: ben) == false)
    }
}

extension SpeakerControllerTests {
    /// Forget must stick: the confirmed name stays in the meeting, but no voice is kept for them again.
    @Test(arguments: ["find again", "move a line"]) func aForgottenPersonIsNotLearnedAgain(how: String) async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        try world.people.forgetAll()
        world.speakers.forgetGuesses(of: nil)
        if how == "find again" {
            try await world.again()
        } else {
            world.speakers.nameLine(world.id, start: 41, name: "Dora", person: nil)
        }
        await world.speakers.settle()
        #expect(world.people.all.isEmpty, "\(world.people.prints)")
    }

    /// Transcribed again while the speakers of the old text were still being looked for.
    @Test func anOldSearchDoesNotWriteItsWordsOverNewOnes() async throws {
        let world = World()
        try await world.record()
        world.finder.state.withLock {
            $0.whileFinding = { @MainActor in
                world.transcriber.words.withLock { $0["them.mov"] = [TimedWord(text: "newer", start: 1, end: 2)] }
                world.finder.state.withLock { $0.fails = true }
                world.meetings.transcribeAgain(world.id)
                for _ in 0..<400 where world.meeting.turns.map(\.text) != ["newer"] {
                    try? await Task.sleep(for: .milliseconds(5))
                }
            }
        }
        world.transcriber.words.withLock { $0["them.mov"] = [TimedWord(text: "older", start: 1, end: 2)] }
        try await world.again()
        #expect(world.meeting.turns.map(\.text) == ["newer"])
    }
}

extension SpeakerControllerTests {
    @Test func aVoiceThatCantBeMeasuredStillLeavesTheSpeakers() async throws {
        let world = World()
        world.finder.state.withLock { $0.voiceFails = true }
        try await world.record()
        #expect(world.meeting.turns.map(\.speaker) == [1, 2, 1])
        #expect(world.speakers.notes.isEmpty)
    }

    /// The print made after finding again leaves out the line that had been given to someone else.
    @Test func transcribingAgainDoesNotLearnALineThatWasMovedAway() async throws {
        let world = World()
        try await world.record()
        await world.name(1, "Ben")
        world.speakers.nameLine(world.id, start: 41, name: "Dora", person: nil)
        await world.speakers.settle()
        try await world.again()
        #expect(world.people.prints == ["Ben 1"])
        #expect(world.people.all.first?.prints.first?.seconds == 20)
    }

    /// A file transcribed again from its kept copy keeps who says what, as a meeting does.
    @Test(arguments: [true, false]) func transcribingAFileAgainKeepsItsNames(findSpeakers: Bool) async throws {
        let world = World()
        try await world.addFile()
        let id = world.file.id
        world.speakers.name(id, speaker: 1, name: "Ben", person: nil)
        await world.speakers.settle()
        world.speakers.nameLine(id, start: 41, name: "Dora", person: nil)
        await world.speakers.settle()
        let copy = world.data.appending(path: "copy.wav")
        try Data("sound".utf8).write(to: copy)
        world.library.videos[id] = KeptVideo(state: .kept, bytes: 5, copy: copy, originalGone: false)
        world.transcriber.words.withLock {
            $0["copy.wav"] = [
                TimedWord(text: "uno", start: 1, end: 2), TimedWord(text: "dos", start: 21, end: 22),
                TimedWord(text: "tres", start: 41, end: 42),
            ]
        }
        world.settings.findSpeakers = findSpeakers
        world.files.transcribeAgain(id)
        for _ in 0..<2000 where world.file.text != "uno dos tres" { try await Task.sleep(for: .milliseconds(5)) }
        await world.speakers.settle()
        #expect(world.file.paragraphs.map(\.text) == ["uno", "dos", "tres"])
        #expect(world.file.paragraphs.map(\.speaker) == [1, 2, 1])
        #expect(world.file.speakers[1]?.name == "Ben")
        // Learned again without the line that had been given to someone else: 20 s, not the whole of speaker 1.
        if findSpeakers { #expect(world.people.all.first?.prints.first?.seconds == 20) }
    }
}
