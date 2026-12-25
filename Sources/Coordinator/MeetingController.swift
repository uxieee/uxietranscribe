import Contracts
import Foundation
import Platform

public enum MicrophoneAccess: Sendable { case allowed, notAsked, refused }

/// Records meetings and turns them into text. A recording is only ever removed by `delete`.
///
/// Each meeting has its own folder with its two tracks and `meeting.json`, written at every change, so what was
/// recorded can be found again from the folder alone.
@MainActor public final class MeetingController {
    /// What it asks the Mac. `canHear` waits for the user's answer if macOS is asking; false means blocked, so a
    /// check that couldn't be made counts as passed.
    public struct MacFacts {
        let freeSpace: () -> Int64
        let canHear: () async -> Bool
        let microphoneAccess: () -> MicrophoneAccess
        let askForMicrophone: () async -> Bool
        let keepAwake: (Bool) -> Void

        public init(
            freeSpace: @escaping () -> Int64, canHear: @escaping () async -> Bool,
            microphoneAccess: @escaping () -> MicrophoneAccess, askForMicrophone: @escaping () async -> Bool,
            keepAwake: @escaping (Bool) -> Void
        ) {
            self.freeSpace = freeSpace
            self.canHear = canHear
            self.microphoneAccess = microphoneAccess
            self.askForMicrophone = askForMicrophone
            self.keepAwake = keepAwake
        }
    }

    public typealias TurnMaker = (_ me: [TimedWord], _ them: [TimedWord], _ leftOut: [LeftOut]) -> [Turn]

    private static let leastFree: Int64 = 2_000_000_000
    /// In dBFS. Both sides below this for `quietLimit` ends a forgotten meeting.
    private static let quiet: Float = -45
    private static let quietLimit = Duration.seconds(15 * 60)
    /// The others at or below this are completely silent, as a blocked tap is.
    private static let nothing: Float = -90
    private static let checkAfter = Duration.seconds(30)
    /// A track whose loudest sample is no more than this holds no sound.
    private static let emptyPeak: Float = 0.001

    /// The one being recorded.
    private struct Current {
        let id: UUID
        /// Time since it started.
        let elapsed: () -> Duration
        var lastSound = Duration.zero
        var hasHeardThem = false
        var isChecked: Bool
        var isMicrophoneRefused: Bool
        var leftOutFrom: Double?
        var unwritten: Set<Side> = []
        var seconds: Double { elapsed() / .seconds(1) }
    }

    private let folder: URL
    private let library: Library
    private let store: any LibraryStore
    private let recorder: any MeetingRecording
    private let transcriber: any LongTranscribing
    private let turns: TurnMaker
    private let queue: (@escaping @MainActor () async -> Void) -> Void
    private let clock: any Clock<Duration>
    /// Starts counting the clock's time.
    private let stopwatch: () -> () -> Duration
    private let mac: MacFacts
    private let microphoneUID: () -> String?

    private var current: Current?
    private var ticking: Task<Void, Never>?
    private var isBusy = false
    private var isQuitting = false
    private var stopAskedFor: StopReason?
    private var isDictating = false
    /// How often the Mac has woken, which can happen before a meeting stopped by its sleep is closed.
    private var wakes = 0
    /// What the pill says when no dictation is running.
    private var notice: MeetingNotice?
    private var queued: Set<UUID> = []
    private var transcribing: [UUID: Task<Void, Never>] = [:]

    public var isRecording: Bool { current != nil }
    /// Told with a meeting's words, which aren't kept, right after its text is written.
    public var onTranscribed: ((_ id: UUID, _ me: [TimedWord], _ them: [TimedWord], _ before: [Turn]) -> Void)?

    /// `queue` runs a transcript once a model is there, one at a time.
    public init(
        folder: URL, library: Library, store: any LibraryStore, recorder: any MeetingRecording,
        transcriber: any LongTranscribing, turns: @escaping TurnMaker,
        queue: @escaping (@escaping @MainActor () async -> Void) -> Void, clock: some Clock<Duration>, mac: MacFacts,
        microphoneUID: @escaping () -> String?
    ) {
        self.folder = folder
        self.library = library
        self.store = store
        self.recorder = recorder
        self.transcriber = transcriber
        self.turns = turns
        self.queue = queue
        self.clock = clock
        stopwatch = { Self.stopwatch(clock) }
        self.mac = mac
        self.microphoneUID = microphoneUID
    }

