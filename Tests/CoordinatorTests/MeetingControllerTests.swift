import Contracts
import Foundation
import OSLog
import Platform
import Testing
import os

@testable import Coordinator

/// Time that moves only when a test says so.
final class Ticks: Clock, Sendable {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by d: Duration) -> Instant { Instant(offset: offset + d) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UUID: (until: Instant, wake: CheckedContinuation<Void, any Error>)] = [:]
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    var now: Instant { state.withLock { $0.now } }
    var minimumResolution: Duration { .zero }
    var hasSleepers: Bool { state.withLockUnchecked { !$0.sleepers.isEmpty } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                let isDue = state.withLockUnchecked { s in
                    if deadline <= s.now || Task.isCancelled { return true }
                    s.sleepers[id] = (deadline, c)
                    return false
                }
                if isDue { c.resume() }
            }
        } onCancel: {
            state.withLockUnchecked { $0.sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    func advance(by d: Duration) {
        let due = state.withLockUnchecked { s in
            s.now = s.now.advanced(by: d)
            let due = s.sleepers.filter { $0.value.until <= s.now }
            for id in due.keys { s.sleepers.removeValue(forKey: id) }
            return due.values.map(\.wake)
        }
        for wake in due { wake.resume() }
    }
}

/// Writes a small stand-in for each track it starts, so tests can see that recordings stay.
@MainActor private final class FakeRecorder: MeetingRecording {
    var onLevels: ((Float, Float) -> Void)?
    var onSideLost: ((Side) -> Void)?
    var onSideBack: ((Side) -> Void)?
    var onWriteFailed: ((Side) -> Void)?
    var gaps: [Side: Int] = [:]
    var notWritten: Set<Side> = []
    var starts: Set<Side> = [.me, .them]
    var seconds = 60.0
    private(set) var folder: URL?
    private(set) var microphone: String?
    private(set) var isRecording = false
    private(set) var leftOut: [Bool] = []
    /// What had been left out by the time the recording was asked to start.
    private(set) var leftOutAtStart: [Bool] = []
    private(set) var stops = 0
    /// While true, `start` doesn't return, as while macOS asks its question.
    var isAsking = false
    /// While true, `stop` doesn't return, as while the files are being closed.
    var isClosing = false
    /// With no side left when the start is done, what was recorded before that.
    var held = 0.0

    func start(in folder: URL, microphoneUID: String?) async -> Set<Side> {
        leftOutAtStart = leftOut
        self.folder = folder
        microphone = microphoneUID
        for side in starts { try? Data("sound".utf8).write(to: folder.appending(path: "\(side.rawValue).mov")) }
        isRecording = !starts.isEmpty
        while isAsking { try? await Task.sleep(for: .milliseconds(2)) }
        return starts
    }
    func leaveOutMicrophone(_ on: Bool) { leftOut.append(on) }
    func stop() async -> Double {
        stops += 1
        isRecording = false
        while isClosing { try? await Task.sleep(for: .milliseconds(2)) }
        return starts.isEmpty ? held : seconds
    }
}

/// Answers each track with what the test set for it.
private actor FakeTranscriber: LongTranscribing {
    var answers: [String: Result<LongText, any Error>] = [:]
    private(set) var asked: [String] = []
    func set(_ side: Side, _ words: String, peak: Float = 0.5) {
        let timed = words.split(separator: " ").enumerated().map {
            TimedWord(text: String($0.element), start: Double($0.offset), end: Double($0.offset) + 0.5)
        }
        answers["\(side.rawValue).mov"] = .success(LongText(words: timed, seconds: 60, peaks: [0, peak], hasGap: false))
    }
    func fail(_ side: Side, _ error: any Error) { answers["\(side.rawValue).mov"] = .failure(error) }
    func transcribe(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LongText {
        asked.append(url.lastPathComponent)
        progress(0.5)
        return try (answers[url.lastPathComponent] ?? .success(LongText(words: [], seconds: 60, peaks: [0.5], hasGap: false))).get()
    }
}

private final class FakeStore: LibraryStore {
    private let saved = OSAllocatedUnfairLock(initialState: [UUID: Meeting]())
    var all: [Meeting] { saved.withLock { Array($0.values) } }
    func files() throws -> [FileText] { [] }
    func fileIDs() throws -> Set<UUID> { [] }
    func save(_ f: FileText) throws {}
    func deleteFile(_ id: UUID) throws {}
    func meetings() throws -> [Meeting] { all.sorted { $0.startedAt > $1.startedAt } }
    /// As after a database that was lost.
    func remove() { saved.withLock { $0 = [:] } }
    func save(_ m: Meeting) throws { saved.withLock { $0[m.id] = m } }
    func deleteMeeting(_ id: UUID) throws { _ = saved.withLock { $0.removeValue(forKey: id) } }
}

/// Writes a small stand-in for the film.
@MainActor private final class FakeFilm: ScreenRecording {
    var onFailed: (() -> Void)?
    var onBlack: ((FilmBlack?) -> Void)?
    var onPicture: (() -> Void)?
    /// What it was asked to film: at its start, and every choice after.
    private(set) var asked: [FilmChoice?] = []
    var startError: (any Error)?
    /// While true, `start` doesn't return: no picture yet.
    var isStarting = false
    /// While true, `stop` doesn't return, as while the file is being closed.
    var isClosing = false
    private(set) var url: URL?
    private(set) var holds: [Bool] = []
    private(set) var stops = 0
    private(set) var isRunning = false

    func start(to url: URL, filming choice: FilmChoice?) async throws {
        asked.append(choice)
        self.url = url
        while isStarting && stops == 0 { try? await Task.sleep(for: .milliseconds(2)) }
        if let startError { throw startError }
        if stops > 0 { throw CancellationError() }
        try Data("film".utf8).write(to: url)
        isRunning = true
    }
    func choose(_ choice: FilmChoice) { asked.append(choice) }
    func hold(_ on: Bool) { holds.append(on) }
    func grow(to bytes: Int) {
        if let url { try? Data(count: bytes).write(to: url) }
    }
    func stop() async {
        stops += 1
        isRunning = false
        while isClosing { try? await Task.sleep(for: .milliseconds(2)) }
    }
}

/// What the app tells the controller about the Mac.
@MainActor private final class Mac {
    var free: Int64 = 100_000_000_000
    /// Instead of `free`, where what is left depends on what has been written.
    var freeNow: (() -> Int64)?
    var canHear = true
    var checks = 0
    var microphone = MicrophoneAccess.allowed
    var asks = 0
    /// While true, macOS's microphone question stays open.
    var isAskingForMicrophone = false
    /// While true, the sound check waits, as while macOS asks its question.
    var isCheckingSound = false
    var allowsWhenAsked = true
    var awake: [Bool] = []
}

@MainActor @Suite struct MeetingControllerTests {
    @MainActor private final class World {
        let library = Library()
        let store = FakeStore()
        let recorder = FakeRecorder()
        let transcriber = FakeTranscriber()
        let clock = Ticks()
        let mac = Mac()
        let folder: URL
        /// Transcripts wait here while there is no model.
        var hasModel = true
        var queued: [@MainActor () async -> Void] = []
        var made: [(me: [String], them: [String], leftOut: [LeftOut])] = []
        private(set) lazy var meetings = makeController()
        /// The switch in Settings.
        var screenOn = false
        /// Whether macOS allows the screen to be seen.
        var screenAllowed = true
        /// What can be filmed just now.
        var sight = FilmSight()
        /// While true, looking at what can be filmed doesn't end, as macOS takes its time.
        var isLooking = false
        var rememberedApp: FilmedApp?
        /// Every time something was remembered.
        var remembered: [FilmedApp?] = []
        /// One for every meeting that asked for a film.
        var films: [FakeFilm] = []
        /// Sets up the next one.
        var nextFilm: (FakeFilm) -> Void = { _ in }
        /// The app keeps its controller, so the tests keep theirs.
        private var restarted: [MeetingController] = []
        /// What the app does at its next start.
        func nextStart() {
            library.meetings = []
            restarted.append(makeController())
            restarted.last?.recover()
        }

        init() {
            folder = URL.temporaryDirectory.appending(path: "uxie-meetings-\(UUID().uuidString)")
        }

        func makeController() -> MeetingController {
            MeetingController(
                folder: folder, library: library, store: store, recorder: recorder, transcriber: transcriber,
                turns: { [weak self] me, them, leftOut in
                    self?.made.append((me.map(\.text), them.map(\.text), leftOut))
                    return (me.isEmpty ? [] : [Turn(side: .me, start: 0, text: me.map(\.text).joined(separator: " "))])
                        + (them.isEmpty ? [] : [Turn(side: .them, start: 1, text: them.map(\.text).joined(separator: " "))])
                },
                queue: { [weak self] work in
                    if self?.hasModel == true { Task { await work() } } else { self?.queued.append(work) }
                },
                clock: clock,
                mac: MeetingController.MacFacts(
                    freeSpace: { [mac] in mac.freeNow?() ?? mac.free },
                    canHear: { [mac] in
                        mac.checks += 1
                        while mac.isCheckingSound { try? await Task.sleep(for: .milliseconds(2)) }
                        return mac.canHear
                    },
                    microphoneAccess: { [mac] in mac.microphone },
                    askForMicrophone: { [mac] in
                        mac.asks += 1
                        while mac.isAskingForMicrophone { try? await Task.sleep(for: .milliseconds(2)) }
                        mac.microphone = mac.allowsWhenAsked ? .allowed : .refused
                        return mac.allowsWhenAsked
                    },
                    keepAwake: { [mac] in mac.awake.append($0) }),
                microphoneUID: { "usb" },
                screen: MeetingController.Screen(
                    isOn: { [weak self] in self?.screenOn == true },
                    isAllowed: { [weak self] in self?.screenAllowed == true },
                    look: { [weak self] in
                        while self?.isLooking == true { try? await Task.sleep(for: .milliseconds(2)) }
                        return self?.sight ?? FilmSight()
                    },
                    remembered: { [weak self] in self?.rememberedApp },
                    remember: { [weak self] app in
                        self?.rememberedApp = app
                        self?.remembered.append(app)
                    },
                    make: { [weak self] in
                        let film = FakeFilm()
                        self?.nextFilm(film)
                        self?.films.append(film)
                        return film
                    }))
        }

        /// Starts a meeting with the switch on and waits until its film runs.
        func startFilmed() async {
            screenOn = true
            await meetings.start()
            await until("filming") { library.live?.filming == true }
        }
        var film: FakeFilm { films[films.count - 1] }

        func cleanUp() { try? FileManager.default.removeItem(at: folder) }

        var only: Meeting? { library.meetings.first }
        func files(_ id: UUID) -> Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: folder.appending(path: id.uuidString).path)) ?? [])
        }
        func onDisk(_ id: UUID) -> Meeting? {
            (try? Data(contentsOf: folder.appending(path: "\(id.uuidString)/meeting.json")))
                .flatMap { try? JSONDecoder().decode(Meeting.self, from: $0) }
        }
        func until(_ what: String, _ location: SourceLocation = #_sourceLocation, _ done: () async -> Bool) async {
            for _ in 0..<2000 {
                if await done() { return }
                try? await Task.sleep(for: .milliseconds(2))
            }
            Issue.record("never happened: \(what)", sourceLocation: location)
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
        /// A second at a time, as the controller watches.
        func pass(_ seconds: Int, me: Float = -20, them: Float = -20) async {
            for _ in 0..<seconds {
                recorder.onLevels?(me, them)
                await until("watching") { clock.hasSleepers || !meetings.isRecording }
                guard meetings.isRecording else { return }
                clock.advance(by: .seconds(1))
                await until("looked") { clock.hasSleepers || !meetings.isRecording }
            }
        }
        func done(_ id: UUID? = nil) async {
            await until("transcribed") { only?.state == .done }
        }
    }

    // MARK: Starting

    @Test func aRecordedMeetingIsSavedAndTranscribed() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.transcriber.set(.me, "hello there")
        await w.transcriber.set(.them, "good morning")
        await w.meetings.start()
        let id = try #require(w.only?.id)
        #expect(w.meetings.isRecording)
        #expect(w.library.live?.isRecording == true)
        #expect(w.recorder.microphone == "usb")
        // Written before anything can go wrong.
        #expect(w.onDisk(id)?.stopReason == nil)
        #expect(w.store.all.count == 1)

        await w.meetings.stop(.user)
        #expect(!w.meetings.isRecording)
        #expect(w.library.live == nil)
        await w.done()
        #expect(w.only?.stopReason == .user)
        #expect(w.only?.seconds == 60)
        #expect(w.only?.turns.map(\.text) == ["hello there", "good morning"])
        #expect(w.only?.missing == [])
        #expect(w.only?.peaksThem == [0, 0.5])
        #expect(w.onDisk(id) == w.only)
        #expect(w.store.all == [w.only])
        #expect(w.files(id) == ["me.mov", "them.mov", "meeting.json"])
    }

    @Test func theNameSaysWhen() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        let started = try #require(w.only?.startedAt)
        let day = started.formatted(.dateTime.day().month(.wide)), time = started.formatted(.dateTime.hour().minute())
        #expect(w.only?.name == "Meeting, \(day) at \(time)")
        w.meetings.rename(try #require(w.only?.id), to: "Weekly call")
        #expect(w.only?.name == "Weekly call")
        #expect(w.store.all.first?.name == "Weekly call")
        #expect(w.onDisk(try #require(w.only?.id))?.name == "Weekly call")
    }

    @Test func theLevelsAndTheTimeAreShown() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.onLevels?(-10, -100)
        #expect(w.library.live?.me == [1])
        #expect(w.library.live?.them == [0])
        for _ in 0..<70 { w.recorder.onLevels?(-32.5, -32.5) }
        #expect(w.library.live?.me.count == 58)
        #expect(w.library.live?.me.last == 0.5)
        await w.pass(3)
        #expect(w.library.live?.elapsed == 3)
    }

    /// The page that asked for it puts it in the folder on show: as soon as the meeting is listed, also while
    /// macOS asks or the sound opens. One that doesn't start tells nothing.
    @Test func aMeetingSaysItsIdOnceItIsListed() async {
        let w = World()
        var made: [(id: UUID, isListed: Bool)] = []
        w.mac.isCheckingSound = true
        let starting = Task { await w.meetings.start { id in made.append((id, w.library.meetings.contains { $0.id == id })) } }
        await w.until("listed") { !made.isEmpty }
        #expect(made.map(\.id) == w.library.meetings.map(\.id) && made.first?.isListed == true)
        w.mac.isCheckingSound = false
        await starting.value
        #expect(made.count == 1)

        let short = World()
        short.mac.free = 1
        await short.meetings.start { made.append(($0, false)) }
        #expect(made.count == 1)
    }

    @Test func under2GBNeverStarts() async {
        let w = World()
        defer { w.cleanUp() }
        w.mac.free = 1_999_000_000
        await w.meetings.start()
        #expect(!w.meetings.isRecording)
        #expect(w.library.live?.notice == .lowDisk)
        #expect(w.library.meetings.isEmpty)
        #expect(!w.recorder.isRecording)
        w.meetings.dismissNotice()
        #expect(w.library.live == nil)
    }

    @Test func aRefusedMicrophoneIsAskedForOrNamed() async {
        let asked = World()
        defer { asked.cleanUp() }
        asked.mac.microphone = .notAsked
        await asked.meetings.start()
        #expect(asked.mac.asks == 1)
        #expect(asked.meetings.isRecording)
        #expect(asked.library.live?.notice == nil)

        let refused = World()
        defer { refused.cleanUp() }
        refused.mac.microphone = .refused
        refused.recorder.starts = [.them]
        await refused.meetings.start()
        #expect(refused.mac.asks == 0)
        #expect(refused.meetings.isRecording)
        #expect(refused.library.live?.notice == .noMicrophone)
    }

    @Test func neitherSideNeverStarts() async {
        let w = World()
        defer { w.cleanUp() }
        w.recorder.starts = []
        await w.meetings.start()
        #expect(!w.meetings.isRecording)
        #expect(w.library.live?.notice == .nothingToRecord)
        #expect(w.library.meetings.isEmpty)
        #expect(w.store.all.isEmpty)
        #expect((try? FileManager.default.contentsOfDirectory(atPath: w.folder.path)) == [])
        #expect(w.mac.awake.last != true)
    }

    @Test func oneSideMissingStillRecords() async {
        let w = World()
        defer { w.cleanUp() }
        w.recorder.starts = [.me]
        await w.transcriber.set(.me, "only me")
        await w.meetings.start()
        #expect(w.meetings.isRecording)
        #expect(w.library.live?.notice == .lost(.them))
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.missing == [.them])
    }

    @Test func aSideIsMissingByWhatItsTrackHolds() async {
        let w = World()
        defer { w.cleanUp() }
        await w.transcriber.set(.me, "hello")
        await w.transcriber.set(.them, "", peak: 0)
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.missing == [.them])
    }

    @Test func twoSilentTracksAreMarked() async {
        let w = World()
        defer { w.cleanUp() }
        await w.transcriber.set(.me, "", peak: 0)
        await w.transcriber.set(.them, "", peak: 0.000_5)
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.missing == [.me, .them])
        #expect(w.only?.turns == [])
    }

    // MARK: The sound check

    @Test func theFirstMeetingRunsTheSoundCheck() async {
        let w = World()
        defer { w.cleanUp() }
        w.mac.canHear = false
        await w.meetings.start()
        #expect(w.mac.checks == 1)
        // It records all the same.
        #expect(w.meetings.isRecording)
        #expect(w.library.live?.notice == .blocked)
        await w.meetings.stop(.user)
        await w.done()

        w.mac.canHear = true
        await w.meetings.start()
        #expect(w.mac.checks == 1)
    }

    @Test(arguments: [true, false]) func thirtySilentSecondsRunItInEveryMeeting(passes: Bool) async throws {
        let w = World()
        defer { w.cleanUp() }
        try w.store.save(Meeting.made(name: "Earlier"))
        w.meetings.recover()
        w.mac.canHear = passes
        await w.meetings.start()
        #expect(w.mac.checks == 0)
        await w.pass(29, them: -120)
        #expect(w.mac.checks == 0)
        await w.pass(1, them: -120)
        await w.until("checked") { w.mac.checks == 1 }
        await w.until("said") { w.library.live?.notice == (passes ? .noSoundYet : .blocked) }
        await w.pass(40, them: -120)
        #expect(w.mac.checks == 1)
        if passes {
            await w.pass(1, them: -30)
            #expect(w.library.live?.notice == nil)
        }
    }

    @Test func aSideThatStopsDeliveringIsNamedUntilItIsBack() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.onSideLost?(.me)
        #expect(w.library.live?.notice == .lost(.me))
        w.recorder.onSideBack?(.me)
        #expect(w.library.live?.notice == nil)
    }

    // MARK: Stopping

    @Test func onlyStopEndsIt() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.meetings.dictating(true)
        w.meetings.dictating(false)
        w.meetings.dismissNotice()
        await w.meetings.start()
        #expect(w.meetings.isRecording)
        #expect(w.library.meetings.count == 1)
    }

    @Test(arguments: [StopReason.diskFull, .sleep, .quit, .silence, .user])
    func theRecordingIsKeptHoweverItStops(reason: StopReason) async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        let id = try #require(w.only?.id)
        await w.meetings.stop(reason)
        #expect(!w.meetings.isRecording)
        #expect(!w.recorder.isRecording)
        #expect(w.only?.stopReason == reason)
        #expect(w.files(id).isSuperset(of: ["me.mov", "them.mov", "meeting.json"]))
        #expect(w.onDisk(id)?.stopReason == reason)
    }

    @Test func under2GBStopsAndKeeps() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.pass(5)
        w.mac.free = 1_000_000_000
        await w.pass(1)
        await w.until("stopped") { !w.meetings.isRecording }
        await w.done()
        #expect(w.only?.stopReason == .diskFull)
    }

    @Test func fifteenQuietMinutesOnBothSidesStop() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.pass(10)
        await w.pass(895, me: -50, them: -60)
        #expect(w.meetings.isRecording)
        await w.pass(10, me: -50, them: -60)
        await w.until("stopped") { w.only?.stopReason == .silence }
    }

    @Test(arguments: [(Float(-20), Float(-120)), (-60, -44)]) func oneSideTalkingKeepsItGoing(me: Float, them: Float) async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.pass(1_000, me: me, them: them)
        #expect(w.meetings.isRecording)
    }

    @Test func theMacStaysAwakeOnlyWhileRecording() async {
        let w = World()
        defer { w.cleanUp() }
        #expect(w.mac.awake.isEmpty)
        await w.meetings.start()
        #expect(w.mac.awake == [true])
        await w.meetings.stop(.user)
        #expect(w.mac.awake == [true, false])
    }

    @Test func aStopByItselfStaysOnScreen() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.silence)
        await w.done()
        await w.settle()
        #expect(w.library.live?.notice == .stopped(.silence))
        #expect(w.library.live?.isRecording == false)
        // Record again.
        await w.meetings.start()
        #expect(w.meetings.isRecording)
        #expect(w.library.live?.notice == nil)
        await w.meetings.stop(.diskFull)
        w.meetings.dismissNotice()
        #expect(w.library.live == nil)
    }

    @Test func sleepStopsAndKeeps() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.pass(5)
        await w.meetings.stop(.sleep)
        #expect(!w.recorder.isRecording && !w.meetings.isRecording)
        #expect(w.only?.stopReason == .sleep && w.only?.seconds == 60)
        #expect(w.files(w.only?.id ?? UUID()) == ["me.mov", "meeting.json", "them.mov"])
        #expect(w.library.live?.notice == .stopped(.sleep))
    }

    @Test func sleepIsTranscribedOnWaking() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.sleep)
        await w.settle()
        #expect(await w.transcriber.asked.isEmpty)
        #expect(w.only?.state == .waiting)
        w.meetings.woke()
        await w.done()
    }

    @Test func quitStopsAndKeeps() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.quit)
        await w.settle()
        #expect(await w.transcriber.asked.isEmpty)
        #expect(w.only?.state == .waiting)
        // At the next start.
        w.nextStart()
        await w.done()
    }

    // MARK: Dictation

    @Test func dictationIsLeftOut() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.pass(5)
        w.meetings.dictating(true)
        #expect(w.recorder.leftOut == [true])
        #expect(w.library.live?.notice == .voiceLeftOut)
        await w.pass(3)
        #expect(w.library.live?.notice == .voiceLeftOut)
        w.meetings.dictating(false)
        #expect(w.recorder.leftOut == [true, false])
        #expect(w.library.live?.notice == nil)
        #expect(w.only?.leftOut == [LeftOut(start: 5, end: 8)])
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.made.last?.leftOut == [LeftOut(start: 5, end: 8)])
    }

    @Test func aDictationStillRunningAtStopIsMarkedToTheEnd() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.pass(5)
        w.meetings.dictating(true)
        await w.pass(2)
        await w.meetings.stop(.user)
        #expect(w.only?.leftOut == [LeftOut(start: 5, end: 7)])
    }

    @Test func aMeetingStartedDuringADictationLeavesItOutFromTheStart() async {
        let w = World()
        defer { w.cleanUp() }
        w.meetings.dictating(true)
        await w.meetings.start()
        #expect(w.recorder.leftOut == [true])
        // Told before the microphone opens, not after: the start can take as long as a question is open.
        #expect(w.recorder.leftOutAtStart == [true])
        await w.pass(2)
        w.meetings.dictating(false)
        #expect(w.only?.leftOut == [LeftOut(start: 0, end: 2)])
    }

    @Test func aDictationWhileTheMeetingIsStillStartingIsLeftOut() async {
        let w = World()
        defer { w.cleanUp() }
        w.recorder.isAsking = true
        let meetings = w.meetings
        let starting = Task { await meetings.start() }
        await w.until("starting") { w.recorder.folder != nil }
        meetings.dictating(true)
        #expect(w.recorder.leftOut == [true])
        meetings.dictating(false)
        #expect(w.recorder.leftOut == [true, false])
        w.recorder.isAsking = false
        await starting.value
    }

    @Test func stopWhileStillStartingStopsTheRecorderAtOnce() async {
        let w = World()
        defer { w.cleanUp() }
        w.recorder.isAsking = true
        let meetings = w.meetings
        let starting = Task { await meetings.start() }
        await w.until("starting") { w.recorder.folder != nil }
        await meetings.stop(.user)
        #expect(w.recorder.stops == 1 && !w.recorder.isRecording)
        w.recorder.isAsking = false
        await starting.value
        #expect(!meetings.isRecording)
        #expect(w.only?.stopReason == .user)
        #expect(w.only?.seconds == 60)
    }

    /// Stopped before the microphone ever opened: it must not open afterwards.
    @Test func aStopBeforeTheRecordingBeginsMeansNoRecording() async {
        let w = World()
        defer { w.cleanUp() }
        w.mac.microphone = .notAsked
        w.mac.isAskingForMicrophone = true
        let meetings = w.meetings
        let starting = Task { await meetings.start() }
        await w.until("asked") { w.mac.asks == 1 }
        await meetings.stop(.user)
        w.mac.isAskingForMicrophone = false
        await starting.value
        #expect(w.recorder.folder == nil)
        #expect(!meetings.isRecording && w.library.meetings.isEmpty && w.library.live == nil)
        // The next one records.
        await meetings.start()
        #expect(meetings.isRecording)
    }

    // MARK: While starting

    /// The first meeting asks macOS's question. Nothing may wait for it: not the microphone, the pill or Stop.
    @Test func theFirstMeetingRecordsWhileTheSoundCheckWaits() async {
        let w = World()
        defer { w.cleanUp() }
        w.mac.isCheckingSound = true
        let meetings = w.meetings
        let starting = Task { await meetings.start() }
        await w.until("asked") { w.mac.checks == 1 }
        #expect(w.recorder.isRecording && meetings.isRecording)
        #expect(w.library.live?.isRecording == true)
        // A blocked tap gives silence.
        await w.pass(3, them: -160)
        #expect(w.library.live?.elapsed == 3)
        w.mac.canHear = false
        w.mac.isCheckingSound = false
        await starting.value
        #expect(w.library.live?.notice == .blocked)
        await meetings.stop(.user)
    }

    @Test func aMeetingIsShownAndStoppedWhileItsSoundIsStillOpening() async {
        let w = World()
        defer { w.cleanUp() }
        w.recorder.isAsking = true
        let meetings = w.meetings
        let starting = Task { await meetings.start() }
        await w.until("starting") { w.recorder.folder != nil }
        #expect(meetings.isRecording && w.library.live?.isRecording == true)
        #expect(w.library.meetings.count == 1)
        await meetings.stop(.user)
        #expect(!meetings.isRecording && w.only?.stopReason == .user && w.only?.seconds == 60)
        // The next one needn't wait for the first one's question.
        w.recorder.isAsking = false
        await starting.value
        #expect(w.library.meetings.count == 1 && !meetings.isRecording)
        await meetings.start()
        #expect(meetings.isRecording)
    }

    // MARK: Faults

    @Test func gapsMacOSLeftAreNotedInTheMeeting() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.gaps = [.me: 2, .them: 1]
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.gaps == [.me: 2, .them: 1])
        // And from the folder alone.
        w.store.remove()
        w.nextStart()
        #expect(w.only?.gaps == [.me: 2, .them: 1])
    }

    @Test func aSideThatCannotBeWrittenIsReported() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.onWriteFailed?(.them)
        #expect(w.library.live?.notice == .cannotSave(.them))
        #expect(w.only?.notWritten == [.them])
        // Its device coming back doesn't mend the file.
        w.recorder.onSideBack?(.them)
        #expect(w.library.live?.notice == .cannotSave(.them))
        // Nor does losing it and getting it back.
        w.recorder.onSideLost?(.them)
        #expect(w.library.live?.notice == .cannotSave(.them))
        w.recorder.onSideBack?(.them)
        #expect(w.library.live?.notice == .cannotSave(.them))
        // The other side's trouble passes, and this one is said again.
        w.recorder.onSideLost?(.me)
        #expect(w.library.live?.notice == .lost(.me))
        w.recorder.onSideBack?(.me)
        #expect(w.library.live?.notice == .cannotSave(.them))
        #expect(w.meetings.isRecording)
        w.recorder.notWritten = [.them]
        await w.meetings.stop(.user)
        #expect(w.only?.notWritten == [.them])
    }

    /// Nothing is being kept any more, so it doesn't go on as if it were.
    @Test func aMeetingWithNeitherSideWritableStops() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.onWriteFailed?(.them)
        w.recorder.onWriteFailed?(.me)
        await w.until("stopped") { !w.meetings.isRecording && w.only?.stopReason == .writeFailed }
        #expect(w.library.live?.notice == .stopped(.writeFailed))
    }

    @Test func aQuitStopsTheMeetingAndWaitsForIt() async {
        let w = World()
        defer { w.cleanUp() }
        #expect(!w.meetings.saveBeforeQuitting { Issue.record("there is no meeting") })
        let other = World()
        defer { other.cleanUp() }
        await other.meetings.start()
        other.recorder.isClosing = true
        var saved = false
        #expect(other.meetings.saveBeforeQuitting { saved = true })
        await other.until("closing") { other.recorder.stops == 1 }
        await other.settle()
        #expect(!saved, "the files are still being closed")
        other.recorder.isClosing = false
        await other.until("saved") { saved }
        #expect(other.only?.stopReason == .quit)
    }

    /// Quit straight after Stop: the meeting is over on screen while its files are still being closed.
    @Test func aQuitWaitsForAMeetingThatIsStillClosing() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.isClosing = true
        let meetings = w.meetings
        let stopping = Task { await meetings.stop(.user) }
        await w.until("closing") { w.recorder.stops == 1 }
        #expect(!meetings.isRecording)
        var saved = false
        #expect(meetings.saveBeforeQuitting { saved = true })
        await w.settle()
        #expect(!saved)
        w.recorder.isClosing = false
        await stopping.value
        await w.until("saved") { saved }
        #expect(w.only?.stopReason == .user)
        // The text is made at the next start, so the quit doesn't cut it off half way.
        #expect(await w.transcriber.asked.isEmpty)
    }

    @Test func noMeetingStartsWhileTheAppIsGoing() async {
        let w = World()
        defer { w.cleanUp() }
        _ = w.meetings.saveBeforeQuitting {}
        await w.meetings.start()
        #expect(!w.meetings.isRecording && w.library.meetings.isEmpty)
    }

    /// Forgetting someone takes their unconfirmed name out of the meetings and their notes, which the next start reads.
    @Test(arguments: [true, false]) func noGuessComesBackAfterARestart(everyone: Bool) async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        var meeting = try #require(w.only)
        let gone = UUID(), other = UUID()
        meeting.speakers = [
            1: SpeakerName(name: "Guessed Gone", person: gone, isGuess: true),
            2: SpeakerName(name: "Confirmed Gone", person: gone, isGuess: false),
            3: SpeakerName(name: "Guessed Other", person: other, isGuess: true),
        ]
        try JSONEncoder().encode(meeting).write(
            to: w.folder.appending(path: "\(meeting.id.uuidString)/meeting.json"), options: .atomic)
        try w.store.save(meeting)
        w.nextStart()

        w.meetings.forgetGuesses(of: everyone ? nil : gone)

        let left: Set<Int> = everyone ? [2] : [2, 3]
        #expect(Set(try #require(w.only).speakers.keys) == left)
        #expect(Set(try #require(w.onDisk(meeting.id)).speakers.keys) == left)
        w.nextStart()
        #expect(Set(try #require(w.only).speakers.keys) == left)
    }

    /// The Mac can wake before the files are closed. The text is still made, whichever comes first.
    @Test func wakingBeforeTheFilesAreClosedStillTranscribes() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.recorder.isClosing = true
        let meetings = w.meetings
        let stopping = Task { await meetings.stop(.sleep) }
        await w.until("closing") { w.recorder.stops == 1 }
        meetings.woke()
        await w.settle()
        #expect(await w.transcriber.asked.isEmpty)
        w.recorder.isClosing = false
        await stopping.value
        await w.done()
    }

    /// Deleted in the Finder, say. The text there was can't be made again, so it stays.
    @Test(arguments: [["me", "them"], ["them"], ["me"]]) func againWithTheRecordingGoneKeepsTheText(gone: [String]) async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.transcriber.set(.me, "hello there")
        await w.transcriber.set(.them, "good morning")
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        let before = try #require(w.only)
        #expect(before.turns.count == 2)
        await w.settle()
        for side in gone { try FileManager.default.removeItem(at: w.folder.appending(path: "\(before.id.uuidString)/\(side).mov")) }
        w.meetings.transcribeAgain(before.id)
        await w.until("said") { w.only?.isRecordingGone == true }
        // Done, so the page still shows it with Copy and Save.
        #expect(w.only?.state == .done)
        #expect(w.only?.turns == before.turns)
        // Still said after the next start.
        w.nextStart()
        #expect(w.only?.isRecordingGone == true && w.only?.turns == before.turns)
        #expect(w.only?.peaksMe == before.peaksMe && w.only?.peaksThem == before.peaksThem)
    }

    @Test func aGoneRecordingIsKnownAfterARestart() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.transcriber.set(.me, "hello there")
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        await w.settle()
        let before = try #require(w.only)
        for side in ["me", "them"] {
            try FileManager.default.removeItem(at: w.folder.appending(path: "\(before.id.uuidString)/\(side).mov"))
        }
        w.meetings.transcribeAgain(before.id)
        await w.until("said") { w.only?.isRecordingGone == true }
        w.nextStart()
        #expect(w.only?.isRecordingGone == true && w.only?.turns == before.turns && w.only?.state == .done)
    }

    @Test func aRecordingThatIsGoneBeforeItHadTextSaysSo() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.sleep)
        let id = try #require(w.only?.id)
        for side in ["me", "them"] { try FileManager.default.removeItem(at: w.folder.appending(path: "\(id.uuidString)/\(side).mov")) }
        w.meetings.woke()
        await w.until("said") { w.only?.state == .failed("The recording is gone.") }
        #expect(w.only?.isRecordingGone == true)
    }

    /// The check listens for under a second and can be wrong. What was heard is never thrown away.
    @Test(arguments: [false, true]) func aMeetingThatHeardTheOthersIsKept(whileClosing: Bool) async {
        let w = World()
        defer { w.cleanUp() }
        w.mac.microphone = .refused
        w.mac.canHear = false
        w.mac.isCheckingSound = true
        w.recorder.isClosing = whileClosing
        let meetings = w.meetings
        let starting = Task { await meetings.start() }
        await w.until("asked") { w.mac.checks == 1 }
        if whileClosing {
            w.mac.isCheckingSound = false
            await w.until("closing") { w.recorder.stops == 1 }
            w.recorder.onLevels?(-160, -20)
            w.recorder.isClosing = false
        } else {
            w.recorder.onLevels?(-160, -20)
            w.mac.isCheckingSound = false
        }
        await starting.value
        #expect(w.library.meetings.count == 1)
        #expect(w.only.map { FileManager.default.fileExists(atPath: w.folder.appending(path: "\($0.id.uuidString)/them.mov").path) } == true)
        // Heard, so it is not called blocked either.
        #expect(w.library.live?.notice != .blocked)
        #expect(meetings.isRecording == !whileClosing)
    }

    /// The microphone recorded while macOS asked, then it was unplugged and the tap failed.
    @Test func whatWasRecordedIsKeptWhenNoSideIsLeft() async {
        let w = World()
        defer { w.cleanUp() }
        w.recorder.starts = []
        w.recorder.held = 10
        // The fake writes no file for a side that didn't start.
        await w.meetings.start()
        #expect(!w.meetings.isRecording)
        #expect(w.only?.seconds == 10 && w.only?.stopReason == .user)
        #expect(FileManager.default.fileExists(atPath: w.folder.appending(path: w.only?.id.uuidString ?? "-").path))
        #expect(w.library.live?.notice == .nothingToRecord && w.library.live?.isRecording == false)
    }

    @Test func aRefusedMicrophoneAndABlockedMacRecordNothing() async {
        let w = World()
        defer { w.cleanUp() }
        w.mac.microphone = .refused
        w.mac.canHear = false
        await w.meetings.start()
        #expect(!w.meetings.isRecording && w.library.meetings.isEmpty)
        #expect(w.library.live?.notice == .nothingToRecord)
        #expect(!w.recorder.isRecording)
    }

    /// The same, found out after 30 silent seconds in a later meeting.
    @Test func aRefusedMicrophoneAndABlockedMacEndALaterMeetingToo() async {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        w.mac.microphone = .refused
        w.mac.canHear = false
        await w.meetings.start()
        await w.pass(31, them: -160)
        await w.until("ended") { !w.meetings.isRecording }
        #expect(w.library.meetings.count == 1)
        #expect(w.library.live?.notice == .nothingToRecord)
    }

    /// Tracks on the disk with nothing else to say what they are.
    @Test(arguments: [true, false]) func aRecordingWithoutReadableNotesIsStillFound(damaged: Bool) async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.user)
        await w.done()
        let id = try #require(w.only?.id)
        let notes = w.folder.appending(path: "\(id.uuidString)/meeting.json")
        if damaged { try Data("{".utf8).write(to: notes) } else { try FileManager.default.removeItem(at: notes) }
        w.store.remove()
        w.nextStart()
        let found = try #require(w.only)
        #expect(found.id == id && found.name.hasPrefix("Meeting, "))
        #expect(abs(found.startedAt.timeIntervalSinceNow) < 60)
        #expect(found.stopReason == .crash)
        await w.until("transcribed") { w.only?.state == .done }
        #expect(try JSONDecoder().decode(Meeting.self, from: Data(contentsOf: notes)).id == id)
    }

    // MARK: Afterwards

    @Test func recordingNeedsNoModel() async {
        let w = World()
        defer { w.cleanUp() }
        w.hasModel = false
        await w.meetings.start()
        #expect(w.meetings.isRecording)
        await w.meetings.stop(.user)
        await w.settle()
        #expect(w.only?.state == .waiting)
        #expect(w.queued.count == 1)
        await w.queued[0]()
        #expect(w.only?.state == .done)
    }

    @Test func aFailedTranscriptKeepsTheRecording() async throws {
        struct Broken: Error {}
        let w = World()
        defer { w.cleanUp() }
        await w.transcriber.fail(.them, Broken())
        await w.meetings.start()
        let id = try #require(w.only?.id)
        await w.meetings.stop(.user)
        await w.until("failed") { w.only?.state == .failed("Couldn't transcribe this meeting.") }
        #expect(w.files(id).isSuperset(of: ["me.mov", "them.mov"]))
        await w.transcriber.set(.them, "now it works")
        w.meetings.transcribeAgain(id)
        await w.done()
        #expect(w.only?.turns.map(\.text) == ["now it works"])
    }

    @Test func aCrashedMeetingIsFoundAndTranscribed() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        // The app dies here: the next start makes a new controller.
        await w.transcriber.set(.me, "still here")
        w.nextStart()
        await w.done()
        #expect(w.only?.stopReason == .crash)
        #expect(w.only?.seconds == 60)
        #expect(w.only?.turns.map(\.text) == ["still here"])
    }

    @Test func aRecordingWithoutADatabaseRowIsFound() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        await w.meetings.stop(.quit)
        let id = try #require(w.only?.id)
        try w.store.deleteMeeting(id)
        w.nextStart()
        #expect(w.only?.id == id)
        #expect(w.store.all.map(\.id) == [id])
    }

    @Test func aCrashDuringRepairIsNotTriedAgain() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        let id = try #require(w.only?.id)
        // First start after the crash: the repair is noted as tried before it runs.
        w.hasModel = false
        w.nextStart()
        #expect(w.queued.count == 1)
        #expect(w.onDisk(id)?.triedByItself == true)
        // It dies while transcribing.
        var dying = try #require(w.onDisk(id))
        dying.state = .working(0.3)
        try JSONEncoder().encode(dying).write(to: w.folder.appending(path: "\(id.uuidString)/meeting.json"))
        w.queued = []
        w.nextStart()
        #expect(w.queued.isEmpty)
        #expect(w.only?.state == .failed("The transcript didn't finish. Try again."))
        #expect(w.files(id).isSuperset(of: ["me.mov", "them.mov"]))
    }

    @Test func deleteRemovesFolderAndText() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        let id = try #require(w.only?.id)
        // Not the one being recorded.
        w.meetings.delete(id)
        #expect(w.library.meetings.count == 1)
        await w.meetings.stop(.user)
        await w.done()
        w.meetings.delete(id)
        #expect(w.library.meetings.isEmpty)
        #expect(w.store.all.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: w.folder.appending(path: id.uuidString).path))
    }

    @Test func theMeetingsFolderIsLeftOutOfBackups() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        let values = try w.folder.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
        // What Time Machine itself says.
        let ask = Process(), answer = Pipe()
        ask.executableURL = URL(filePath: "/usr/bin/tmutil")
        ask.arguments = ["isexcluded", w.folder.path]
        ask.standardOutput = answer
        try ask.run()
        let said = String(decoding: answer.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ask.waitUntilExit()
        print("tmutil:", said.prefix(10))
        #expect(said.hasPrefix("[Excluded]"))
    }

    @Test func anOlderMeetingStillOpens() throws {
        // Only what can't be made up.
        let bare = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","startedAt":700000000,"stopReason":"a new one"}"#
        let meeting = try JSONDecoder().decode(Meeting.self, from: Data(bare.utf8))
        #expect(meeting.name == "Meeting")
        #expect(meeting.startedAt == Date(timeIntervalSinceReferenceDate: 700_000_000))
        #expect(meeting.seconds == 0 && !meeting.hasVideo && meeting.missing.isEmpty && meeting.stopReason == nil)
        #expect(meeting.gaps.isEmpty && meeting.notWritten.isEmpty)
        #expect(meeting.state == .done && meeting.turns.isEmpty && meeting.peaksMe.isEmpty && meeting.peaksThem.isEmpty)
        #expect(meeting.leftOut.isEmpty && !meeting.triedByItself)
        let full = Meeting.made(name: "Kept")
        #expect(try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(full)) == full)
    }
}

