import Accelerate
import Contracts
import Foundation
import Platform
import TextRules
import os

/// Connects the shortcut, the microphone, the speech engine, the paste and the history.
@MainActor public final class DictationController {
    /// Five minutes of 100 ms blocks.
    private static let mostQuietBlocks = 3_000
    private nonisolated static let recentShown = 4

    private let model: AppModel
    private let engine: any SpeechEngine
    private let recorder: any Recording
    private let paster: any Pasting
    private let store: any DictationStore
    private let settings: () -> AppSettings
    private let clock: any Clock<Duration>
    /// Spaces out the wave's levels when one buffer holds several.
    private let levelClock: any Clock<Duration>
    private let isConnected: (String) -> Bool
    /// The chosen microphone that was said to be missing. Not saved: a new start of the app may say it again.
    private var saidMissing: String?
    private var noteEnds: Task<Void, Never>?

    /// The recording that is running now.
    private var current: Take?
    /// Recordings that have stopped but aren't delivered yet.
    private var unfinished = 0
    private var isModelLoading = false
    /// How often the Mac has gone to sleep.
    private var sleeps = 0
    /// The last dictation to be delivered. The next one waits for it, so texts paste in the order they were spoken.
    private var lastDelivery: Task<Void, Never>?
    private var lastSave: Task<Bool, Never>?
    /// True when a dictation starts, false once nothing is being recorded or delivered any more. Long work waits meanwhile.
    public var onDictating: ((Bool) -> Void)?
    private var isDictating = false
    private var isQuitting = false
    /// What Quit was waiting for is done.
    private var isReadyToQuit = false
    /// One for each time Quit was asked for while saving.
    private var whenReadyToQuit: [() -> Void] = []
    /// Shown one after the other instead of the usual pill, each for its own time.
    private var notices: [Notice] = []
    private var noticeEnds: Task<Void, Never>?

    public convenience init(
        model: AppModel, engine: any SpeechEngine, recorder: any Recording, paster: any Pasting,
        store: any DictationStore, settings: @escaping () -> AppSettings, clock: any Clock<Duration>
    ) {
        self.init(
            model: model, engine: engine, recorder: recorder, paster: paster, store: store, settings: settings,
            clock: clock, isConnected: { uid in Microphones.all().contains { $0.uid == uid } })
    }

    init(
        model: AppModel, engine: any SpeechEngine, recorder: any Recording, paster: any Pasting,
        store: any DictationStore, settings: @escaping () -> AppSettings, clock: any Clock<Duration>,
        levelClock: any Clock<Duration> = ContinuousClock(), isConnected: @escaping (String) -> Bool
    ) {
        self.model = model
        self.engine = engine
        self.recorder = recorder
        self.paster = paster
        self.store = store
        self.settings = settings
        self.clock = clock
        self.levelClock = levelClock
        self.isConnected = isConnected
        showPill()
    }

    public func handle(_ action: HotkeyAction) {
        switch action {
        case .start: start()
        case .stop: stopFromClick()
        case .cancel: if let current { finish(current, to: .escaped) }
        case .discard: if let current { drop(current) }
        }
    }

    public func stopFromClick() {
        if let current { finish(current, to: .appInFront) }
    }

    /// The app in front may be another one after waking up, so text that isn't pasted yet only goes to History.
    public func systemWillSleep() {
        sleeps += 1
        if let current { finish(current, to: .history(message: nil)) }
    }

    /// For Quit. False when nothing is being recorded or transcribed, so the app can quit at once. Otherwise a running
    /// recording stops, text that isn't pasted yet goes to History without being pasted, and `quit` is called once it
    /// is saved, or after 5 seconds at the latest.
    public func saveBeforeQuitting(then quit: @escaping () -> Void) -> Bool {
        guard !isReadyToQuit else { return false }
        if isQuitting {
            whenReadyToQuit.append(quit)
            return true
        }
        guard current != nil || unfinished > 0 else { return false }
        isQuitting = true
        whenReadyToQuit = [quit]
        if let current { finish(current, to: .history(message: nil)) }
        let delivery = lastDelivery
        Task {
            await delivery?.value
            _ = await lastSave?.value
            readyToQuit()
        }
        Task { [weak self, clock] in
            try? await clock.sleep(for: .seconds(5))
            self?.readyToQuit()
        }
        return true
    }

