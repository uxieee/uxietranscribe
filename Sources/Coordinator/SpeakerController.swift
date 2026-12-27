import Contracts
import Foundation
import Observation

/// The rules about speakers that live in `Speech`, handed in so this can be tested without it.
public struct SpeakerRules {
    public var turns: (_ me: [TimedWord], _ them: [TimedWord], _ spans: [SpeakerSpan], _ leftOut: [LeftOut]) -> [Turn]
    public var paragraphs: (_ words: [TimedWord], _ spans: [SpeakerSpan]) -> [Paragraph]
    /// The same text's paragraphs, each with its times and no speaker.
    public var timed: ([TimedWord]) -> [Paragraph]
    /// A file's text without speakers.
    public var fileText: ([TimedWord]) -> String
    public var recognise: ([Int: VoiceNumbers], [Person]) -> [Int: SpeakerName]
    public var learn: (VoicePrint, Person) -> Person
    public var unlearn: (PrintSource, Person) -> Person
    public var spansToLearn: (_ speaker: Int, _ spans: [SpeakerSpan], _ movedAway: [Range<Double>]) -> [SpeakerSpan]
    public var carry:
        (_ names: [Int: SpeakerName], _ old: [SpeakerSpan], _ new: [SpeakerSpan])
            -> (names: [Int: SpeakerName], notPlaced: [SpeakerName])
    /// Nil when it can't be told.
    public var isSameVoice: (VoiceNumbers?, Person) -> Bool?

    public init(
        turns: @escaping ([TimedWord], [TimedWord], [SpeakerSpan], [LeftOut]) -> [Turn],
        paragraphs: @escaping ([TimedWord], [SpeakerSpan]) -> [Paragraph],
        timed: @escaping ([TimedWord]) -> [Paragraph],
        fileText: @escaping ([TimedWord]) -> String,
        recognise: @escaping ([Int: VoiceNumbers], [Person]) -> [Int: SpeakerName],
        learn: @escaping (VoicePrint, Person) -> Person, unlearn: @escaping (PrintSource, Person) -> Person,
        spansToLearn: @escaping (Int, [SpeakerSpan], [Range<Double>]) -> [SpeakerSpan],
        carry: @escaping ([Int: SpeakerName], [SpeakerSpan], [SpeakerSpan]) -> (names: [Int: SpeakerName], notPlaced: [SpeakerName]),
        isSameVoice: @escaping (VoiceNumbers?, Person) -> Bool?
    ) {
        self.turns = turns
        self.paragraphs = paragraphs
        self.timed = timed
        self.fileText = fileText
        self.recognise = recognise
        self.learn = learn
        self.unlearn = unlearn
        self.spansToLearn = spansToLearn
        self.carry = carry
        self.isSameVoice = isSameVoice
    }
}

/// How looking for speakers in an older recording went. `wouldReplaceText`: its words can't be matched to times,
/// so the text would be written again; nothing has changed yet.
public enum SpeakerSearch: Equatable, Sendable { case done, recordingGone, wouldReplaceText }

/// Says who is speaking in meetings and files, once their text is there, and keeps what is learned from names.
/// A recording's text never waits for this, and nothing here ever takes the text away.
///
/// What it changes goes through the meeting controller and the file queue, which alone write them. Anything that
/// reads sound runs one after the other.
@MainActor @Observable public final class SpeakerController {
    /// One line about a recording's speakers: why they couldn't be told, or who wasn't found again.
    public private(set) var notes: [UUID: String] = [:]

    private let library: Library
    private let meetings: MeetingController
    private let files: FileQueue
    private let finder: any SpeakerFinding
    private let people: any PeopleStore
    private let transcriber: any LongTranscribing
    private let rules: SpeakerRules
    private let settings: () -> AppSettings
    private let hasModel: () async -> Bool
    private var work: Task<Void, Never>?
    /// Raised by every forgetting, so that nothing begun before it saves a voice afterwards.
    private var forgettings = 0
    /// Raised each time a recording gets a new text, so that a search of the old one writes nothing.
    private var texts: [UUID: Int] = [:]

    public init(
        library: Library, meetings: MeetingController, files: FileQueue, finder: any SpeakerFinding,
        people: any PeopleStore, transcriber: any LongTranscribing, rules: SpeakerRules,
        settings: @escaping () -> AppSettings, hasModel: @escaping () async -> Bool
    ) {
        self.library = library
        self.meetings = meetings
        self.files = files
        self.finder = finder
        self.people = people
        self.transcriber = transcriber
        self.rules = rules
        self.settings = settings
        self.hasModel = hasModel
        meetings.onTranscribed = { [weak self] id, me, them, before in
            self?.transcribed(meeting: id, me: me, them: them, before: before)
        }
        files.onTranscribed = { [weak self] id, words, before in
            self?.transcribed(file: id, words: words, before: before)
        }
    }