private extension Meeting {
    static func made(name: String) -> Meeting {
        Meeting(
            id: UUID(), name: name, startedAt: Date(timeIntervalSinceReferenceDate: 1), seconds: 3, hasVideo: true,
            missing: [.them], stopReason: .user, state: .done, turns: [Turn(side: .me, start: 1, text: "Hi")],
            peaksMe: [0.1], peaksThem: [0.2], leftOut: [LeftOut(start: 1, end: 2)], triedByItself: true)
    }
}

extension MeetingControllerTests {
    // MARK: The screen

    @Test func offNeverTouchesTheScreen() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.meetings.start()
        w.meetings.dictating(true)
        w.meetings.dictating(false)
        await w.settle()
        #expect(w.library.live?.filming == false)
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.films.isEmpty)
        #expect(w.only?.hasVideo == false)
    }

    @Test func aFilmedMeetingKeepsItsFilmInItsFolder() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        let id = try #require(w.only?.id)
        #expect(w.film.url == w.folder.appending(path: "\(id.uuidString)/screen.mov"))
        #expect(w.film.holds.isEmpty)
        #expect(w.onDisk(id)?.hasVideo == true)
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.film.stops == 1)
        #expect(w.only?.hasVideo == true)
        #expect(w.files(id) == ["me.mov", "them.mov", "screen.mov", "meeting.json"])
    }

    @Test func aRefusedScreenKeepsTheSoundAndSaysSo() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.nextFilm = { $0.startError = ScreenRefused() }
        await w.meetings.start()
        await w.until("said") { w.library.live?.notice == .noPicture(refused: true) }
        #expect(w.meetings.isRecording && w.recorder.isRecording)
        #expect(w.library.live?.filming == false)
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.hasVideo == false)
        #expect(w.only?.seconds == 60)
    }

    @Test func aFailedVideoKeepsTheSound() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.nextFilm = { $0.startError = CocoaError(.fileWriteUnknown) }
        await w.meetings.start()
        await w.until("said") { w.library.live?.notice == .noPicture(refused: false) }
        #expect(w.recorder.isRecording && w.recorder.stops == 0)
        await w.meetings.stop(.user)
    }

    /// The film ends by itself, as when its display is unplugged.
    @Test func anUnpluggedDisplayKeepsTheSound() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        w.film.onFailed?()
        await w.until("closed") { w.film.stops == 1 }
        #expect(w.library.live?.filming == false)
        #expect(w.library.live?.notice == .noPicture(refused: false))
        #expect(w.recorder.isRecording && w.recorder.stops == 0)
        // Nothing else is filmed in its place.
        #expect(w.films.count == 1)
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.hasVideo == true)
    }

    @Test func filmingShowsOnlyOncePicturesArrive() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.nextFilm = { $0.isStarting = true }
        await w.meetings.start()
        await w.settle()
        #expect(w.library.live?.filming == false)
        #expect(w.only?.hasVideo == false)
        w.film.isStarting = false
        await w.until("filming") { w.library.live?.filming == true }
        await w.meetings.stop(.user)
    }

    @Test(arguments: [StopReason.user, .sleep, .quit, .diskFull, .silence, .writeFailed])
    func theFilmEndsWithEveryEndOfAMeeting(reason: StopReason) async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        switch reason {
        case .quit: _ = w.meetings.saveBeforeQuitting {}
        case .diskFull:
            w.mac.free = 1
            await w.pass(1)
        case .silence: await w.pass(901, me: -60, them: -60)
        case .writeFailed:
            w.recorder.onWriteFailed?(.me)
            w.recorder.onWriteFailed?(.them)
        default: await w.meetings.stop(reason)
        }
        await w.until("ended") { w.only?.stopReason == reason && w.film.stops >= 1 }
        #expect(!w.film.isRunning)
    }

    @Test func stoppedWhileTheFilmStartsNoneRunsOn() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.nextFilm = { $0.isStarting = true }
        await w.meetings.start()
        await w.until("asked") { w.films.first?.url != nil }
        await w.meetings.stop(.user)
        await w.settle()
        #expect(!w.film.isRunning && w.film.stops >= 1)
        #expect(w.only?.hasVideo == false)
        #expect(w.library.live == nil)
    }

    @Test func aMeetingWithNothingToRecordStopsItsFilm() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.recorder.starts = []
        await w.meetings.start()
        await w.settle()
        #expect(w.library.meetings.isEmpty)
        #expect(w.films.allSatisfy { !$0.isRunning })
        #expect((try? FileManager.default.contentsOfDirectory(atPath: w.folder.path)) == [])
    }

    /// What is dictated is pasted on the screen.
    @Test func thePictureStandsStillFromADictationToThreeSecondsAfter() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        w.meetings.dictating(true)
        #expect(w.film.holds == [true])
        // Not shown as filming while nothing of the screen is kept.
        #expect(w.library.live?.filming == false)
        w.meetings.dictating(false)
        await w.settle()
        w.clock.advance(by: .seconds(2))
        await w.settle()
        #expect(w.film.holds == [true])
        #expect(w.library.live?.filming == false)
        w.clock.advance(by: .seconds(1.5))
        await w.until("released") { w.film.holds == [true, false] }
        #expect(w.library.live?.filming == true)
        await w.meetings.stop(.user)
    }

    @Test func anotherDictationWithinThoseSecondsKeepsThePictureStill() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        w.meetings.dictating(true)
        w.meetings.dictating(false)
        await w.settle()
        w.clock.advance(by: .seconds(2))
        w.meetings.dictating(true)
        await w.settle()
        w.clock.advance(by: .seconds(5))
        await w.settle()
        #expect(!w.film.holds.contains(false))
        await w.meetings.stop(.user)
    }

    @Test(arguments: [true, false])
    func aMeetingStartedAroundADictationStartsStill(isStillDictating: Bool) async throws {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.meetings.dictating(true)
        if !isStillDictating { w.meetings.dictating(false) }
        await w.meetings.start()
        await w.until("asked") { w.films.first?.holds.first == true }
        #expect(!w.film.holds.contains(false))
        await w.meetings.stop(.user)
    }

    @Test func theSwitchTurnedOffStopsTheFilmAndTurnedOnCountsFromTheNextMeeting() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        w.screenOn = false
        w.meetings.screenSwitched(false)
        await w.until("stopped") { w.film.stops == 1 }
        #expect(w.library.live?.filming == false)
        #expect(w.library.live?.notice == nil)
        #expect(w.recorder.isRecording)
        w.screenOn = true
        w.meetings.screenSwitched(true)
        await w.settle()
        #expect(w.films.count == 1)
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.only?.hasVideo == true)
        await w.startFilmed()
        #expect(w.films.count == 2)
        await w.meetings.stop(.user)
    }

    /// A meeting whose film was cut off by a crash has it, and one whose film is gone says so.
    @Test(arguments: [true, false])
    func whetherAMeetingHasAFilmComesFromItsFiles(isThere: Bool) async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        let id = try #require(w.only?.id)
        await w.meetings.stop(.user)
        await w.done()
        var meeting = try #require(w.only)
        meeting.hasVideo = !isThere
        try JSONEncoder().encode(meeting).write(to: w.folder.appending(path: "\(id.uuidString)/meeting.json"))
        try w.store.save(meeting)
        if !isThere { try FileManager.default.removeItem(at: w.folder.appending(path: "\(id.uuidString)/screen.mov")) }
        w.nextStart()
        #expect(w.only?.hasVideo == isThere)
    }

    @Test func aDeleteThatFailsIsTriedAgainAtTheNextStart() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        let id = try #require(w.only?.id)
        await w.meetings.stop(.user)
        await w.done()
        let place = w.folder.appending(path: id.uuidString).path
        // A folder that doesn't let its files go.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: place)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place) }
        w.meetings.delete(id)
        #expect(w.library.meetings.isEmpty)
        #expect(FileManager.default.fileExists(atPath: place))
        w.nextStart()
        #expect(w.library.meetings.isEmpty)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: place)
        w.nextStart()
        #expect(w.library.meetings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: place))
    }

    @Test func deletingWhileTheFilmClosesLeavesNoFile() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        let id = try #require(w.only?.id)
        w.film.isClosing = true
        let stopping = Task { await w.meetings.stop(.user) }
        await w.until("closing") { w.film.stops == 1 }
        w.meetings.delete(id)
        #expect(w.library.meetings.isEmpty)
        w.film.isClosing = false
        await stopping.value
        await w.settle()
        #expect(!FileManager.default.fileExists(atPath: w.folder.appending(path: id.uuidString).path))
    }

    /// The film lies on the same disk as the sound, so what it takes counts in the rule.
    @Test func the2GBRuleCountsVideo() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        let film = try #require(w.film.url)
        w.mac.freeNow = {
            let size = (try? FileManager.default.attributesOfItem(atPath: film.path))?[.size] as? Int ?? 0
            return 2_000_010_000 - Int64(size)
        }
        await w.pass(1)
        #expect(w.meetings.isRecording)
        w.film.grow(to: 20_000)
        await w.pass(1)
        await w.until("stopped") { w.only?.stopReason == .diskFull }
        #expect(w.film.stops == 1)
        #expect(w.only?.hasVideo == true)
    }

    @Test func theFilmIsLeftOutOfBackupsAndGoesWithItsMeeting() async throws {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        let id = try #require(w.only?.id), film = try #require(w.film.url)
        // What Time Machine itself says of the film, while it is being written.
        let ask = Process(), answer = Pipe()
        ask.executableURL = URL(filePath: "/usr/bin/tmutil")
        ask.arguments = ["isexcluded", film.path]
        ask.standardOutput = answer
        try ask.run()
        ask.waitUntilExit()
        let said = String(decoding: answer.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(said.contains("[Excluded]"))
        await w.meetings.stop(.user)
        await w.done()
        w.meetings.delete(id)
        #expect(!FileManager.default.fileExists(atPath: film.path))
        #expect(!FileManager.default.fileExists(atPath: w.folder.appending(path: id.uuidString).path))
    }
}