    private func readyToQuit() {
        isReadyToQuit = true
        let waiting = whenReadyToQuit
        whenReadyToQuit = []
        for quit in waiting { quit() }
    }

    /// Shows or hides the pill when "always visible" changes. Everything else is read when it is needed.
    public func settingsChanged() { showPill() }

    // MARK: Recording

    private func start() {
        guard current == nil, !isQuitting else { return }
        let chosen = settings().microphoneUID
        let take = Take(engine: engine, stopsWhenQuiet: settings().mode == .toggle)
        recorder.onSamples = { take.add($0) }
        recorder.onInterrupted = { [weak self] in self?.interrupted(take) }
        guard let name = try? recorder.start(microphoneUID: chosen) else {
            take.cancel()
            microphoneFailed()
            return
        }
        current = take
        take.usesChosen = chosen != nil
        model.isRecording = true
        model.elapsed = 0
        model.levels = []
        remove(.pasted)
        remove(.saved)
        makeWay()
        // The same name is the chosen one on another port.
        if let chosen, !isConnected(chosen), name != settings().microphoneName {
            take.usesChosen = false
            note(name, insteadOf: chosen)
        }
        showPill()
        take.watcher = Task { [weak self] in
            for await samples in take.forScreen { self?.arrived(samples, in: take) }
        }
    }

    private func arrived(_ samples: [Float], in take: Take) {
        guard current === take else { return }
        if !take.isShown {
            take.isShown = true
            if model.problem == .microphone { model.problem = nil }
            showPill()
        }
        let heights = take.meter.add(samples)
        model.elapsed = take.meter.seconds
        if !heights.isEmpty { draw(heights, of: take) }
        if take.stopsWhenQuiet, take.meter.quietBlocks >= Self.mostQuietBlocks {
            finish(take, to: .history(message: "Stopped after 5 quiet minutes. Saved to History."))
        }
    }

    /// The wave gets one level at a time. It never runs more than one buffer behind the sound.
    private func draw(_ heights: [Float], of take: Take) {
        take.waiting = (take.waiting + heights).suffix(heights.count + 1)
        guard take.pacer == nil else { return }
        show(take)
        guard !take.waiting.isEmpty else { return }
        take.pacer = Task { [weak self, levelClock] in
            while !take.waiting.isEmpty {
                try? await levelClock.sleep(for: Meter.step)
                guard !Task.isCancelled, let self, current === take else { return }
                show(take)
            }
            take.pacer = nil
        }
    }

    private func show(_ take: Take) {
        model.levels = (model.levels + [take.waiting.removeFirst()]).suffix(24)
    }

    private func interrupted(_ take: Take) {
        guard current === take else { return }
        if take.hasSound {
            finish(take, to: .appInFront)
        } else if !take.triedAnother, let name = try? recorder.startAnother() {
            take.triedAnother = true
            take.usesChosen = false
            // With the Mac's default chosen, there is none of the user's own to miss.
            if let chosen = settings().microphoneUID { note(name, insteadOf: chosen) }
        } else {
            drop(take)
            microphoneFailed()
        }
    }

    /// Says beside the pill which microphone records instead of the chosen one: once, and again only after the chosen
    /// one has recorded since.
    private func note(_ name: String, insteadOf chosen: String) {
        let text = "Using \(name)"
        guard saidMissing != chosen else {
            // Still up, and the one it names has given way to another.
            if model.microphoneNote != nil { model.microphoneNote = text }
            return
        }
        saidMissing = chosen
        model.microphoneNote = text
        noteEnds?.cancel()
        noteEnds = Task { [clock] in
            try? await clock.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            model.microphoneNote = nil
        }
    }