    // MARK: Recording

    /// The meeting is there, and can be stopped, as soon as its recording is asked for: opening the Mac's sound and
    /// checking it can each take as long as macOS's question is open.
    public func start() async {
        guard current == nil, !isBusy, !isQuitting else { return }
        isBusy = true
        stopAskedFor = nil
        guard mac.freeSpace() >= Self.leastFree else {
            isBusy = false
            return say(.lowDisk)
        }
        var access = mac.microphoneAccess()
        if access == .notAsked { access = await mac.askForMicrophone() ? .allowed : .refused }
        // Stopped during that question: the microphone never opens. Nothing waits between here and its opening.
        guard stopAskedFor == nil else { return isBusy = false }

        // macOS gives no error when it blocks the Mac's sound, so the first meeting looks as it starts.
        let isFirst = library.meetings.isEmpty
        let id = UUID(), place = folder(id)
        do {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            var root = folder, values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        } catch {
            isBusy = false
            return say(.nothingToRecord)
        }
        let now = Date()
        let meeting = Meeting(
            id: id, name: Self.name(now), startedAt: now, seconds: 0, hasVideo: false, missing: [], stopReason: nil,
            state: .waiting, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
        library.meetings.insert(meeting, at: 0)
        save(meeting)
        current = Current(
            id: id, elapsed: stopwatch(), isChecked: isFirst, isMicrophoneRefused: access == .refused)
        isBusy = false
        notice = access == .refused ? .noMicrophone : nil
        mac.keepAwake(true)
        library.live = LiveMeeting(isRecording: true, elapsed: 0, me: [], them: [], notice: nil)
        // The recorder knows already.
        if isDictating { current?.leftOutFrom = 0 }
        show()
        ticking = Task { [weak self, clock] in
            while !Task.isCancelled {
                try? await clock.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                self?.look()
            }
        }

        listen()
        let sides = await recorder.start(in: place, microphoneUID: microphoneUID())
        // Stopped meanwhile, which `stop` has seen to.
        guard current?.id == id else { return }
        guard !sides.isEmpty else { return await endWithNothingLeft(id) }
        if notice == nil {
            notice = !sides.contains(.them) ? .lost(.them) : !sides.contains(.me) ? .lost(.me) : nil
            show()
        }
        guard isFirst, !(await mac.canHear()), current?.id == id else { return }
        await blocked(id)
    }

    /// The Mac's sound is blocked. With the microphone refused too, both tracks would be silence.
    private func blocked(_ id: UUID) async {
        // Once the others were heard it isn't blocked, whatever a check of under a second says.
        guard let recording = current, recording.id == id, !recording.hasHeardThem else { return }
        guard recording.isMicrophoneRefused else {
            notice = .blocked
            return show()
        }
        _ = await recorder.stop()
        guard let after = current, after.id == id else { return }
        // Heard while it was closing: then it is a meeting, and kept.
        if after.hasHeardThem { await stop(.user) } else { discard(id) }
    }

    /// Neither side is left. What was recorded before that is kept like any meeting.
    private func endWithNothingLeft(_ id: UUID) async {
        let recorded = await recorder.stop()
        guard current?.id == id else { return }
        guard recorded > 0 else { return discard(id) }
        await stop(.user)
        say(.nothingToRecord)
    }

    /// Nothing could be recorded, so there is no meeting.
    private func discard(_ id: UUID) {
        ticking?.cancel()
        current = nil
        mac.keepAwake(false)
        library.meetings.removeAll { $0.id == id }
        try? store.deleteMeeting(id)
        try? FileManager.default.removeItem(at: folder(id))
        say(.nothingToRecord)
    }

    /// For Quit. False when there is no meeting to stop or to close, so the app can quit at once. Otherwise `done` is
    /// called once it is saved.
    public func saveBeforeQuitting(then done: @escaping () -> Void) -> Bool {
        isQuitting = true
        guard current != nil || isBusy else { return false }
        Task {
            await stop(.quit)
            // A stop or a start that was already on its way.
            while isBusy { try? await Task.sleep(for: .milliseconds(20)) }
            done()
        }
        return true
    }

    public func stop(_ reason: StopReason) async {
        guard let recording = current else {
            // Asked for before there is anything to stop: it then never starts.
            if isBusy { stopAskedFor = reason }
            return
        }
        ticking?.cancel()
        current = nil
        isBusy = true
        let wakesBefore = wakes
        let length = recording.seconds
        mac.keepAwake(false)
        let seconds = await recorder.stop()
        change(recording.id) { meeting in
            if let from = recording.leftOutFrom { meeting.leftOut.append(LeftOut(start: from, end: length)) }
            meeting.stopReason = reason
            meeting.seconds = seconds
            meeting.gaps = recorder.gaps
            meeting.notWritten.formUnion(recorder.notWritten)
        }
        isBusy = false
        library.live =
            reason == .user
            ? nil : LiveMeeting(isRecording: false, elapsed: length, me: [], them: [], notice: .stopped(reason))
        // After sleep it waits for `woke`, and after a quit for the next start.
        if reason != .quit, !isQuitting, reason != .sleep || wakes != wakesBefore { transcribe(recording.id) }
    }

    /// While on, the user's voice is left out: what they dictate doesn't end up in the meeting.
    public func dictating(_ on: Bool) {
        guard on != isDictating else { return }
        isDictating = on
        // The recorder is always told: a meeting that is still starting already has its microphone open.
        guard current != nil else { return recorder.leaveOutMicrophone(on) }
        leaveOut(on)
        show()
    }

    public func dismissNotice() {
        if current == nil {
            library.live = nil
        } else {
            notice = nil
            show()
        }
    }

    private func leaveOut(_ on: Bool) {
        recorder.leaveOutMicrophone(on)
        guard let recording = current else { return }
        if on {
            current?.leftOutFrom = recording.seconds
        } else if let from = recording.leftOutFrom {
            current?.leftOutFrom = nil
            change(recording.id) { $0.leftOut.append(LeftOut(start: from, end: recording.seconds)) }
        }
    }

    private func listen() {
        recorder.onWriteFailed = { [weak self] side in self?.couldNotWrite(side) }
        recorder.onLevels = { [weak self] me, them in self?.heard(me, them) }
        recorder.onSideLost = { [weak self] side in
            // A side that isn't being saved anyway keeps saying that.
            guard let self, let current, !current.unwritten.contains(side) else { return }
            notice = .lost(side)
            show()
        }
        recorder.onSideBack = { [weak self] side in
            guard let self, notice == .lost(side) else { return }
            notice = current?.unwritten.first.map { .cannotSave($0) }
            show()
        }
    }

    /// The file of a side can't be written: said at once, and noted. With neither side left, the meeting ends.
    private func couldNotWrite(_ side: Side) {
        guard let recording = current else { return }
        current?.unwritten.insert(side)
        change(recording.id) { $0.notWritten.insert(side) }
        notice = .cannotSave(side)
        show()
        if current?.unwritten.count == 2 { Task { await stop(.writeFailed) } }
    }

    private func heard(_ me: Float, _ them: Float) {
        guard let recording = current, var live = library.live else { return }
        if me > Self.quiet || them > Self.quiet { current?.lastSound = recording.elapsed() }
        if them > Self.nothing {
            current?.hasHeardThem = true
            if notice == .noSoundYet { notice = nil }
        }
        live.me = (live.me + [Self.height(me)]).suffix(58)
        live.them = (live.them + [Self.height(them)]).suffix(58)
        library.live = live
        show()
    }

    /// Once a second.
    private func look() {
        guard let recording = current else { return }
        let now = recording.elapsed()
        library.live?.elapsed = recording.seconds
        if mac.freeSpace() < Self.leastFree {
            Task { await stop(.diskFull) }
        } else if now - recording.lastSound >= Self.quietLimit {
            Task { await stop(.silence) }
        } else if !recording.isChecked, !recording.hasHeardThem, now >= Self.checkAfter {
            current?.isChecked = true
            Task {
                let passes = await mac.canHear()
                guard current?.id == recording.id, current?.hasHeardThem == false else { return }
                guard passes else { return await blocked(recording.id) }
                notice = .noSoundYet
                show()
            }
        }
    }

    private func show() {
        guard let recording = current else { return }
        library.live?.notice = recording.leftOutFrom != nil ? .voiceLeftOut : notice
    }

    private func say(_ problem: MeetingNotice) {
        library.live = LiveMeeting(isRecording: false, elapsed: 0, me: [], them: [], notice: problem)
    }

    // MARK: Afterwards

    /// Call once at launch. Finds every meeting, also one that only its folder knows about, and goes on with what
    /// wasn't finished. A recording that was cut off, or a transcript that was, is tried once by itself: it may be
    /// what made the app quit.
    public func recover() {
        let rows = (try? store.meetings()) ?? []
        var found = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            // The folder is written first, so it is never behind the database.
            guard let id = UUID(uuidString: name) else { continue }
            if let meeting = written(id) ?? (found[id] == nil ? unnoted(id) : nil) { found[id] = meeting }
        }
        library.meetings = found.values.sorted { $0.startedAt > $1.startedAt }
        for meeting in library.meetings where meeting.id != current?.id {
            if rows.first(where: { $0.id == meeting.id }) != meeting { save(meeting) }
            var isCutOff = meeting.stopReason == nil
            if case .working = meeting.state { isCutOff = true }
            if isCutOff {
                change(meeting.id) {
                    $0.stopReason = $0.stopReason ?? .crash
                    $0.state = $0.triedByItself ? .failed("The transcript didn't finish. Try again.") : .waiting
                }
                guard !meeting.triedByItself else { continue }
                // Saved before the attempt, so an attempt that ends the app is not made again.
                change(meeting.id) { $0.triedByItself = true }
                transcribe(meeting.id)
            } else if meeting.state == .waiting {
                transcribe(meeting.id)
            }
        }
    }