/// Two screens, the pointer on the second, and the windows of Notes (one) and Safari (`safari` of them).
private func sight(screens: Int = 2, safari: Int = 1) -> FilmSight {
    let notes = FilmApp(id: 1, name: "Notes", windows: [FilmWindow(id: 11, title: "Made-up salary sheet")])
    let pages = FilmApp(
        id: 2, name: "Safari",
        windows: (0..<safari).map { FilmWindow(id: UInt32(21 + $0), title: "Made-up page \($0)") })
    let all = [
        FilmScreen(id: 1, name: "Built-in screen", isBuiltIn: true),
        FilmScreen(id: 2, name: "Studio Display", isBuiltIn: false),
    ]
    return FilmSight(
        screens: Array(all.prefix(screens)), apps: safari == 0 ? [notes] : [notes, pages],
        identifiers: [1: "made.up.notes", 2: "made.up.safari"], underPointer: screens == 1 ? 1 : 2)
}

private let notesApp = FilmedApp(id: "made.up.notes", name: "Notes")
private let safariApp = FilmedApp(id: "made.up.safari", name: "Safari")

extension MeetingControllerTests {
    // MARK: Choosing what is filmed

    @Test func thereIsNothingToChooseWhileFilmingIsOffOrNotAllowed() async {
        let w = World()
        defer { w.cleanUp() }
        w.meetings.refreshFilm()
        #expect(w.library.film == nil)
        w.screenOn = true
        w.screenAllowed = false
        w.meetings.refreshFilm()
        #expect(w.library.film == nil)
        w.screenAllowed = true
        w.meetings.refreshFilm()
        #expect(w.library.film == FilmState(target: .screen))
    }