    private func microphoneFailed() {
        model.problem = .microphone
        announce(.message, .message("Couldn't open the microphone."))
    }

    private func drop(_ take: Take) {
        end()
        // Starts at once, so it stops this recording and not one that begins right after.
        Task.immediate {
            await recorder.stop()
            take.cancel()
        }
    }

    private func end() {
        // The chosen one is back once it has recorded something.
        if let current, current.usesChosen, current.hasSound { saidMissing = nil }
        current?.pacer?.cancel()
        current = nil
        model.isRecording = false
        noteEnds?.cancel()
        model.microphoneNote = nil
        showPill()
    }

    // MARK: Delivering

    private enum Destination {
        case appInFront
        case history(message: String?)
        /// Esc: to History without a paste. With nothing said, without a word.
        case escaped
    }

    private func finish(_ take: Take, to destination: Destination) {
        unfinished += 1
        let sleepsBefore = sleeps
        end()
        if case .appInFront = destination { paster.prepare() }
        // Only for the pill, so the text never waits for the answer.
        Task {
            isModelLoading = await !engine.isReady()
            showPill()
        }
        let previous = lastDelivery
        // Starts at once, so it stops this recording and not one that begins right after.
        lastDelivery = Task.immediate {
            await recorder.stop()
            let outcome = await take.finish()
            await previous?.value
            if sleeps != sleepsBefore || isQuitting, case .appInFront = destination {
                await deliver(outcome, of: take, to: .history(message: nil))
            } else {
                await deliver(outcome, of: take, to: destination)
            }
        }
    }

    private func deliver(_ outcome: SpeechOutcome, of take: Take, to destination: Destination) async {
        var nothingHeard = PillState.message("No speech heard") as PillState?
        if case .escaped = destination { nothingHeard = nil }
        guard case .text(let spoken) = outcome else {
            let failed = PillState.message("Couldn't transcribe that. Please try again.")
            return delivered(showing: outcome == .failed ? failed : nothingHeard)
        }
        let text = TextCleaner.clean(spoken.text, enabled: settings().cleanText)
        guard !text.isEmpty else { return delivered(showing: nothingHeard) }
        let dictation = Dictation(
            id: UUID(), createdAt: take.startedAt, seconds: take.seconds, words: TextCleaner.wordCount(text), text: text)

        switch destination {
        case .history(let message):
            deliver(message.map { .message($0) }, once: save(dictation))
        case .escaped:
            deliver(Self.savedOnEsc, once: save(dictation))
        case .appInFront:
            // Saving can be slow, so it always comes after the paste.
            switch await paster.paste(text, restore: settings().restoreClipboard) {
            case .pasted:
                if model.problem == .keyAccess { model.problem = nil }
                // Asked at once, while it is still about this text. The next dictation doesn't wait for the answer.
                let asked = Task.immediate { await paster.outcome() }
                let saving = save(dictation)
                Task {
                    switch await asked.value {
                    case .read: delivered(showing: .pasted(words: dictation.words))
                    case .readAndLeft:
                        deliver(.message("Copied too, in case it wasn't pasted."), once: saving, unsaved: Self.copiedNotSaved)
                    case .leftOnClipboard:
                        deliver(.message("Nowhere to paste. Copied, so press ⌘V."), once: saving, unsaved: Self.copiedNotSaved)
                    case .replaced: deliver(.message("Not pasted. Saved to History."), once: saving)
                    }
                }
            case .noPermission:
                model.problem = .keyAccess
                deliver(
                    .message("Can't paste. Text is on the clipboard."), once: save(dictation), unsaved: Self.copiedNotSaved)
            case .secureField:
                deliver(.message("Password field. Copied instead."), once: save(dictation), unsaved: Self.copiedNotSaved)
            }
        }
    }