    /// For tests: returns once nothing is waiting or running.
    func settle() async {
        while let running = work {
            await running.value
            if work == running { return }
        }
    }

    // MARK: After a transcript

    /// The speakers found before are put back at once, so that they stay if finding them again fails.
    private func transcribed(meeting id: UUID, me: [TimedWord], them: [TimedWord], before: [Turn]) {
        let text = texts[id, default: 0] + 1
        texts[id] = text
        if let meeting = meeting(id), !meeting.spans.isEmpty {
            meetings.update(id) { $0.turns = rules.turns(me, them, meeting.spans, meeting.leftOut) }
        }
        guard settings().findSpeakers else { return }
        enqueue { await $0.find(.meeting(me: me, them: them), of: id, text: text, before: before) }
    }

    /// As for a meeting: a file transcribed again shows the speakers found before at once.
    private func transcribed(file id: UUID, words: [TimedWord], before: [Paragraph]) {
        let text = texts[id, default: 0] + 1
        texts[id] = text
        if let file = library.files.first(where: { $0.id == id }), !file.spans.isEmpty {
            files.update(id) { $0.paragraphs = rules.paragraphs(words, file.spans) }
        }
        guard settings().findSpeakers else { return }
        let lines = before.map { Turn(side: .them, start: $0.start, text: $0.text, speaker: $0.speaker) }
        enqueue { await $0.find(.file(words), of: id, text: text, before: lines) }
    }

    // MARK: Finding

    private enum Words {
        case meeting(me: [TimedWord], them: [TimedWord])
        case file([TimedWord])
    }

    /// `text` is which text of the recording the words are from; `before` the lines it replaced.
    private func find(_ words: Words, of id: UUID, text: Int, before old: [Turn] = []) async {
        guard let url = sound(of: id), FileManager.default.fileExists(atPath: url.path) else { return }
        guard await hasModel() else {
            notes[id] = "The speaker model isn't downloaded. It's in Settings, under Speakers."
            return
        }
        do {
            let found = try await finder.find(in: url) { _ in }
            let several = Set(found.spans.map(\.speaker)).count > 1
            // One call to `recognise` for all of them, with voices measured the way its limits were.
            var voices: [Int: VoiceNumbers] = [:]
            if several, settings().rememberVoices {
                for speaker in Set(found.spans.map(\.speaker)).sorted() {
                    // Without its voice a speaker is only not recognised.
                    voices[speaker] = (try? await finder.voice(in: url, spans: found.spans.filter { $0.speaker == speaker })) ?? nil
                }
            }
            // Read now, after the waiting: a name may have been given meanwhile.
            guard let now = recording(id), now.isDone, texts[id, default: 0] == text else { return }
            let (names, notPlaced) =
                now.spans.isEmpty ? (now.names, []) : rules.carry(now.names, now.spans, found.spans)
            // Speakers are numbered anew, so every print from this recording could be under the wrong one.
            takeBackPrints { $0.recording == id }
            let since = forgettings
            var all = names
            let remember = settings().rememberVoices
            if remember, !voices.isEmpty {
                let taken = Set(names.values.compactMap(\.person))
                for (speaker, guess) in rules.recognise(voices, (try? people.people()) ?? [])
                where all[speaker] == nil && !(guess.person.map(taken.contains) ?? false) {
                    all[speaker] = guess
                }
            }
            write(id, words: words, spans: found.spans, names: all)
            notes[id] = notPlaced.isEmpty ? nil : notPlaced.map { "\($0.name) wasn't found again." }.joined(separator: " ")
            guard remember else { return }
            // A line that had been someone else's is left out of the print again, though its new text doesn't say so.
            for (speaker, name) in names.sorted(by: { $0.key < $1.key }) {
                let was = now.names.first { $0.value == name }?.key
                await learn(speaker, of: id, since: since, without: was.map { Self.others(than: $0, in: old) } ?? [])
            }
        } catch is CancellationError {
        } catch MediaError.missing {
            notes[id] = "The recording is gone."
        } catch {
            notes[id] = "The speakers couldn't be told apart."
        }
    }

    private func write(_ id: UUID, words: Words, spans: [SpeakerSpan], names: [Int: SpeakerName]) {
        switch words {
        case .meeting(let me, let them):
            meetings.update(id) {
                $0.turns = rules.turns(me, them, spans, $0.leftOut)
                $0.spans = spans
                $0.speakers = names
            }
        case .file(let words):
            files.update(id) {
                $0.paragraphs = rules.paragraphs(words, spans)
                $0.spans = spans
                $0.speakers = names
            }
        }
    }