    /// After the Mac has slept.
    public func woke() {
        wakes += 1
        // One without a stop reason is still being closed, and will be seen to by `stop`.
        for meeting in library.meetings where meeting.state == .waiting && meeting.stopReason != nil {
            transcribe(meeting.id)
        }
    }

    public func rename(_ id: UUID, to name: String) { change(id) { $0.name = name } }

    public func transcribeAgain(_ id: UUID) {
        guard id != current?.id, !queued.contains(id) else { return }
        change(id) { $0.state = .waiting }
        transcribe(id)
    }

    /// Takes the names that were only guessed out of every meeting: of one person, or with nil of anyone. Names that
    /// were given or confirmed stay. The notes beside a recording are written too, as the next start trusts them.
    public func forgetGuesses(of person: UUID?) {
        func goes(_ name: SpeakerName) -> Bool { name.isGuess && (person == nil || name.person == person) }
        for meeting in library.meetings where meeting.speakers.values.contains(where: goes) {
            change(meeting.id) { $0.speakers = $0.speakers.filter { !goes($0.value) } }
        }
    }

    /// The recording and its text. Not the one being recorded.
    public func delete(_ id: UUID) {
        guard id != current?.id else { return }
        transcribing[id]?.cancel()
        library.meetings.removeAll { $0.id == id }
        try? store.deleteMeeting(id)
        try? FileManager.default.removeItem(at: folder(id))
    }