    @Test(arguments: [(2, "Studio Display"), (1, nil)])
    func theFullScreenIsTheOneUnderThePointerNamedWhenThereAreTwo(screens: Int, name: String?) async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight(screens: screens)
        await w.startFilmed()
        #expect(w.film.asked == [.screen(screens == 1 ? 1 : 2)])
        #expect(w.library.film == FilmState(target: .screen, name: name))
    }

    @Test func aWindowChosenBeforeAMeetingIsFilmedAndItsAppRemembered() async {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.sight = sight()
        _ = await w.meetings.filmable()
        w.meetings.film(.window(11))
        #expect(w.library.film == FilmState(target: .window, name: "Notes"))
        #expect(w.remembered == [notesApp])
        await w.startFilmed()
        #expect(w.film.asked == [.window(11)])
    }

    @Test func theRememberedAppIsFilmedWhenItHasOneWindow() async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight()
        w.rememberedApp = safariApp
        w.screenOn = true
        w.meetings.refreshFilm()
        #expect(w.library.film == FilmState(target: .window, name: "Safari"))
        await w.startFilmed()
        #expect(w.film.asked == [.window(21)])
    }

    @Test(arguments: [0, 2])
    func withNoWindowOrTwoOfTheRememberedAppNothingIsTaken(windows: Int) async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight(safari: windows)
        w.rememberedApp = safariApp
        w.screenOn = true
        await w.meetings.start()
        await w.until("started") { w.films.first?.url != nil }
        await w.settle()
        #expect(w.film.asked == [.stop])
        #expect(w.library.film == FilmState(target: .window, name: "Safari", black: .chooseWindow))
        #expect(w.library.live?.filming == false)
        // Still the app's: nothing about it was chosen anew.
        #expect(w.remembered.isEmpty)
    }

    @Test func choosingWhileItRecordsSwitchesAndSaysFilmingOnlyWithAPicture() async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight()
        await w.startFilmed()
        _ = await w.meetings.filmable()

        w.meetings.film(.window(11))
        #expect(w.film.asked.last == .window(11))
        #expect(w.library.film == FilmState(target: .window, name: "Notes"))
        #expect(w.library.live?.filming == false)
        w.film.onPicture?()
        #expect(w.library.live?.filming == true)

        w.meetings.film(.stop)
        #expect(w.film.asked.last == .stop)
        #expect(w.library.film == FilmState(target: .nothing))
        #expect(w.library.live?.filming == false)
        // "Stop filming" is for this meeting; the next one films Notes again.
        #expect(w.remembered == [notesApp])

        w.meetings.film(.screen(1))
        #expect(w.library.film == FilmState(target: .screen, name: "Built-in screen"))
        #expect(w.remembered == [notesApp, nil])
        #expect(w.film.stops == 0)
        // No switch reaches the sound.
        #expect(w.recorder.stops == 0 && w.recorder.isRecording && w.recorder.leftOut.isEmpty)
    }

    @Test func aBlackFilmIsSaidAndNotShownAsFilming() async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight()
        await w.startFilmed()
        w.film.onBlack?(.windowClosed)
        #expect(w.library.film?.black == .windowClosed)
        #expect(w.library.live?.filming == false)
        #expect(w.film.stops == 0)
        w.film.onBlack?(nil)
        w.film.onPicture?()
        #expect(w.library.film?.black == nil)
        #expect(w.library.live?.filming == true)
    }

    @Test func theListMarksWhatIsChosen() async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight()
        w.screenOn = true
        var list = await w.meetings.filmable()
        #expect(list.screens == w.sight.screens && list.apps == w.sight.apps)
        #expect(list.chosen == .screen(2))
        w.rememberedApp = safariApp
        #expect(await w.meetings.filmable().chosen == .window(21))
        await w.startFilmed()
        w.meetings.film(.screen(1))
        #expect(await w.meetings.filmable().chosen == .screen(1))
        w.meetings.film(.stop)
        list = await w.meetings.filmable()
        #expect(list.chosen == .stop)
    }

    @Test func afterAMeetingWhatTheNextOneFilmsIsShown() async {
        let w = World()
        defer { w.cleanUp() }
        w.sight = sight()
        await w.startFilmed()
        _ = await w.meetings.filmable()
        w.meetings.film(.window(11))
        await w.meetings.stop(.user)
        await w.done()
        #expect(w.library.film == FilmState(target: .window, name: "Notes"))
    }

    @Test func switchedOffWhileItRecordsThereIsNothingToChoose() async {
        let w = World()
        defer { w.cleanUp() }
        await w.startFilmed()
        #expect(w.library.film != nil)
        w.screenOn = false
        w.meetings.screenSwitched(false)
        #expect(w.library.film == nil)
    }

    /// A window's title stands on the screen only.
    @Test func noWindowsTitleIsKeptOrLogged() async throws {
        let w = World()
        defer { w.cleanUp() }
        let began = Date()
        w.sight = sight()
        await w.startFilmed()
        _ = await w.meetings.filmable()
        w.meetings.film(.window(11))
        w.film.onBlack?(.windowClosed)
        await w.meetings.stop(.user)
        await w.done()
        // A line that must be found, so that a log that can't be read doesn't pass for a clean one.
        let canary = "canary \(UUID().uuidString)"
        Logger(subsystem: "com.xanderroque.uxietranscribe", category: "test").notice("\(canary, privacy: .public)")

        var kept = String(decoding: try JSONEncoder().encode(w.library.meetings), as: UTF8.self)
        kept += String(decoding: try JSONEncoder().encode(w.remembered), as: UTF8.self)
        let beside = FileManager.default.enumerator(at: w.folder, includingPropertiesForKeys: nil)
        while let file = beside?.nextObject() as? URL {
            kept += file.lastPathComponent + ((try? String(contentsOf: file, encoding: .utf8)) ?? "")
        }
        let log = try OSLogStore(scope: .currentProcessIdentifier)
        for entry in try log.getEntries(at: log.position(date: began)) { kept += entry.composedMessage }
        #expect(kept.contains(canary))
        #expect(!kept.contains("salary"))
        #expect(kept.contains("made.up.notes"))
    }

    @Test func whatWasChosenBeforeOneMeetingDoesNotHoldForTheNext() async {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.sight = sight()
        _ = await w.meetings.filmable()
        w.meetings.film(.window(11))
        await w.startFilmed()
        #expect(w.film.asked == [.window(11)])
        await w.meetings.stop(.user)
        await w.done()

        // The remembered app has two windows by now: neither is taken, and not the one chosen back then.
        w.sight.apps[0] = FilmApp(
            id: 1, name: "Notes", windows: [FilmWindow(id: 11, title: "Made up"), FilmWindow(id: 12, title: "Made up too")])
        await w.meetings.start()
        await w.until("asked") { w.films.count == 2 && w.film.url != nil }
        await w.settle()
        #expect(w.film.asked == [.stop])
        #expect(w.library.film == FilmState(target: .window, name: "Notes", black: .chooseWindow))
    }

    /// One of two windows, so that the app remembered with the choice wouldn't lead to the same window by itself.
    @Test(arguments: [FilmChoice.window(22), .stop])
    func aChoiceMadeWhileTheFilmIsStillStartingCounts(choice: FilmChoice) async {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.sight = sight(safari: 2)
        _ = await w.meetings.filmable()
        w.isLooking = true
        await w.meetings.start()
        await w.until("a film") { w.films.count == 1 }
        #expect(w.film.url == nil)
        w.meetings.film(choice)
        w.isLooking = false
        await w.until("started") { w.film.url != nil }
        await w.settle()
        // What it was started with, and nothing else after that.
        #expect(w.film.asked.last == choice)
        #expect(w.library.film?.target == (choice == .stop ? .nothing : .window))
        #expect(w.library.live?.filming == (choice != .stop))
    }

    /// One of two windows, so that the app remembered with the choice wouldn't lead to it by itself.
    @Test func whatWasChosenBeforeTheMeetingIsWhatItFilms() async {
        let w = World()
        defer { w.cleanUp() }
        w.screenOn = true
        w.sight = sight(safari: 2)
        _ = await w.meetings.filmable()
        w.meetings.film(.window(22))
        await w.meetings.start()
        await w.until("started") { w.films.count == 1 && w.film.url != nil }
        await w.settle()
        #expect(w.film.asked == [.window(22)])
        #expect(w.library.film == FilmState(target: .window, name: "Safari"))
    }
}