    public func findSpeakers(_ id: UUID) async -> SpeakerSearch {
        guard let recording = recording(id), recording.isDone else { return .done }
        guard let url = sound(of: id), FileManager.default.fileExists(atPath: url.path) else { return .recordingGone }
        var result = SpeakerSearch.done
        let job = enqueue { this in
            let text = this.texts[id, default: 0]
            guard let words = await this.words(of: id), let now = this.recording(id) else { return }
            // The old words stay: they are only matched to times, so they must come out the same.
            let isSame =
                switch words {
                case .meeting(let me, let them):
                    this.rules.turns(me, them, [], now.leftOut).map(\.text) == now.turns.map(\.text)
                case .file(let heard): this.rules.fileText(heard) == now.text
                }
            guard isSame else { return result = .wouldReplaceText }
            await this.find(words, of: id, text: text)
        }
        await job.value
        return result
    }

    /// Only after the question: writes the text anew, then finds the speakers.
    public func findSpeakersReplacing(_ id: UUID) {
        enqueue { this in
            let text = this.texts[id, default: 0]
            guard let words = await this.words(of: id), this.recording(id)?.isDone == true,
                this.texts[id, default: 0] == text
            else { return }
            switch words {
            case .meeting(let me, let them):
                this.meetings.update(id) { $0.turns = this.rules.turns(me, them, $0.spans, $0.leftOut) }
            case .file(let heard):
                this.files.update(id) {
                    $0.text = this.rules.fileText(heard)
                    $0.paragraphs = this.rules.timed(heard)
                }
            }
            await this.find(words, of: id, text: text)
        }
    }

    /// The recording's words with their times, which aren't kept. Nil, and said, when it can't be read.
    private func words(of id: UUID) async -> Words? {
        do {
            if let file = library.files.first(where: { $0.id == id }) {
                return .file(try await transcriber.transcribe(library.source(of: file)) { _ in }.words)
            }
            let (me, them) = try await meetings.words(of: id)
            return .meeting(me: me, them: them)
        } catch {
            notes[id] = "The speakers couldn't be told apart."
            return nil
        }
    }

    // MARK: Names

    /// That speaker is called so on every line. The print is made afterwards, from the recording.
    public func name(_ id: UUID, speaker: Int, name: String, person: UUID?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, recording(id) != nil else { return }
        // Someone new gets their number now and is saved only with a print.
        let person = person ?? (settings().rememberVoices ? UUID() : nil)
        change(id) { $0[speaker] = SpeakerName(name: name, person: person, isGuess: false) }
        // Only here is someone new ever kept: a name from before a forgetting brings nobody back.
        relearn(speaker, of: id, creating: true)
    }