    private func transcribe(_ id: UUID) {
        guard queued.insert(id).inserted else { return }
        queue { [weak self] in
            guard let self else { return }
            let work = Task { await self.write(id) }
            transcribing[id] = work
            await work.value
            transcribing[id] = nil
            queued.remove(id)
        }
    }

    private func write(_ id: UUID) async {
        guard let meeting = library.meetings.first(where: { $0.id == id }) else { return }
        // A side that once held sound and has no file now: the text made from it can't be made again, so it stays.
        let gone = [(Side.me, meeting.peaksMe), (.them, meeting.peaksThem)].map { side, peaks in
            (held: (peaks.max() ?? 0) > Self.emptyPeak,
             isMissing: !FileManager.default.fileExists(atPath: track(side, of: id).path))
        }
        if gone.contains(where: { $0.held && $0.isMissing }) || gone.allSatisfy(\.isMissing) {
            // With text, it stays done: a failed one shows neither the text nor Copy and Save.
            return change(id) {
                $0.isRecordingGone = true
                $0.state = $0.turns.isEmpty ? .failed("The recording is gone.") : .done
            }
        }
        change(id) {
            $0.isRecordingGone = false
            $0.state = .working(0)
        }
        do {
            let me = try await read(.me, of: id), them = try await read(.them, of: id)
            var before: [Turn] = []
            change(id) { meeting in
                before = meeting.turns
                meeting.missing = Set(
                    [(Side.me, me), (.them, them)].filter { ($0.1.peaks.max() ?? 0) <= Self.emptyPeak }.map(\.0))
                // A recording that was cut off never said how long it is.
                if meeting.seconds == 0 { meeting.seconds = max(me.seconds, them.seconds) }
                meeting.peaksMe = me.peaks
                meeting.peaksThem = them.peaks
                meeting.turns = turns(me.words, them.words, meeting.leftOut)
                meeting.state = .done
            }
            onTranscribed?(id, me.words, them.words, before)
        } catch {
            change(id) { $0.state = .failed("Couldn't transcribe this meeting.") }
        }
    }