    /// For messages that say the text was saved: only once it really was.
    private func deliver(_ pill: PillState?, once saving: Task<Bool, Never>, unsaved: String = notSaved) {
        Task { delivered(showing: pill, saved: await saving.value, unsaved: unsaved) }
    }

    private static let savedOnEsc = PillState.message("Saved, not pasted")
    private static let notSaved = "Couldn't save to History."
    private static let copiedNotSaved = "Copied, but not saved to History."

    private func delivered(showing pill: PillState?, saved: Bool = true, unsaved: String = notSaved) {
        unfinished -= 1
        if !saved {
            announce(.message, .message(unsaved))
        } else if let pill {
            if case .pasted = pill {
                announce(.pasted, pill)
            } else {
                announce(pill == Self.savedOnEsc ? .saved : .message, pill)
            }
        }
        showPill()
    }

    /// Off the main thread, one after the other. The answer says whether it was saved.
    private func save(_ dictation: Dictation) -> Task<Bool, Never> {
        let store = store, previous = lastSave
        let saving = Task {
            _ = await previous?.value
            let (saved, recent) = await Task.detached {
                let saved = (try? store.save(dictation)) != nil
                return (saved, try? store.recent(Self.recentShown))
            }.value
            if let recent { model.recent = recent }
            return saved
        }
        lastSave = saving
        return saving
    }

    // MARK: The pill

    /// Every step of a dictation shows in the pill, so this is also where its start and end are seen.
    private func showPill() {
        model.pill = notices.first?.pill ?? usualPill
        let busy = current != nil || unfinished > 0
        guard busy != isDictating else { return }
        isDictating = busy
        onDictating?(busy)
    }

    private var usualPill: PillState {
        if let current { return current.isShown ? .recording : .waitingForSound }
        if unfinished > 0 { return isModelLoading ? .loadingModel : .transcribing }
        return settings().pillAlwaysVisible ? .ready : .hidden
    }

    private struct Notice {
        /// `message` is news that must be readable. One that was already showing gives way to a new recording,
        /// but only after its first second.
        /// `pasted` is only nice to know, so it gives way to everything. `saved`, after Esc, gives way to a recording and
        /// to later news too, but waits for news that is already showing.
        enum Kind { case message, pasted, saved }
        let kind: Kind
        let pill: PillState
        /// It has been shown for a second.
        var isRead = false
        var givesWay = false

        var stays: Duration {
            switch kind {
            case .message, .saved: .seconds(3)
            case .pasted: .seconds(1)
            }
        }
    }

    private func announce(_ kind: Notice.Kind, _ pill: PillState) {
        remove(.pasted)
        remove(.saved)
        if kind == .pasted, current != nil || !notices.isEmpty { return }
        // A running recording has the pill to itself.
        if kind == .saved, current != nil { return }
        notices.append(Notice(kind: kind, pill: pill))
        if notices.count == 1 { startTimer() }
        showPill()
    }

    private func remove(_ kind: Notice.Kind) {
        let wasShown = notices.first?.kind == kind
        notices.removeAll { $0.kind == kind }
        if wasShown { startTimer() }
    }

    /// For a new recording: ends the message that is showing, now or once it has been up for a second.
    private func makeWay() {
        guard let first = notices.first, first.kind == .message else { return }
        if first.isRead { nextNotice() } else { notices[0].givesWay = true }
    }

    private func nextNotice() {
        notices.removeFirst()
        startTimer()
        showPill()
    }

    /// For the notice that is shown now.
    private func startTimer() {
        noticeEnds?.cancel()
        guard let first = notices.first else { return }
        let toRead = first.kind == .message ? Duration.seconds(1) : first.stays
        noticeEnds = Task { [clock] in
            try? await clock.sleep(for: toRead)
            guard !Task.isCancelled else { return }
            notices[0].isRead = true
            if first.stays > toRead, !notices[0].givesWay {
                try? await clock.sleep(for: first.stays - toRead)
                guard !Task.isCancelled else { return }
            }
            nextNotice()
        }
    }
}