    /// Only the line that starts there is someone else's. Nothing is ever learned from it.
    public func nameLine(_ id: UUID, start: Double, name: String, person: UUID?) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let now = recording(id),
            let line = now.turns.first(where: { $0.side == .them && $0.start == start })
        else { return }
        let numbers = Set(now.spans.map(\.speaker)).union(now.names.keys).union(now.turns.compactMap(\.speaker))
        // Someone who already has a number keeps it, and with it their colour.
        let known = now.names.first { _, called in
            person != nil ? called.person == person : called.person == nil && called.name == name
        }?.key
        let number = known ?? (numbers.max() ?? 0) + 1
        if let meeting = meeting(id) {
            let i = meeting.turns.firstIndex { $0.side == .them && $0.start == start }
            meetings.update(id) { if let i { $0.turns[i].speaker = number } }
        } else {
            files.update(id) { file in
                if let i = file.paragraphs.firstIndex(where: { $0.start == start }) { file.paragraphs[i].speaker = number }
            }
        }
        change(id) { names in
            if known == nil { names[number] = SpeakerName(name: name, person: person, isGuess: false) }
            // A speaker who has no line and no time left has no name either.
            if let old = line.speaker, old != number, !now.spans.contains(where: { $0.speaker == old }),
                self.recording(id)?.turns.contains(where: { $0.speaker == old }) == false
            {
                names[old] = nil
            }
        }
        if let old = line.speaker { relearn(old, of: id) }
    }

    /// Whether that speaker's voice is that person's. Nil when it can't be told.
    public func sameVoice(_ id: UUID, speaker: Int, person: UUID) async -> Bool? {
        guard let spans = spansToLearn(speaker, of: id), let url = sound(of: id),
            let known = (try? people.people())?.first(where: { $0.id == person })
        else { return nil }
        return rules.isSameVoice((try? await finder.voice(in: url, spans: spans)) ?? nil, known)
    }

    /// Someone was forgotten, or with nil everyone: their unconfirmed names leave the meetings and files.
    public func forgetGuesses(of person: UUID?) {
        forgettings += 1
        meetings.forgetGuesses(of: person)
        files.forgetGuesses(of: person)
    }

    // MARK: Prints

    /// A correction takes back what this speaker's earlier name had taught, then the print is made again.
    private func relearn(_ speaker: Int, of id: UUID, creating: Bool = false) {
        let source = PrintSource(recording: id, speaker: speaker)
        // From now, not from when its turn comes.
        let before = forgettings
        enqueue { this in
            this.takeBackPrints { $0 == source }
            if this.settings().rememberVoices { await this.learn(speaker, of: id, since: before, creating: creating) }
        }
    }

    /// Only from a name a person gave to the whole speaker. A recording that is gone teaches nothing.
    private func learn(
        _ speaker: Int, of id: UUID, since before: Int, creating: Bool = false, without: [Range<Double>] = []
    ) async {
        guard let name = recording(id)?.names[speaker], !name.isGuess, let person = name.person,
            before == forgettings, let spans = spansToLearn(speaker, of: id, without: without), let url = sound(of: id)
        else { return }
        guard let voice = (try? await finder.voice(in: url, spans: spans)) ?? nil else { return }
        // Nothing may have changed while the voice was measured.
        guard before == forgettings, settings().rememberVoices, recording(id)?.names[speaker] == name,
            let known = try? people.people()
        else { return }
        let print = VoicePrint(
            numbers: voice.numbers, seconds: voice.seconds, source: PrintSource(recording: id, speaker: speaker))
        guard let old = known.first(where: { $0.id == person })
            ?? (creating ? Person(id: person, name: name.name, prints: []) : nil)
        else { return }
        let new = rules.learn(print, old)
        if !new.prints.isEmpty { try? people.save(new) }
    }

    private func takeBackPrints(_ goes: (PrintSource) -> Bool) {
        for person in (try? people.people()) ?? [] {
            var new = person
            for print in person.prints where goes(print.source) { new = rules.unlearn(print.source, new) }
            if new != person { try? people.save(new) }
        }
    }

    /// The stretches a speaker's print may be made from, without the lines given to someone else. Nil when there
    /// is too little.
    private func spansToLearn(_ speaker: Int, of id: UUID, without: [Range<Double>] = []) -> [SpeakerSpan]? {
        guard let now = recording(id) else { return nil }
        let spans = rules.spansToLearn(speaker, now.spans, Self.others(than: speaker, in: now.turns) + without)
        return spans.isEmpty ? nil : spans
    }

    /// When the others' lines that aren't that speaker's are. With one voice lines have no numbers, and none can
    /// have been moved.
    private static func others(than speaker: Int, in turns: [Turn]) -> [Range<Double>] {
        let lines = turns.filter { $0.side == .them }
        return lines.indices.compactMap { i in
            guard let other = lines[i].speaker, other != speaker else { return nil }
            let end = i + 1 < lines.count ? lines[i + 1].start : .greatestFiniteMagnitude
            return end > lines[i].start ? lines[i].start..<end : nil
        }
    }

    // MARK: Recordings

    /// A meeting or a file, as far as speakers go.
    private struct Recording {
        var names: [Int: SpeakerName]
        var spans: [SpeakerSpan]
        /// A file's paragraphs count as the others' lines.
        var turns: [Turn]
        var leftOut: [LeftOut]
        var text: String
        var isDone: Bool
    }

    private func meeting(_ id: UUID) -> Meeting? { library.meetings.first { $0.id == id } }

    private func recording(_ id: UUID) -> Recording? {
        if let meeting = meeting(id) {
            return Recording(
                names: meeting.speakers, spans: meeting.spans, turns: meeting.turns, leftOut: meeting.leftOut,
                text: "", isDone: meeting.state == .done)
        }
        return library.files.first { $0.id == id }.map { file in
            Recording(
                names: file.speakers, spans: file.spans,
                turns: file.paragraphs.map { Turn(side: .them, start: $0.start, text: $0.text, speaker: $0.speaker) },
                leftOut: [], text: file.text, isDone: file.state == .done)
        }
    }

    /// Where its sound is. In a meeting only the others are searched.
    private func sound(of id: UUID) -> URL? {
        meeting(id) != nil ? meetings.track(.them, of: id) : library.files.first { $0.id == id }.map(library.source)
    }

    private func change(_ id: UUID, names edit: (inout [Int: SpeakerName]) -> Void) {
        if meeting(id) != nil {
            meetings.update(id) { edit(&$0.speakers) }
        } else {
            files.update(id) { edit(&$0.speakers) }
        }
    }

    @discardableResult
    private func enqueue(_ job: @escaping @MainActor (SpeakerController) async -> Void) -> Task<Void, Never> {
        let before = work
        let next = Task { [weak self] in
            await before?.value
            if let self { await job(self) }
        }
        work = next
        return next
    }
}
