import Contracts
import Foundation
import Platform
import Testing
import os

@testable import Coordinator

// MARK: Fakes

/// Time that moves only when a test says so.
private final class ManualClock: Clock, Sendable {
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
            return due.values.sorted { $0.until < $1.until }.map(\.wake)
        }
        for wake in due { wake.resume() }
    }
}

private actor FakeSession: SpeechSession {
    private(set) var samples = 0
    private(set) var isCancelled = false
    private(set) var isFinishing = false
    private var outcome: SpeechOutcome?
    private var waiting: CheckedContinuation<SpeechOutcome, Never>?

    init(_ outcome: SpeechOutcome?) { self.outcome = outcome }
    func append(_ s: [Float]) { samples += s.count }
    func cancel() { isCancelled = true }
    func finish() async -> SpeechOutcome {
        isFinishing = true
        if let outcome { return outcome }
        return await withCheckedContinuation { waiting = $0 }
    }
    /// Lets a session that was made without an outcome finish.
    func answer(_ o: SpeechOutcome) {
        outcome = o
        waiting?.resume(returning: o)
        waiting = nil
    }
}

private actor FakeEngine: SpeechEngine {
    private var outcomes: [SpeechOutcome?]
    private(set) var sessions: [FakeSession] = []
    private var ready = true
    init(_ outcomes: [SpeechOutcome?]) { self.outcomes = outcomes }
    func makeSession() -> any SpeechSession {
        let s = FakeSession(outcomes.isEmpty ? .quiet : outcomes.removeFirst())
        sessions.append(s)
        return s
    }
    func isReady() -> Bool { ready }
    func setReady(_ r: Bool) { ready = r }
}

@MainActor private final class FakeRecorder: Recording {
    var onSamples: (@Sendable ([Float]) -> Void)?
    var onInterrupted: (() -> Void)?
    var names: [String?: String] = [nil: "MacBook Microphone", "usb": "Desk Microphone"]
    var asked: [String?] = []
    var isRecording = false
    /// How often another than a silent microphone was asked for.
    var anothers = 0
    /// What happened, in order.
    var log: [String] = []
    /// Sent while stopping, like the last partial buffer.
    var last: [Float] = []
    struct NoMicrophone: Error {}

    func start(microphoneUID: String?) throws -> String {
        asked.append(microphoneUID)
        log.append("start")
        guard let name = names[microphoneUID] ?? names[nil] else { throw NoMicrophone() }
        isRecording = true
        return name
    }
    func startAnother() throws -> String {
        anothers += 1
        return try start(microphoneUID: nil)
    }
    func stop() async {
        log.append("stop")
        if !last.isEmpty { onSamples?(last) }
        isRecording = false
    }
}

@MainActor private final class FakePaster: Pasting {
    var pasted: [String] = []
    var restore: [Bool] = []
    var prepared = 0
    var result = PasteResult.pasted
    /// Whether the app in front reads each text, in order. Missing means yes.
    var reads: [Bool] = []
    /// What became of a text nobody read.
    var unread = PasteOutcome.replaced
    /// What became of a text that was read.
    var read = PasteOutcome.read
    /// While true, nobody knows yet whether the texts were read.
    var isUndecided = false
    func outcome() async -> PasteOutcome {
        let n = pasted.count - 1
        while isUndecided { try? await Task.sleep(for: .milliseconds(2)) }
        return n < reads.count ? (reads[n] ? read : unread) : read
    }
    func prepare() { prepared += 1 }
    func paste(_ text: String, restore: Bool) async -> PasteResult {
        pasted.append(text)
        self.restore.append(restore)
        return result
    }
}

private final class FakeStore: DictationStore {
    private let saved = OSAllocatedUnfairLock(initialState: [Dictation]())
    let delay: TimeInterval
    let fails: Bool
    /// Closed, a save waits until a test opens it. It opens by itself at last, so no test hangs.
    private let gate: DispatchSemaphore?
    init(delay: TimeInterval, fails: Bool, isHeld: Bool) {
        self.delay = delay
        self.fails = fails
        gate = isHeld ? DispatchSemaphore(value: 0) : nil
    }
    func open() { gate?.signal() }
    struct Full: Error {}
    var all: [Dictation] { saved.withLock { $0 } }
    func save(_ d: Dictation) throws {
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        // Passed on, so the saves after this one go through too.
        if let gate, gate.wait(timeout: .now() + 30) == .success { gate.signal() }
        if fails { throw Full() }
        saved.withLock { $0.append(d) }
    }
    func recent(_ limit: Int) throws -> [Dictation] { Array(all.reversed().prefix(limit)) }
}

private func said(_ text: String, gap: Bool = false) -> SpeechOutcome { .text(SpokenText(text: text, hasGap: gap)) }
private let second = [Float](repeating: 0.2, count: 16_000)
private let quietSecond = [Float](repeating: 0.0005, count: 16_000)

// MARK: Tests

@MainActor @Suite struct DictationControllerTests {
    @MainActor private final class World {
        let model = AppModel()
        let recorder = FakeRecorder()
        let paster = FakePaster()
        let store: FakeStore
        let engine: FakeEngine
        let clock = ManualClock()
        /// Spaces out the wave's levels.
        let levelClock = ManualClock()
        /// On its own, because the controller may still read it for a moment after a test has ended.
        @MainActor private final class Box {
            var settings = AppSettings()
            var connected: Set<String> = ["usb"]
        }
        private let box = Box()
        var settings: AppSettings {
            get { box.settings }
            set { box.settings = newValue }
        }
        private(set) lazy var controller = DictationController(
            model: model, engine: engine, recorder: recorder, paster: paster, store: store,
            settings: { [box] in box.settings }, clock: clock, levelClock: levelClock, isConnected: { [box] uid in box.connected.contains(uid) })

        /// Unplugs the USB microphone, or plugs it in again.
        func usb(isPluggedIn: Bool) {
            box.connected = isPluggedIn ? ["usb"] : []
            recorder.names["usb"] = isPluggedIn ? "Desk Microphone" : nil
        }

        init(_ outcomes: SpeechOutcome?..., saveTakes: TimeInterval = 0, saveFails: Bool = false, saveIsHeld: Bool = false) {
            engine = FakeEngine(outcomes)
            store = FakeStore(delay: saveTakes, fails: saveFails, isHeld: saveIsHeld)
        }