    /// Both sides' words with their times again, for a meeting made before speakers were told apart.
    public func words(of id: UUID) async throws -> (me: [TimedWord], them: [TimedWord]) {
        (try await read(.me, of: id).words, try await read(.them, of: id).words)
    }

    /// A side that was never recorded, or holds no sound, is empty rather than a failure.
    private func read(_ side: Side, of id: UUID) async throws -> LongText {
        let url = track(side, of: id)
        let empty = LongText(words: [], seconds: 0, peaks: [], hasGap: false)
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }
        let before = side == .me ? 0.0 : 0.5
        do {
            return try await transcriber.transcribe(url) { [weak self] done in
                Task { @MainActor in self?.progressed(id, before + done / 2) }
            }
        } catch MediaError.noSound, MediaError.missing {
            return empty
        }
    }

    /// Shown only, not saved.
    private func progressed(_ id: UUID, _ done: Double) {
        guard let i = library.meetings.firstIndex(where: { $0.id == id }),
            case .working(let before) = library.meetings[i].state, done > before
        else { return }
        library.meetings[i].state = .working(done)
    }

    // MARK: Saving

    private func folder(_ id: UUID) -> URL { folder.appending(path: id.uuidString) }

    public func track(_ side: Side, of id: UUID) -> URL { folder(id).appending(path: "\(side.rawValue).mov") }

    /// Tracks with no readable `meeting.json` beside them: listed by when the first of them was made.
    private func unnoted(_ id: UUID) -> Meeting? {
        let made = [Side.me, .them].compactMap {
            try? track($0, of: id).resourceValues(forKeys: [.creationDateKey]).creationDate
        }
        guard let started = made.min() else { return nil }
        return Meeting(
            id: id, name: Self.name(started), startedAt: started, seconds: 0, hasVideo: false, missing: [],
            stopReason: nil, state: .waiting, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
    }

    private func written(_ id: UUID) -> Meeting? {
        (try? Data(contentsOf: folder(id).appending(path: "meeting.json")))
            .flatMap { try? JSONDecoder().decode(Meeting.self, from: $0) }
    }

    /// For the speakers: a meeting is only ever changed and written here.
    public func update(_ id: UUID, _ edit: (inout Meeting) -> Void) { change(id, edit) }

    private func change(_ id: UUID, _ edit: (inout Meeting) -> Void) {
        guard let i = library.meetings.firstIndex(where: { $0.id == id }) else { return }
        edit(&library.meetings[i])
        save(library.meetings[i])
    }

    private func save(_ meeting: Meeting) {
        try? JSONEncoder().encode(meeting).write(
            to: folder(meeting.id).appending(path: "meeting.json"), options: .atomic)
        try? store.save(meeting)
    }

    // MARK: Small things

    /// "Meeting, 24 December at 10:04", in the Mac's language and clock.
    private static func name(_ date: Date) -> String {
        "Meeting, \(date.formatted(.dateTime.day().month(.wide))) at \(date.formatted(.dateTime.hour().minute()))"
    }

    /// The wave's height, 0...1, as in the dictation pill.
    private static func height(_ level: Float) -> Float { min(max((level + 55) / 45, 0), 1) }

    private static func stopwatch(_ clock: some Clock<Duration>) -> () -> Duration {
        let began = clock.now
        return { began.duration(to: clock.now) }
    }
}