/// One recording, from start until its text is delivered.
@MainActor private final class Take {
    let startedAt = Date()
    let stopsWhenQuiet: Bool
    let forScreen: AsyncStream<[Float]>
    var watcher: Task<Void, Never>?
    var meter = Meter()
    /// Levels the wave hasn't shown yet, and what shows them.
    var waiting: [Float] = []
    var pacer: Task<Void, Never>?
    /// The pill shows that sound is coming in.
    var isShown = false
    var triedAnother = false
    /// Records with the microphone that was chosen, not with one in its place.
    var usesChosen = false

    private let toScreen: AsyncStream<[Float]>.Continuation
    private let toSession: AsyncStream<[Float]>.Continuation
    private let session: Task<any SpeechSession, Never>
    private let count = OSAllocatedUnfairLock(initialState: 0)

    var hasSound: Bool { count.withLock { $0 } > 0 }
    var seconds: Double { Double(count.withLock { $0 }) / Meter.rate }

    init(engine: any SpeechEngine, stopsWhenQuiet: Bool) {
        self.stopsWhenQuiet = stopsWhenQuiet
        (forScreen, toScreen) = AsyncStream.makeStream()
        let (samples, toSession) = AsyncStream<[Float]>.makeStream()
        self.toSession = toSession
        // Sound waits in the stream if the engine is slow to answer, so nothing is lost.
        session = Task.detached {
            let session = await engine.makeSession()
            for await new in samples { await session.append(new) }
            return session
        }
    }

    /// Called on the recorder's own queue.
    nonisolated func add(_ samples: [Float]) {
        count.withLock { $0 += samples.count }
        toSession.yield(samples)
        toScreen.yield(samples)
    }

    /// Call once the recorder has stopped.
    func finish() async -> SpeechOutcome {
        close()
        return await session.value.finish()
    }

    func cancel() {
        close()
        Task { await session.value.cancel() }
    }

    private func close() {
        toScreen.finish()
        toSession.finish()
        watcher?.cancel()
    }
}

/// Measures loudness: in blocks of 100 ms for the time and the quiet rule, and in blocks of 33 ms for the wave.
private struct Meter {
    static let rate = 16_000.0
    private static let block = 1_600
    /// 30 levels a second.
    private static let waveBlock = 533
    static let step = Duration.seconds(Double(waveBlock) / rate)
    /// The same level the speech engine uses to tell sound from silence.
    private static let quiet: Float = -45

    private var partial: [Float] = []
    private var wavePartial: [Float] = []
    private var blocks = 0
    private(set) var quietBlocks = 0
    var seconds: Double { Double(blocks * Self.block) / Self.rate }

    /// The wave's height, 0...1, for each of its blocks that is now complete.
    mutating func add(_ samples: [Float]) -> [Float] {
        for level in Self.levels(of: samples, in: Self.block, after: &partial) {
            quietBlocks = level > Self.quiet ? 0 : quietBlocks + 1
            blocks += 1
        }
        return Self.levels(of: samples, in: Self.waveBlock, after: &wavePartial).map(Self.height)
    }

    /// The level in dBFS of each block that is now complete.
    private static func levels(of samples: [Float], in block: Int, after partial: inout [Float]) -> [Float] {
        partial += samples
        var levels: [Float] = []
        var start = 0
        while partial.count - start >= block {
            levels.append(20 * log10(max(vDSP.rootMeanSquare(partial[start..<start + block]), 1e-8)))
            start += block
        }
        partial.removeFirst(start)
        return levels
    }

    /// How high the wave is drawn, 0...1: from a quiet room to a loud voice.
    private static func height(_ level: Float) -> Float { min(max((level + 55) / 45, 0), 1) }
}