        /// Gives the background work time to get there.
        func until(_ what: String, _ location: SourceLocation = #_sourceLocation, _ done: () async -> Bool) async {
            for _ in 0..<2000 {
                if await done() { return }
                try? await Task.sleep(for: .milliseconds(2))
            }
            Issue.record("never happened: \(what)", sourceLocation: location)
        }
        /// Moves the clock, once the pill's timer is really running.
        func pass(_ d: Duration) async {
            await until("a timer is running") { clock.hasSleepers }
            clock.advance(by: d)
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(60)) }

        func speak(_ samples: [Float] = second) { recorder.onSamples?(samples) }
        func dictate() async {
            controller.handle(.start)
            speak()
            await until("recording") { model.pill == .recording }
            controller.handle(.stop)
        }
        /// The session of the take that said this much.
        func session(heard samples: Int) async -> FakeSession {
            var found: FakeSession?
            await until("a session that heard \(samples) samples") {
                for session in await engine.sessions where await session.samples == samples { found = session }
                return found != nil
            }
            if let found { return found }
            return await session(0)
        }
        /// The session is made in the background, so it may not be there yet.
        func session(_ i: Int) async -> FakeSession {
            await until("session \(i)") { await engine.sessions.count > i }
            return await engine.sessions[i]
        }
    }

    // start, stop
    @Test(arguments: [false, true]) func aDictationIsCleanedPastedAndSavedOnce(alwaysVisible: Bool) async {
        let w = World(said("Um, I think, uh, we should go."))
        w.settings.pillAlwaysVisible = alwaysVisible
        w.recorder.last = [Float](repeating: 0.2, count: 8_000)
        await w.dictate()
        await w.until("saved") { w.store.all.count == 1 }
        #expect(w.paster.pasted == ["I think, we should go."])
        #expect(w.paster.restore == [true])
        #expect(w.paster.prepared == 1)
        #expect(w.store.all.first?.text == "I think, we should go.")
        #expect(w.store.all.first?.words == 5)
        #expect(w.store.all.first?.seconds == 1.5)
        #expect(await w.session(0).samples == 24_000)
        #expect(w.model.pill == .pasted(words: 5))
        await w.pass(.milliseconds(900))
        await w.settle()
        #expect(w.model.pill == .pasted(words: 5))
        await w.pass(.milliseconds(200))
        await w.until("pill goes away") { w.model.pill == (alwaysVisible ? .ready : .hidden) }
        #expect(!w.model.isRecording)
    }

    @Test func settingsForCleaningAndTheClipboardAreUsed() async {
        let w = World(said("Um the the end"))
        w.settings.cleanText = false
        w.settings.restoreClipboard = false
        await w.dictate()
        await w.until("pasted") { !w.paster.pasted.isEmpty }
        #expect(w.paster.pasted == ["Um the the end"])
        #expect(w.paster.restore == [false])
    }

    @Test func alwaysVisibleAppliesAtOnce() {
        let w = World()
        w.controller.settingsChanged()
        #expect(w.model.pill == .hidden)
        w.settings.pillAlwaysVisible = true
        w.controller.settingsChanged()
        #expect(w.model.pill == .ready)
        w.controller.handle(.start)
        w.settings.pillAlwaysVisible = false
        w.controller.settingsChanged()
        #expect(w.model.pill == .waitingForSound)
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
    }

    // waiting for sound
    @Test func thePillWaitsForSound() async {
        let w = World(said("Hello."))
        w.controller.handle(.start)
        #expect(w.model.pill == .waitingForSound)
        #expect(w.model.isRecording)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        #expect(w.model.elapsed == 1)
        #expect(!w.model.levels.isEmpty && w.model.levels.count <= 24)
        #expect(w.model.levels.allSatisfy { (0...1).contains($0) })
    }

    // The wave's levels: 30 a second
    @Test func theWaveGetsThirtyLevelsASecond() async {
        let w = World(said("Hello."))
        w.controller.handle(.start)
        // Half a second, in buffers of 10 ms as the microphone sends them.
        for _ in 0..<50 { w.speak([Float](repeating: 0.2, count: 160)) }
        await w.until("15 levels") { w.model.levels.count == 15 }
        #expect(w.model.levels.allSatisfy { (0...1).contains($0) })
        #expect(!w.levelClock.hasSleepers)
        // Only the last 24 are kept.
        for _ in 0..<50 { w.speak([Float](repeating: 0.2, count: 160)) }
        await w.until("24 levels") { w.model.levels.count == 24 }
        await w.settle()
        #expect(w.model.levels.count == 24)
    }

    @Test func levelsFromALargeBufferAreSpreadOut() async {
        let w = World(said("Hello."))
        w.controller.handle(.start)
        // 0.3 s in one piece, each 33 ms louder than the last: nine levels.
        w.speak((0..<9).flatMap { [Float](repeating: 0.005 * Float($0 + 1), count: 533) })
        await w.until("the first level") { w.model.levels.count == 1 }
        for n in 2...9 {
            await w.until("a level is waiting") { w.levelClock.hasSleepers }
            w.levelClock.advance(by: .milliseconds(34))
            await w.until("level \(n)") { w.model.levels.count == n }
        }
        #expect(w.model.levels == w.model.levels.sorted())
        #expect(Set(w.model.levels).count == 9)
        #expect(!w.levelClock.hasSleepers)
    }

    @Test func theWaveNeverFallsFarBehindTheSound() async {
        let w = World(said("Hello."))
        w.controller.handle(.start)
        let buffer = [Float](repeating: 0.2, count: 4_800)
        for _ in 0..<5 { w.speak(buffer) }
        await w.until("all of it arrived") { w.model.elapsed == 1.5 }
        // One buffer's worth and one more are waiting, however many came at once.
        for n in 2...11 {
            await w.until("a level is waiting") { w.levelClock.hasSleepers }
            w.levelClock.advance(by: .milliseconds(34))
            await w.until("level \(n)") { w.model.levels.count == n }
        }
        await w.until("nothing more is waiting") { !w.levelClock.hasSleepers }
        #expect(w.model.levels.count == 11)
    }

    @Test(arguments: [HotkeyAction.stop, .discard])
    func nothingIsLeftWaitingWhenTheRecordingEnds(by action: HotkeyAction) async {
        let w = World(said("Hello."))
        w.controller.handle(.start)
        w.speak()
        await w.until("a level is waiting") { w.levelClock.hasSleepers }
        w.controller.handle(action)
        await w.until("the pacing stopped") { !w.levelClock.hasSleepers }
        let shown = w.model.levels
        w.levelClock.advance(by: .seconds(1))
        await w.settle()
        #expect(w.model.levels == shown)
    }

    /// Everything the main thread does for the sound, one level at a time. No window and no microphone.
    @Test func aLevelCostsTheMainThreadLittle() async {
        let w = World(said("Hello."))
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.controller.handle(.discard)
        w.controller.handle(.start)
        let buffer = [Float](repeating: 0.2, count: 533)
        // The main thread's own processor time, so a busy Mac doesn't count against it.
        let began = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<3_000 { w.speak(buffer) }
        // 3,000 levels are 99.9 s of sound.
        await w.until("all of it arrived") { w.model.elapsed >= 99.9 }
        let each = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - began) / 1_000 / 3_000
        print(String(format: "one level costs the main thread %.0f µs at most; at 30 a second that is %.2f ms a second", each, each * 30 / 1_000))
        // Under 1 ms each is under 3% of the main thread.
        #expect(each < 1_000)
    }

    // a slip of the hand
    @Test func aDiscardLeavesNothingBehind() async {
        let w = World(said("Secret."))
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.controller.handle(.discard)
        #expect(!w.model.isRecording)
        await w.until("cancelled") { await w.session(0).isCancelled }
        await w.settle()
        #expect(w.paster.pasted.isEmpty)
        #expect(w.store.all.isEmpty)
        #expect(w.model.pill == .hidden)
        #expect(!w.recorder.isRecording)
    }

    // Esc
    @Test func escKeepsTheTextWithoutPasting() async {
        let w = World(said("Um, keep this."))
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.controller.handle(.cancel)
        #expect(!w.model.isRecording)
        await w.until("said") { w.model.pill == .message("Saved, not pasted") }
        // With the last texts and in the totals, like any other.
        #expect(w.store.all.map(\.text) == ["Keep this."])
        #expect(w.store.all.first?.words == 2)
        #expect(w.store.all.first?.seconds == 1)
        #expect(w.model.recent.map(\.text) == ["Keep this."])
        #expect(w.paster.pasted.isEmpty)
        // Nothing of the clipboard is touched.
        #expect(w.paster.prepared == 0)
        #expect(!w.recorder.isRecording)
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(2000))
        await w.until("gone") { w.model.pill == .hidden }
    }

    @Test(arguments: [SpeechOutcome.quiet, said("Um.")])
    func escWithNothingSaidGoesWithoutAWord(outcome: SpeechOutcome) async {
        let w = World(outcome)
        let told = Told()
        w.controller.onDictating = { told.values.append($0) }
        w.controller.handle(.start)
        w.controller.handle(.cancel)
        await w.until("over") { told.values == [true, false] }
        #expect(w.model.pill == .hidden)
        #expect(w.store.all.isEmpty)
        #expect(w.paster.pasted.isEmpty)
    }

    @Test(arguments: [
        (SpeechOutcome.failed, false, "Couldn't transcribe that. Please try again."),
        (said("Hello."), true, "Couldn't save to History."),
    ])
    func escStillSaysAFailure(outcome: SpeechOutcome, saveFails: Bool, message: String) async {
        let w = World(outcome, saveFails: saveFails)
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        await w.until("said") { w.model.pill == .message(message) }
    }

    @Test func aNewRecordingAfterEscKeepsTheOrder() async {
        // The two sessions are made in the background, in no fixed order, so each is known by what it heard.
        let w = World(nil, nil)
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        w.controller.handle(.start)
        #expect(w.model.isRecording)
        w.speak(second + second)
        await w.until("recording") { w.model.pill == .recording }
        w.controller.handle(.stop)
        let first = await w.session(heard: 16_000), later = await w.session(heard: 32_000)
        await w.until("both finishing") {
            let a = await first.isFinishing, b = await later.isFinishing
            return a && b
        }
        // The later one's text is ready first, and waits.
        await later.answer(said("The second."))
        await w.settle()
        #expect(w.paster.pasted.isEmpty)
        await first.answer(said("The first."))
        await w.until("both saved") { w.store.all.count == 2 }
        #expect(w.store.all.map(\.text) == ["The first.", "The second."])
        #expect(w.paster.pasted == ["The second."])
    }

    @Test(arguments: [false, true]) func quittingOrSleepingRightAfterEscSavesItOnce(quitting: Bool) async {
        let w = World(nil)
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        let q = Quit()
        if quitting {
            #expect(w.controller.saveBeforeQuitting { q.times += 1 })
        } else {
            w.controller.systemWillSleep()
        }
        await w.session(0).answer(said("Only once."))
        await w.until("saved") { w.store.all.count == 1 }
        if quitting { await w.until("quit") { q.times == 1 } }
        await w.settle()
        #expect(w.store.all.map(\.text) == ["Only once."])
        #expect(w.paster.pasted.isEmpty)
    }

    @Test func theEscSignGivesWayToANewRecordingAtOnce() async {
        let w = World(said("Keep this."), nil)
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        await w.until("said") { w.model.pill == .message("Saved, not pasted") }
        w.controller.handle(.start)
        #expect(w.model.pill == .waitingForSound)
        w.speak()
        await w.until("its own wave") { w.model.pill == .recording }
        // It doesn't come back once that recording is gone.
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
        #expect(w.store.all.map(\.text) == ["Keep this."])
    }

    @Test func theEscSignNeverComesOverARunningRecording() async {
        let w = World(nil)
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        await w.session(0).answer(said("Keep this."))
        // The last texts are read after the save, so the sign has had its chance by then.
        await w.until("saved") { w.model.recent.count == 1 }
        await w.settle()
        #expect(w.model.pill == .recording)
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
    }

    @Test(arguments: [
        (SpeechOutcome.failed, false, "Couldn't transcribe that. Please try again."),
        (said("Hello."), true, "Couldn't save to History."),
    ])
    func aFailureAfterEscIsSaidOverTheNextRecording(outcome: SpeechOutcome, saveFails: Bool, message: String) async {
        let w = World(nil, saveFails: saveFails)
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        await w.session(0).answer(outcome)
        await w.until("said") { w.model.pill == .message(message) }
        #expect(w.model.isRecording)
    }

    @Test func theEscSignWaitsForOlderNews() async {
        let w = World(.failed, said("Keep this."))
        await w.dictate()
        await w.until("news") { w.model.pill == .message("Couldn't transcribe that. Please try again.") }
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.cancel)
        await w.until("saved") { w.store.all.count == 1 }
        await w.settle()
        #expect(w.model.pill == .message("Couldn't transcribe that. Please try again."))
        await w.pass(.milliseconds(1000))
        await w.until("then the sign") { w.model.pill == .message("Saved, not pasted") }
    }

    // overlap
    @Test func overlappingDictationsPasteInTheOrderSpoken() async {
        let w = World(nil, nil)
        await w.dictate()
        await w.until("first finishing") { await w.session(0).isFinishing }
        w.controller.handle(.start)
        #expect(w.model.isRecording)
        #expect(w.recorder.asked.count == 2)
        w.speak()
        await w.until("second recording") { w.model.pill == .recording }
        w.controller.handle(.stop)
        await w.until("second finishing") { await w.session(1).isFinishing }
        await w.session(1).answer(said("Second."))
        await w.settle()
        #expect(w.paster.pasted.isEmpty)
        await w.session(0).answer(said("First."))
        await w.until("both saved") { w.store.all.count == 2 }
        #expect(w.paster.pasted == ["First", "Second"])
        #expect(w.store.all.map(\.text) == ["First", "Second"])
    }

    @Test func aNewRecordingRightAfterStoppingIsNotTheOneThatStops() async {
        let w = World(said("One."), said("Two words."))
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(.stop)
        w.controller.handle(.start)
        #expect(w.recorder.log == ["start", "stop", "start"])
        #expect(w.model.isRecording)
        w.speak()
        w.controller.handle(.discard)
        w.controller.handle(.start)
        #expect(w.recorder.log == ["start", "stop", "start", "stop", "start"])
        await w.until("first pasted") { w.paster.pasted == ["One"] }
        #expect(await w.session(0).samples == 16_000)
    }

    @Test func finishingTheFirstDoesNotHideTheSecondsPill() async {
        let w = World(nil, said("Second one."))
        await w.dictate()
        await w.until("first finishing") { await w.session(0).isFinishing }
        w.controller.handle(.start)
        w.speak()
        await w.until("second recording") { w.model.pill == .recording }
        await w.session(0).answer(said("First one."))
        await w.until("first pasted") { w.paster.pasted == ["First one."] }
        w.clock.advance(by: .seconds(5))
        await w.settle()
        #expect(w.model.pill == .recording)
        #expect(w.model.isRecording)
    }

    // news about one dictation while the next one records
    @Test(arguments: [
        (SpeechOutcome.failed, PasteResult.pasted, false, "Couldn't transcribe that. Please try again."),
        (.quiet, .pasted, false, "No speech heard"),
        (said("Hello there."), .locked, false, "Not pasted. Saved to History."),
        (said("Hello there."), .locked, true, "Copied, but not saved to History."),
        (said("Hello there."), .noPermission, false, "Can't paste. Text is on the clipboard."),
    ])
    func newsAboutTheFirstShowsWhileTheSecondRecords(
        outcome: SpeechOutcome, paste: PasteResult, saveFails: Bool, message: String
    ) async {
        let w = World(nil, said("Second one."), saveFails: saveFails)
        w.paster.result = paste
        await w.dictate()
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        await w.session(0).answer(outcome)
        await w.until("news") { w.model.pill == .message(message) }
        #expect(w.model.isRecording)

        // The recording goes on underneath.
        w.speak()
        await w.until("the clock goes on") { w.model.elapsed == 2 }
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(1900))
        await w.settle()
        #expect(w.model.pill == .message(message))
        await w.pass(.milliseconds(200))
        await w.until("recording again") { w.model.pill == .recording }
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
    }

    @Test func newsIsReadableEvenIfTheNextOneIsPastedRightAfter() async {
        let w = World(nil, nil)
        await w.dictate()
        _ = await w.session(0)
        await w.dictate()
        await w.session(0).answer(.failed)
        let news = PillState.message("Couldn't transcribe that. Please try again.")
        await w.until("news") { w.model.pill == news }
        await w.session(1).answer(said("Second one."))
        await w.until("pasted") { w.paster.pasted == ["Second one."] }
        await w.settle()
        #expect(w.model.pill == news)
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(1900))
        await w.settle()
        #expect(w.model.pill == news)
        await w.pass(.milliseconds(200))
        await w.until("pill goes away") { w.model.pill == .hidden }
    }

    @Test func twoPiecesOfNewsAreShownOneAfterTheOther() async {
        let w = World(nil, nil)
        await w.dictate()
        _ = await w.session(0)
        await w.dictate()
        await w.session(0).answer(.failed)
        await w.session(1).answer(.quiet)
        await w.until("first") { w.model.pill == .message("Couldn't transcribe that. Please try again.") }
        await w.settle()
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(2000))
        await w.until("second") { w.model.pill == .message("No speech heard") }
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(2000))
        await w.until("pill goes away") { w.model.pill == .hidden }
    }

    @Test(arguments: [HotkeyAction.stop, .discard]) func newsGivesWayToANewRecordingAfterASecond(action: HotkeyAction) async {
        let w = World(.failed, nil)
        await w.dictate()
        let news = PillState.message("Couldn't transcribe that. Please try again.")
        await w.until("news") { w.model.pill == news }
        await w.pass(.milliseconds(400))
        w.controller.handle(.start)
        #expect(w.model.pill == news)
        #expect(w.model.isRecording)
        await w.pass(.milliseconds(500))
        await w.settle()
        #expect(w.model.pill == news)
        await w.pass(.milliseconds(100))
        await w.until("the recording shows") { w.model.pill == .waitingForSound }
        w.controller.handle(action)
        await w.until("moved on") { w.model.pill == (action == .stop ? .transcribing : .hidden) }
        if action == .stop { await w.session(1).answer(.quiet) }
    }

    @Test func newsThatWasAlreadyReadableGivesWayAtOnce() async {
        let w = World(.failed)
        await w.dictate()
        await w.until("news") { w.model.pill == .message("Couldn't transcribe that. Please try again.") }
        await w.pass(.milliseconds(1000))
        // Without a new recording it stays its full 3 seconds.
        await w.settle()
        #expect(w.model.pill == .message("Couldn't transcribe that. Please try again."))
        w.controller.handle(.start)
        #expect(w.model.pill == .waitingForSound)
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
    }

    @Test func stoppingRightAwayStillLeavesTheNewsItsSecond() async {
        let w = World(.failed)
        await w.dictate()
        let news = PillState.message("Couldn't transcribe that. Please try again.")
        await w.until("news") { w.model.pill == news }
        w.controller.handle(.start)
        w.controller.handle(.discard)
        #expect(w.model.pill == news)
        await w.pass(.milliseconds(1000))
        await w.until("gone") { w.model.pill == .hidden }
    }

    @Test func aMissingMicrophoneIsNamedBesideOlderNews() async {
        let w = World(.failed, nil)
        await w.dictate()
        let news = PillState.message("Couldn't transcribe that. Please try again.")
        await w.until("news") { w.model.pill == news }
        w.settings.microphoneUID = "unplugged"
        w.controller.handle(.start)
        #expect(w.model.pill == news)
        #expect(w.model.microphoneNote == "Using MacBook Microphone")
        w.speak()
        await w.pass(.milliseconds(1000))
        // Straight from the news to the recording's own wave.
        await w.until("recording") { w.model.pill == .recording }
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
        #expect(w.model.microphoneNote == nil)
    }

    @Test func pastedIsNotShownOverARecording() async {
        let w = World(nil, nil)
        await w.dictate()
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        await w.session(0).answer(said("First one."))
        await w.until("saved") { w.store.all.count == 1 }
        await w.settle()
        #expect(w.model.pill == .recording)
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
    }

    // quiet, failed, empty
    @Test(arguments: [
        (SpeechOutcome.quiet, "No speech heard"),
        (.failed, "Couldn't transcribe that. Please try again."),
        (said("Um."), "No speech heard"),
    ])
    func nothingToPasteSaysWhy(outcome: SpeechOutcome, message: String) async {
        let w = World(outcome)
        await w.dictate()
        await w.until("message") { w.model.pill == .message(message) }
        await w.settle()
        #expect(w.paster.pasted.isEmpty)
        #expect(w.store.all.isEmpty)
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(1900))
        await w.settle()
        #expect(w.model.pill == .message(message))
        await w.pass(.milliseconds(200))
        await w.until("pill goes away") { w.model.pill == .hidden }
    }

    // gap
    @Test func aGapIsPastedAndSaved() async {
        let w = World(said("One [missing] three.", gap: true))
        await w.dictate()
        await w.until("saved") { w.store.all.count == 1 }
        #expect(w.paster.pasted == ["One [missing] three."])
        #expect(w.store.all.first?.text == "One [missing] three.")
    }

    // paste results
    @Test func aLockedScreenSavesToHistoryAndPastesNothing() async {
        let w = World(said("Hello there."))
        w.paster.result = .locked
        await w.dictate()
        await w.until("saved") { w.store.all.count == 1 }
        await w.until("message") { w.model.pill == .message("Not pasted. Saved to History.") }
    }

    @Test func aMissingPermissionSaysWhereTheTextIs() async {
        let w = World(said("Hello there."))
        w.paster.result = .noPermission
        await w.dictate()
        // Said once History has answered, so the sentence is true.
        await w.until("message") { w.model.pill == .message("Can't paste. Text is on the clipboard.") }
        #expect(w.model.problem == .keyAccess)
    }

    // a text nobody read
    @Test func aTextNobodyReadSaysItIsInHistory() async {
        let w = World(said("Hello there."))
        w.paster.reads = [false]
        w.paster.isUndecided = true
        await w.dictate()
        // Saving doesn't wait for the answer, and "Pasted" isn't claimed yet.
        await w.until("saved") { w.store.all.count == 1 }
        await w.settle()
        #expect(w.model.pill == .transcribing)
        w.paster.isUndecided = false
        await w.until("message") { w.model.pill == .message("Not pasted. Saved to History.") }
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(2000))
        await w.until("pill goes away") { w.model.pill == .hidden }
        #expect(w.store.all.count == 1)
        #expect(w.paster.pasted.count == 1)
    }

    @Test func aTextNobodyReadThatWasNotSavedEitherSaysThat() async {
        let w = World(said("Hello there."), saveFails: true)
        w.paster.reads = [false]
        await w.dictate()
        await w.until("message") { w.model.pill == .message("Couldn't save to History.") }
    }

    @Test func aTextNobodyReadIsMentionedOverTheNextRecording() async {
        let w = World(said("First one."), nil)
        w.paster.reads = [false]
        w.paster.isUndecided = true
        await w.dictate()
        await w.until("sent") { w.paster.pasted.count == 1 }
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.paster.isUndecided = false
        await w.until("message") { w.model.pill == .message("Not pasted. Saved to History.") }
        #expect(w.model.isRecording)
        await w.pass(.milliseconds(1000))
        await w.settle()
        await w.pass(.milliseconds(2000))
        await w.until("recording again") { w.model.pill == .recording }
        w.controller.handle(.discard)
    }

    @Test func theNextTextDoesNotWaitForTheAnswer() async {
        let w = World(said("First one."), said("Second one."))
        w.paster.reads = [false, true]
        w.paster.isUndecided = true
        await w.dictate()
        await w.until("first sent") { w.paster.pasted.count == 1 }
        await w.dictate()
        await w.until("second sent") { w.paster.pasted == ["First one.", "Second one."] }
        await w.until("both saved") { w.store.all.count == 2 }
        w.paster.isUndecided = false
        // The news isn't pushed aside by the second one's "Pasted".
        await w.until("message") { w.model.pill == .message("Not pasted. Saved to History.") }
        await w.settle()
        #expect(w.model.pill == .message("Not pasted. Saved to History."))
    }

    // five quiet minutes
    /// Every row of the plan's table that ends in words.
    @Test(arguments: [
        (PasteResult.pasted, PasteOutcome.readAndLeft, false, "Copied too, in case it wasn't pasted."),
        (.pasted, .readAndLeft, true, "Copied, but not saved to History."),
        (.pasted, .leftOnClipboard, false, "Nowhere to paste. Copied, so press ⌘V."),
        (.pasted, .leftOnClipboard, true, "Copied, but not saved to History."),
        (.pasted, .replaced, false, "Not pasted. Saved to History."),
        (.pasted, .replaced, true, "Couldn't save to History."),
        (.noPermission, .read, false, "Can't paste. Text is on the clipboard."),
        (.noPermission, .read, true, "Copied, but not saved to History."),
        (.locked, .read, false, "Not pasted. Saved to History."),
        (.locked, .read, true, "Copied, but not saved to History."),
    ])
    func theMessageIsTrue(result: PasteResult, outcome: PasteOutcome, saveFails: Bool, message: String) async {
        let w = World(said("Hello there."), saveFails: saveFails)
        w.paster.result = result
        w.paster.reads = [outcome == .read || outcome == .readAndLeft]
        w.paster.read = outcome == .readAndLeft ? .readAndLeft : .read
        w.paster.unread = outcome == .leftOnClipboard ? .leftOnClipboard : .replaced
        await w.dictate()
        await w.until("message") { w.model.pill == .message(message) }
    }

    /// Much later, a copy would overwrite something else without a warning.
    @Test(arguments: [true, false]) func quittingAndSleepDontCopy(isQuit: Bool) async {
        let w = World(said("Hello there."))
        w.controller.handle(.start)
        w.speak()
        await w.until("heard") { w.model.elapsed == 1 }
        if isQuit {
            _ = w.controller.saveBeforeQuitting {}
        } else {
            w.controller.systemWillSleep()
        }
        await w.until("saved") { w.store.all.count == 1 }
        await w.settle()
        #expect(w.paster.pasted.isEmpty)
    }

    @Test(arguments: [false, true]) func theMessageIsTrueWhenNothingWasPasted(saveFails: Bool) async {
        let w = World(said("Hello there."), saveFails: saveFails)
        w.paster.reads = [false]
        w.paster.unread = .leftOnClipboard
        await w.dictate()
        let message = saveFails ? "Copied, but not saved to History." : "Nowhere to paste. Copied, so press ⌘V."
        await w.until("message") { w.model.pill == .message(message) }
    }

    private let stopped = PillState.message("Stopped after 5 quiet minutes. Saved to History.")

    @Test func fiveQuietMinutesStopAToggledRecording() async {
        let w = World(said("Before the silence."))
        w.controller.handle(.start)
        w.speak()
        for _ in 0..<299 { w.speak(quietSecond) }
        await w.until("all heard") { w.model.elapsed == 300 }
        #expect(w.model.isRecording)
        w.speak(quietSecond)
        await w.until("saved") { w.store.all.count == 1 }
        #expect(w.paster.pasted.isEmpty)
        #expect(!w.model.isRecording)
        await w.until("message") { w.model.pill == stopped }
    }

    @Test func aWordAtFourFiftyNineStartsTheCountAgain() async {
        let w = World(said("Still here."))
        w.controller.handle(.start)
        for _ in 0..<299 { w.speak(quietSecond) }
        w.speak()
        for _ in 0..<299 { w.speak(quietSecond) }
        await w.until("all heard") { w.model.elapsed == 599 }
        #expect(w.model.isRecording)
        w.speak(quietSecond)
        await w.until("stopped") { !w.model.isRecording }
    }

    @Test func holdModeIsNeverStoppedForSilence() async {
        let w = World(said("Held."))
        w.settings.mode = .hold
        w.controller.handle(.start)
        for _ in 0..<310 { w.speak(quietSecond) }
        await w.until("all heard") { w.model.elapsed == 310 }
        #expect(w.model.isRecording)
    }

    @Test func fiveQuietMinutesWithNoSpeechAtAllDoesNotClaimToHaveSavedIt() async {
        let w = World(.quiet)
        w.controller.handle(.start)
        for _ in 0..<300 { w.speak(quietSecond) }
        await w.until("message") { w.model.pill == .message("No speech heard") }
        #expect(w.store.all.isEmpty)
    }

    // sleep, clicks
    @Test func sleepSavesToHistoryOnly() async {
        let w = World(said("Half a thought."))
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.controller.systemWillSleep()
        await w.until("saved") { w.store.all.count == 1 }
        #expect(w.paster.pasted.isEmpty)
        #expect(!w.model.isRecording)
    }

    /// After waking up, another app may be in front.
    @Test func sleepBeforeTheTextIsReadyAlsoSavesToHistoryOnly() async {
        let w = World(nil, nil, said("After waking."))
        await w.dictate()
        _ = await w.session(0)
        await w.dictate()
        await w.until("both finishing") {
            let first = await w.session(0).isFinishing, second = await w.session(1).isFinishing
            return first && second
        }
        w.controller.systemWillSleep()
        await w.session(0).answer(said("Said before sleep."))
        await w.session(1).answer(said("This one too."))
        await w.until("saved") { w.store.all.count == 2 }
        #expect(w.paster.pasted.isEmpty)
        await w.until("pill goes away") { w.model.pill == .hidden }

        await w.dictate()
        await w.until("pasted again") { w.paster.pasted == ["After waking."] }
    }

    @Test func aClickStopsAndPastes() async {
        let w = World(said("Clicked to stop."))
        w.controller.stopFromClick()
        #expect(w.recorder.asked.isEmpty)
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.controller.stopFromClick()
        await w.until("pasted") { w.paster.pasted == ["Clicked to stop."] }
    }

    // Long work waits while a dictation runs.
    @MainActor private final class Told { var values: [Bool] = [] }

    @Test func aDictationIsToldFromItsStartUntilItsTextIsDelivered() async {
        let w = World(nil)
        let told = Told()
        w.controller.onDictating = { told.values.append($0) }
        w.controller.handle(.start)
        #expect(told.values == [true])
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.controller.handle(.stop)
        await w.settle()
        #expect(told.values == [true])
        await w.session(0).answer(said("Now it is done."))
        await w.until("delivered") { told.values == [true, false] }
        #expect(w.paster.pasted == ["Now it is done."])
    }

    @Test func overlappingDictationsAreOneStretch() async {
        let w = World(nil, said("Second."))
        let told = Told()
        w.controller.onDictating = { told.values.append($0) }
        await w.dictate()
        await w.dictate()
        await w.settle()
        #expect(told.values == [true])
        await w.session(0).answer(said("First."))
        await w.until("both delivered") { told.values == [true, false] }
    }

    @Test(arguments: [HotkeyAction.cancel, .discard, .stop]) func aDictationThatEndsWithNoTextIsOverToo(action: HotkeyAction) async {
        let w = World(.quiet)
        let told = Told()
        w.controller.onDictating = { told.values.append($0) }
        w.controller.handle(.start)
        w.controller.handle(action)
        await w.until("over") { told.values == [true, false] }
    }

    // quit
    @MainActor private final class Quit {
        var times = 0
        /// What was in History at that moment.
        var saved: [String] = []
    }

    private func quit(_ w: World, _ q: Quit) -> Bool {
        w.controller.saveBeforeQuitting {
            q.times += 1
            q.saved = w.store.all.map(\.text)
        }
    }

    @Test func quittingWhileRecordingSavesToHistoryAndThenQuits() async {
        let w = World(said("We kept it."), saveTakes: 0.2)
        let q = Quit()
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        #expect(quit(w, q))
        #expect(!w.model.isRecording)
        await w.until("quit") { q.times == 1 }
        #expect(q.saved == ["We kept it."])
        #expect(w.paster.pasted.isEmpty)
        #expect(!w.recorder.isRecording)
        // Asked again by the quit that follows: nothing left to wait for.
        #expect(!quit(w, q))
    }

    @Test func quittingWithNothingRecordingOrTranscribingIsImmediate() async {
        let w = World(said("Already done."))
        let q = Quit()
        #expect(!quit(w, q))
        await w.dictate()
        await w.until("delivered") { w.model.pill == .pasted(words: 2) }
        await w.settle()
        #expect(q.times == 0)
    }

    @Test func quittingWaitsForADictationThatIsStillBeingTranscribed() async {
        let w = World(nil)
        let q = Quit()
        await w.dictate()
        #expect(quit(w, q))
        await w.settle()
        #expect(q.times == 0)
        await w.session(0).answer(said("Said just before."))
        await w.until("quit") { q.times == 1 }
        #expect(q.saved == ["Said just before."])
        #expect(w.paster.pasted.isEmpty)
    }

    @Test func quittingGivesUpOnAStuckTranscriptionAfterFiveSeconds() async {
        let w = World(nil)
        let q = Quit()
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        #expect(quit(w, q))
        await w.pass(.milliseconds(4_900))
        await w.settle()
        #expect(q.times == 0)
        await w.pass(.milliseconds(100))
        await w.until("quit") { q.times == 1 }
    }

    /// Each request is answered: a shutdown that arrives after Quit must not wait for a reply that never comes.
    /// Quit can be pressed again, and so can the shortcut, while the words are still being saved.
    @Test func nothingNewHappensWhileQuitting() async {
        let w = World(nil)
        let q = Quit(), again = Quit()
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        #expect(quit(w, q))
        #expect(quit(w, again))
        w.controller.handle(.start)
        #expect(!w.model.isRecording)
        await w.session(0).answer(said("Kept."))
        await w.until("quit") { q.times == 1 }
        #expect(again.times == 1)
        #expect(w.store.all.count == 1)
    }

    @Test func actionsThatDoNotFitAreIgnored() async {
        let w = World(said("Once only."))
        w.controller.handle(.stop)
        w.controller.handle(.discard)
        #expect(w.model.pill == .hidden)
        w.controller.handle(.start)
        w.controller.handle(.start)
        #expect(w.recorder.asked.count == 1)
        #expect(await w.engine.sessions.count <= 1)
    }

    // microphones
    @Test func aMicrophoneLostMidwayPastesWhatWasCaptured() async {
        let w = World(said("What I had."))
        w.controller.handle(.start)
        w.speak()
        await w.until("recording") { w.model.pill == .recording }
        w.recorder.onInterrupted?()
        await w.until("pasted") { w.paster.pasted == ["What I had."] }
        #expect(!w.model.isRecording)
        #expect(w.recorder.asked.count == 1)
    }

    @Test func aMissingMicrophoneIsNamedBesideThePillForThreeSeconds() async {
        let w = World(said("Hello there."))
        w.settings.microphoneUID = "unplugged"
        var seen: [PillState] = []
        w.controller.handle(.start)
        seen.append(w.model.pill)
        #expect(w.model.microphoneNote == "Using MacBook Microphone")
        #expect(w.model.isRecording)
        w.speak()
        await w.until("heard") { w.model.elapsed == 1 }
        seen.append(w.model.pill)
        await w.pass(.milliseconds(2900))
        await w.settle()
        #expect(w.model.microphoneNote == "Using MacBook Microphone")
        await w.pass(.milliseconds(200))
        await w.until("the note has gone") { w.model.microphoneNote == nil }
        seen.append(w.model.pill)
        // The pill goes as with a connected one: waiting for the sound, then its wave, and nothing else.
        #expect(seen == [.waitingForSound, .recording, .recording])
        #expect(w.recorder.asked == ["unplugged"])
        w.controller.handle(.stop)
        await w.until("pasted") { w.paster.pasted == ["Hello there."] }
        #expect(await w.session(0).samples == 16_000)
    }

    @Test(arguments: [HotkeyAction.stop, .cancel, .discard]) func theNoteGoesWithItsRecording(action: HotkeyAction) async {
        let w = World(said("Hello there."))
        w.settings.microphoneUID = "unplugged"
        w.controller.handle(.start)
        #expect(w.model.microphoneNote == "Using MacBook Microphone")
        w.controller.handle(action)
        #expect(w.model.microphoneNote == nil)
    }

    @Test func theNoteComesOnceUntilTheChosenMicrophoneHasBeenBack() async {
        let w = World()
        w.settings.microphoneUID = "usb"
        /// What one whole recording says beside the pill.
        func record() async -> String? {
            w.controller.handle(.start)
            let note = w.model.microphoneNote
            w.speak()
            await w.until("recording") { w.model.elapsed == 1 }
            w.controller.handle(.discard)
            return note
        }
        w.usb(isPluggedIn: false)
        #expect(await record() == "Using MacBook Microphone")
        #expect(await record() == nil)
        #expect(await record() == nil)
        w.usb(isPluggedIn: true)
        #expect(await record() == nil)
        w.usb(isPluggedIn: false)
        #expect(await record() == "Using MacBook Microphone")
        #expect(await record() == nil)
        // Another chosen microphone that is missing is news of its own.
        w.settings.microphoneUID = "unplugged"
        #expect(await record() == "Using MacBook Microphone")
    }

    /// Another USB port gives the same microphone another identifier.
    @Test func theChosenMicrophoneUnderAnotherIdentifierIsNotNamed() {
        let w = World(said("Hello there."))
        w.settings.microphoneUID = "old-port"
        w.settings.microphoneName = "MacBook Microphone"
        w.controller.handle(.start)
        #expect(w.model.pill == .waitingForSound)
        #expect(w.model.microphoneNote == nil)
        w.controller.handle(.discard)
    }

    @Test(arguments: [nil, "usb"]) func theMicrophoneThatWasAskedForIsNotNamed(uid: String?) {
        let w = World(said("Hello there."))
        w.settings.microphoneUID = uid
        w.controller.handle(.start)
        #expect(w.model.pill == .waitingForSound)
        #expect(w.model.microphoneNote == nil)
    }

    @Test(arguments: [HotkeyAction.stop, .discard]) func stoppingWithAReplacedMicrophoneGoesStraightOn(action: HotkeyAction) async {
        let w = World(nil)
        w.settings.microphoneUID = "unplugged"
        w.controller.handle(.start)
        w.speak()
        w.controller.handle(action)
        #expect(!w.model.isRecording)
        await w.until("pill moved on") { w.model.pill == (action == .stop ? .transcribing : .hidden) }
        if action == .stop {
            await w.until("finishing") { await w.session(0).isFinishing }
            await w.session(0).answer(.quiet)
        }
    }

    @Test func interruptedBeforeAnySoundTriesTheDefaultOnceAndNamesItBesideThePill() async {
        let w = World(said("Hello there."), said("Once more."))
        w.settings.microphoneUID = "usb"
        w.controller.handle(.start)
        #expect(w.model.microphoneNote == nil)
        w.recorder.onInterrupted?()
        await w.until("default tried") { w.recorder.asked == ["usb", nil] }
        // Not macOS's default as such, which may be the silent one: the recorder is told to pick another.
        #expect(w.recorder.anothers == 1)
        #expect(w.model.microphoneNote == "Using MacBook Microphone")
        #expect(w.model.pill == .waitingForSound)
        #expect(w.model.isRecording)
        w.speak()
        await w.until("its wave") { w.model.pill == .recording }
        w.controller.handle(.stop)
        await w.until("pasted") { w.paster.pasted == ["Hello there."] }

        // Still plugged in and still silent: it was said once.
        w.controller.handle(.start)
        w.recorder.onInterrupted?()
        await w.until("default tried again") { w.recorder.anothers == 2 }
        #expect(w.model.microphoneNote == nil)
        w.speak()
        w.controller.handle(.stop)
        await w.until("pasted again") { w.paster.pasted.count == 2 }
    }

    /// With the Mac's default chosen there is no microphone of the user's to miss.
    @Test func aDefaultThatBreaksOffIsReplacedWithoutAWord() async {
        let w = World(said("Hello there."))
        w.controller.handle(.start)
        w.recorder.onInterrupted?()
        await w.until("another tried") { w.recorder.anothers == 1 }
        #expect(w.model.microphoneNote == nil)
        #expect(w.model.pill == .waitingForSound)
        w.controller.handle(.discard)
    }

    /// Some microphones send near silence until someone speaks.
    @Test func nearSilenceCountsAsSoundArrivingAndNothingIsDropped() async {
        let w = World(said("First word kept."))
        w.controller.handle(.start)
        w.speak([Float](repeating: 0.00003, count: 160))
        await w.until("recording") { w.model.pill == .recording }
        w.speak([Float](repeating: 0.00003, count: 8_000))
        w.speak()
        w.controller.handle(.stop)
        await w.until("pasted") { w.paster.pasted == ["First word kept."] }
        #expect(await w.session(0).samples == 160 + 8_000 + 16_000)
        #expect(w.recorder.asked.count == 1)
    }

    @Test func ifTheDefaultFailsTooThePillSaysSo() async {
        let w = World(said("Hello there."))
        w.settings.microphoneUID = "usb"
        w.controller.handle(.start)
        w.recorder.onInterrupted?()
        await w.until("default tried") { w.recorder.asked.count == 2 }
        w.recorder.onInterrupted?()
        await w.until("message") { w.model.pill == .message("Couldn't open the microphone.") }
        #expect(w.model.problem == .microphone)
        #expect(!w.model.isRecording)
        await w.settle()
        #expect(w.recorder.asked.count == 2)
        #expect(w.paster.pasted.isEmpty && w.store.all.isEmpty)
        #expect(!w.recorder.isRecording)
    }

    @Test func theMicrophoneProblemGoesAwayOnceSoundArrives() async {
        let w = World(said("Back again."))
        w.model.problem = .microphone
        w.controller.handle(.start)
        #expect(w.model.problem == .microphone)
        w.speak()
        await w.until("solved") { w.model.problem == nil }
    }

    @Test func noMicrophoneAtAllSaysSo() {
        let w = World()
        w.recorder.names = [:]
        w.controller.handle(.start)
        #expect(w.model.pill == .message("Couldn't open the microphone."))
        #expect(w.model.problem == .microphone)
        #expect(!w.model.isRecording)
    }

    // model still loading
    @Test func aLoadingModelStillRecordsAndPastesWhenReady() async {
        let w = World(nil)
        await w.engine.setReady(false)
        await w.dictate()
        await w.until("loading") { w.model.pill == .loadingModel }
        await w.session(0).answer(said("Worth the wait."))
        await w.until("pasted") { w.paster.pasted == ["Worth the wait."] }
    }

    @Test func aReadyModelShowsTranscribing() async {
        let w = World(nil)
        await w.dictate()
        await w.until("transcribing") { w.model.pill == .transcribing }
        await w.session(0).answer(.quiet)
    }

    // slow save
    @Test func aSlowSaveNeverDelaysThePaste() async {
        let w = World(said("First one."), said("Second one."), saveIsHeld: true)
        await w.dictate()
        await w.until("first pasted") { w.paster.pasted.count == 1 }
        await w.dictate()
        await w.until("second pasted") { w.paster.pasted.count == 2 }
        #expect(w.store.all.isEmpty, "both were pasted while the first save had not ended")
        w.store.open()
        await w.until("both saved") { w.store.all.count == 2 }
        #expect(w.store.all.map(\.text) == ["First one.", "Second one."])
    }

    @Test func aFailedSaveStillPastesAndNeverClaimsToHaveSaved() async {
        let pasted = World(said("Hello there."), saveFails: true)
        await pasted.dictate()
        await pasted.until("pasted") { pasted.model.pill == .pasted(words: 2) }

        let locked = World(said("Hello there."), saveFails: true)
        locked.paster.result = .locked
        await locked.dictate()
        await locked.until("message") { locked.model.pill == .message("Copied, but not saved to History.") }
    }

    @Test func recentTextsAreRefreshedAfterSaving() async {
        let w = World(said("Hello there."))
        await w.dictate()
        await w.until("shown") { w.model.recent.map(\.text) == ["Hello there."] }
    }
}
