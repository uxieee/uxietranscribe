import AVFoundation
import Contracts
import Testing
import os

@testable import Platform

/// Stands in for the real microphone, so tests never open one.
@MainActor private final class FakeInput: AudioInput {
    var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var onConfigurationChange: (() -> Void)?
    var isOpen = false
    var opened: [String] = []
    var refuses = false
    /// Sent when the recorder waits for the last buffer.
    var lastBuffer: AVAudioPCMBuffer?

    /// Never finishes opening, like a phone that is asleep.
    var hangs = false
    var prepared: [String] = []

    func prepare(_ microphone: Microphone) { prepared.append(microphone.uid) }
    func open(_ microphone: Microphone, failed: @escaping @MainActor @Sendable () -> Void) {
        opened.append(microphone.uid)
        self.failed = failed
        if refuses {
            Task { failed() }
            return
        }
        if hangs { return }
        isOpen = true
    }
    func discard() { isOpen = false; discarded += 1 }
    var discarded = 0

    /// Reports a failure of the last opening.
    var failed: (@MainActor @Sendable () -> Void)?

    /// Runs while the recorder waits, as a key press could.
    var whileWaiting: (() -> Void)?

    func waitForNextBuffer() async {
        whileWaiting?()
        if let lastBuffer { onBuffer?(lastBuffer) }
    }
    func close() { isOpen = false }
}

private func tone(rate: Double, channels: AVAudioChannelCount, seconds: Double) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let count = AVAudioFrameCount(rate * seconds)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)!
    buffer.frameLength = count
    for c in 0..<Int(channels) {
        for i in 0..<Int(count) { buffer.floatChannelData![c][i] = 0.5 * sin(Float(i) * 2 * .pi * 440 / Float(rate)) }
    }
    return buffer
}

private func level(_ s: some Collection<Float>) -> Float { (s.reduce(0) { $0 + $1 * $1 } / Float(max(s.count, 1))).squareRoot() }

private let builtIn = Microphone(uid: "built-in", name: "MacBook Microphone", isBluetooth: false, isBuiltIn: true)
private let usb = Microphone(uid: "usb", name: "Desk Microphone", isBluetooth: false)

@MainActor @Suite struct RecorderTests {
    private final class Collected: Sendable {
        private let samples = OSAllocatedUnfairLock(initialState: [Float]())
        func add(_ s: [Float]) { samples.withLock { $0 += s } }
        var all: [Float] { samples.withLock { $0 } }
    }
    @MainActor private final class Connected { var microphones = [builtIn, usb] }
    @MainActor private final class Access { var status = AVAuthorizationStatus.authorized }

    private func make(openingLimit: Duration = .seconds(60), access: Access? = nil) -> (Recorder, FakeInput, Collected, Connected) {
        let input = FakeInput(), collected = Collected(), connected = Connected(), access = access ?? Access()
        let recorder = Recorder(
            input: input, openingLimit: openingLimit,
            resolve: { uid in Microphones.resolve(uid, among: connected.microphones, defaultUID: "built-in") },
            another: { uid in Microphones.another(than: uid, among: connected.microphones, defaultUID: "usb") },
            access: { access.status })
        recorder.onSamples = { collected.add($0) }
        return (recorder, input, collected, connected)
    }

    /// Opening happens in the background, so give it a moment.
    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<2000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }

    @Test(arguments: [44_100.0, 48_000.0]) func stereoBecomes16kHzMono(rate: Double) async throws {
        let (recorder, input, collected, _) = make()
        _ = try recorder.start(microphoneUID: nil)
        // Small uneven buffers, as a real microphone sends them.
        for _ in 0..<200 { input.onBuffer?(tone(rate: rate, channels: 2, seconds: 0.01)) }
        await recorder.stop()
        #expect(abs(Double(collected.all.count) - 32_000) <= 320)
        #expect(abs(level(collected.all) - 0.3535) < 0.05)
    }

    @Test func aFormatChangeKeepsEarlierAudioAndContinues() async throws {
        let (recorder, input, collected, _) = make()
        _ = try recorder.start(microphoneUID: nil)
        for _ in 0..<10 { input.onBuffer?(tone(rate: 48_000, channels: 2, seconds: 0.1)) }
        for _ in 0..<10 { input.onBuffer?(tone(rate: 24_000, channels: 1, seconds: 0.1)) }
        await recorder.stop()
        #expect(abs(collected.all.count - 32_000) <= 320)
        #expect(level(collected.all.prefix(15_000)) > 0.3)
        #expect(level(collected.all.suffix(15_000)) > 0.3)
    }

    @Test func stopDeliversTheLastPartialBuffer() async throws {
        let (recorder, input, collected, _) = make()
        _ = try recorder.start(microphoneUID: nil)
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        input.lastBuffer = tone(rate: 48_000, channels: 1, seconds: 0.013)
        await recorder.stop()
        #expect(abs(collected.all.count - 8_208) <= 16)
    }

    @Test func theMicrophoneIsOpenOnlyWhileRecording() async throws {
        let (recorder, input, _, _) = make()
        #expect(!input.isOpen)
        _ = try recorder.start(microphoneUID: nil)
        try await until { input.isOpen }
        await recorder.stop()
        #expect(!input.isOpen)
    }

    @Test func stoppingRightAfterStartingLeavesTheMicrophoneClosed() async throws {
        let (recorder, input, _, _) = make()
        for round in 0..<30 {
            _ = try recorder.start(microphoneUID: nil)
            // Some stops come at once, some a moment later.
            if round % 3 == 1 { await Task.yield() }
            if round % 3 == 2 { try await Task.sleep(for: .milliseconds(1)) }
            await recorder.stop()
            try await Task.sleep(for: .milliseconds(2))
            #expect(!input.isOpen, "round \(round)")
        }
    }

    @Test(arguments: ["changes", "is unplugged", "fails"])
    func aMicrophoneThatChangesWhileStoppingStaysClosed(what: String) async throws {
        let (recorder, input, collected, connected) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        _ = try recorder.start(microphoneUID: "usb")
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        input.whileWaiting = {
            input.whileWaiting = nil
            if what == "is unplugged" { connected.microphones = [builtIn] }
            if what == "fails" { input.failed?() } else { input.onConfigurationChange?() }
        }
        await recorder.stop()
        try await Task.sleep(for: .milliseconds(20))
        #expect(!input.isOpen)
        #expect(input.opened == ["usb"])
        #expect(interruptions == 0, "a recording that is being stopped can't be interrupted")
        #expect(abs(collected.all.count - 8_000) <= 80)
    }

    /// Repeatable random numbers, so a failure can be run again.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    @Test func whateverHappensAStoppedRecordingLeavesTheMicrophoneClosed() async throws {
        for seed in UInt64(1)...100 {
            var dice = Dice(state: seed)
            let (recorder, input, _, connected) = make()
            var wantsRecording = false
            recorder.onInterrupted = { wantsRecording = false }
            func start() {
                guard (try? recorder.start(microphoneUID: Bool.random(using: &dice) ? "usb" : nil)) != nil else { return }
                wantsRecording = true
            }
            func anything() {
                switch Int.random(in: 0..<6, using: &dice) {
                case 0: start()
                case 1: input.onConfigurationChange?()
                case 2: input.failed?()
                case 3: connected.microphones = [builtIn]
                case 4: connected.microphones = [builtIn, usb]
                default: input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.001))
                }
            }
            input.whileWaiting = { if Bool.random(using: &dice) { anything() } }
            for step in 0..<25 {
                if Int.random(in: 0..<3, using: &dice) == 0 {
                    wantsRecording = false
                    await recorder.stop()
                } else {
                    anything()
                }
                if Bool.random(using: &dice) { await Task.yield() }
                #expect(input.isOpen == wantsRecording, "seed \(seed), step \(step)")
            }
            input.whileWaiting = nil
            await recorder.stop()
            #expect(!input.isOpen, "seed \(seed), at the end")
        }
    }

    @Test func nothingFromOneRecordingLeaksIntoTheNext() async throws {
        let (recorder, input, collected, _) = make()
        _ = try recorder.start(microphoneUID: nil)
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        await recorder.stop()
        let first = collected.all.count
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        _ = try recorder.start(microphoneUID: nil)
        await recorder.stop()
        #expect(collected.all.count == first)
    }

    @Test func aRecordingStartedWhileTheLastOneStopsKeepsGoing() async throws {
        let (recorder, input, first, _) = make()
        let second = Collected()
        _ = try recorder.start(microphoneUID: nil)
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        input.whileWaiting = {
            input.whileWaiting = nil
            recorder.onSamples = { second.add($0) }
            #expect(throws: Never.self) { try recorder.start(microphoneUID: nil) }
        }
        await recorder.stop()
        try await until { input.isOpen }
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.25))
        await recorder.stop()
        #expect(!input.isOpen)
        #expect(abs(first.all.count - 8_000) <= 16)
        #expect(abs(second.all.count - 4_000) <= 16)
    }

    // MARK: Which microphone

    @Test func theChosenMicrophoneIsUsedAndNamed() async throws {
        let (recorder, input, _, _) = make()
        #expect(try recorder.start(microphoneUID: "usb") == "Desk Microphone")
        try await until { input.opened == ["usb"] }
    }

    // A list with the USB microphone out: an iPhone and two call apps' microphones, one of them
    // macOS's default, must not be picked over the Mac's own.
    private static let podcast = Microphone(uid: "podcast-1", name: "Podcast Microphone", isBluetooth: false)
    private static let others = [
        Microphone(uid: "teams", name: "Teams Audio", isBluetooth: false),
        Microphone(uid: "iphone", name: "iPhone Microphone", isBluetooth: false),
        builtIn,
        Microphone(uid: "zoom", name: "Zoom Audio", isBluetooth: false),
    ]

    private func pick(
        _ uid: String?, _ name: String?, _ connected: [Microphone], lidClosed: Bool = false
    ) -> String? {
        Microphones.resolve(uid, name: name, among: connected, defaultUID: "teams", lidClosed: lidClosed)?.uid
    }

    @Test func aMissingMicrophoneGivesTheBuiltInOne() throws {
        #expect(pick("podcast-1", "Podcast Microphone", Self.others) == "built-in")
        // A choice made before the name was remembered.
        #expect(pick("podcast-1", nil, Self.others) == "built-in")
        let (recorder, _, _, _) = make()
        #expect(try recorder.start(microphoneUID: "gone") == "MacBook Microphone")
    }

    @Test func itComesBackByItself() {
        #expect(pick("podcast-1", "Podcast Microphone", Self.others) == "built-in")
        #expect(pick("podcast-1", "Podcast Microphone", Self.others + [Self.podcast]) == "podcast-1")
    }

    @Test func anotherPortIsTheSameMicrophone() {
        let moved = Microphone(uid: "podcast-2", name: "Podcast Microphone", isBluetooth: false)
        #expect(pick("podcast-1", "Podcast Microphone", Self.others + [moved]) == "podcast-2")
        // Of two with the name, the chosen identifier wins.
        #expect(pick("podcast-1", "Podcast Microphone", [moved, Self.podcast]) == "podcast-1")
    }

    @Test func aClosedLidSkipsTheBuiltInOne() {
        #expect(pick("podcast-1", "Podcast Microphone", Self.others, lidClosed: true) == "teams")
        // Chosen by hand, it is used as asked.
        #expect(pick("built-in", "MacBook Microphone", Self.others, lidClosed: true) == "built-in")
    }

    @Test func withoutAChoiceTheMacDecides() {
        #expect(pick(nil, nil, Self.others) == "teams")
        #expect(pick(nil, "Podcast Microphone", Self.others + [Self.podcast]) == "teams")
        #expect(Microphones.resolve(nil, among: [], defaultUID: nil) == nil)
        #expect(Microphones.resolve("built-in", among: [builtIn, usb], defaultUID: "usb")?.uid == "built-in")
    }

    @Test func theChoiceIsNeverChanged() {
        var settings = AppSettings()
        settings.microphoneUID = "podcast-1"
        // Filled in once the chosen one is seen.
        settings.keepMicrophoneName(among: Self.others + [Self.podcast], chosenAnew: false)
        #expect(settings.microphoneName == "Podcast Microphone")
        // Unplugged, or on another port: both stay as they were.
        let moved = Microphone(uid: "podcast-2", name: "Podcast Microphone", isBluetooth: false)
        for connected in [Self.others, Self.others + [moved]] {
            settings.keepMicrophoneName(among: connected, chosenAnew: false)
            #expect(settings.microphoneUID == "podcast-1")
            #expect(settings.microphoneName == "Podcast Microphone")
        }
        // A new choice never keeps the last one's name.
        settings.microphoneUID = "unseen"
        settings.keepMicrophoneName(among: Self.others, chosenAnew: true)
        #expect(settings.microphoneName == nil)
        settings.microphoneUID = "zoom"
        settings.keepMicrophoneName(among: Self.others, chosenAnew: true)
        #expect(settings.microphoneName == "Zoom Audio")
        settings.microphoneUID = nil
        settings.keepMicrophoneName(among: Self.others, chosenAnew: true)
        #expect(settings.microphoneName == nil)
    }

    @Test func anotherThanASilentMicrophoneIsNeverTheSameOne() {
        func pick(_ silent: String, _ connected: [Microphone], lidClosed: Bool = false) -> String? {
            Microphones.another(than: silent, among: connected, defaultUID: "teams", lidClosed: lidClosed)?.uid
        }
        #expect(pick("podcast-1", Self.others + [Self.podcast]) == "built-in")
        // The Mac's own was the silent one, or its lid is closed: macOS's default.
        #expect(pick("built-in", Self.others) == "teams")
        #expect(pick("podcast-1", Self.others, lidClosed: true) == "teams")
        // macOS's default was the silent one too, so there is nothing left.
        #expect(pick("teams", [Self.others[0]]) == nil)
    }

    @Test func afterASilentMicrophoneTheMacsOwnIsUsed() async throws {
        let (recorder, input, _, _) = make(openingLimit: .milliseconds(20))
        var interrupted = false
        recorder.onInterrupted = { interrupted = true }
        #expect(try recorder.start(microphoneUID: "usb") == "Desk Microphone")
        try await until { interrupted }
        #expect(try recorder.startAnother() == "MacBook Microphone")
        try await until { input.opened == ["usb", "built-in"] }
    }

    /// Every device that comes or goes asks for the next microphone to be made ready. Not under a recording.
    @Test func aDeviceChangeNeverTouchesARunningRecording() async throws {
        let (recorder, input, _, _) = make()
        _ = try recorder.start(microphoneUID: "usb")
        recorder.prepare(microphoneUID: nil)
        #expect(input.prepared.isEmpty)
        // It is done once the recording ends.
        await recorder.stop()
        #expect(input.prepared == ["built-in"])
        // And only if it was asked for.
        _ = try recorder.start(microphoneUID: "usb")
        await recorder.stop()
        #expect(input.prepared == ["built-in"])
    }

    /// Making one ready sets up its input, and macOS asks for the microphone at that moment. A new user is asked by
    /// setup, not by the start of the app.
    @Test(arguments: [AVAuthorizationStatus.notDetermined, .denied, .restricted])
    func withoutAccessNothingIsMadeReady(status: AVAuthorizationStatus) {
        let access = Access()
        access.status = status
        let (recorder, input, _, connected) = make(access: access)
        // At launch, then another is chosen, then a device goes: each asks for the next one to be made ready.
        recorder.prepare(microphoneUID: nil)
        recorder.prepare(microphoneUID: "usb")
        connected.microphones = [builtIn]
        recorder.prepare(microphoneUID: "usb")
        #expect(input.prepared.isEmpty)
        #expect(input.opened.isEmpty)
    }

    @Test func onceAccessIsGivenItIsMadeReadyAfresh() {
        let access = Access()
        access.status = .notDetermined
        let (recorder, input, _, _) = make(access: access)
        recorder.prepare(microphoneUID: "usb")
        access.status = .authorized
        recorder.prepare(microphoneUID: "usb")
        #expect(input.prepared == ["usb"])
        // Nothing left from before access is used for the first recording.
        #expect(input.discarded == 1)
        recorder.prepare(microphoneUID: "usb")
        #expect(input.discarded == 1)
    }

    @Test func noMicrophoneAtAllThrows() {
        let (recorder, _, _, connected) = make()
        connected.microphones = []
        #expect(throws: RecorderError.noMicrophone) { try recorder.start(microphoneUID: nil) }
    }

    // MARK: Changes while recording

    @Test func aChangedMicrophoneThatIsStillThereCarriesOn() async throws {
        let (recorder, input, collected, _) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        _ = try recorder.start(microphoneUID: "usb")
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        try await until { input.opened == ["usb"] }
        input.onConfigurationChange?()
        try await until { input.opened == ["usb", "usb"] }
        input.onBuffer?(tone(rate: 44_100, channels: 1, seconds: 0.5))
        await recorder.stop()
        #expect(interruptions == 0)
        #expect(abs(collected.all.count - 16_000) <= 160)
    }

    @Test func aMicrophoneThatKeepsChangingCountsAsLost() async throws {
        let (recorder, input, collected, _) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        _ = try recorder.start(microphoneUID: "usb")
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        for _ in 0..<20 {
            input.onConfigurationChange?()
            await Task.yield()
        }
        try await until { interruptions == 1 }
        #expect(input.opened.count == 6)
        #expect(!input.isOpen)
        await recorder.stop()
        #expect(abs(collected.all.count - 8_000) <= 80)

        // The next recording starts with a clean slate.
        _ = try recorder.start(microphoneUID: "usb")
        input.onConfigurationChange?()
        try await until { input.opened.count == 8 }
        #expect(interruptions == 1)
    }

    @Test func aLostMicrophoneReportsItAndKeepsTheAudio() async throws {
        let (recorder, input, collected, connected) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        _ = try recorder.start(microphoneUID: "usb")
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.5))
        try await until { input.isOpen }
        connected.microphones = [builtIn]
        input.onConfigurationChange?()
        input.onConfigurationChange?()
        #expect(interruptions == 1)
        #expect(!input.isOpen)
        await recorder.stop()
        #expect(abs(collected.all.count - 8_000) <= 80)
    }

    @Test func aMicrophoneThatWontReopenCountsAsLost() async throws {
        let (recorder, input, _, _) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        _ = try recorder.start(microphoneUID: "usb")
        try await until { input.isOpen }
        input.refuses = true
        input.onConfigurationChange?()
        try await until { interruptions == 1 }
    }

    @Test func aMicrophoneThatWontOpenReportsIt() async throws {
        let (recorder, input, _, _) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        input.refuses = true
        #expect(try recorder.start(microphoneUID: "usb") == "Desk Microphone")
        try await until { interruptions == 1 }
        #expect(!input.isOpen)
    }

    @Test func aMicrophoneThatDoesNotOpenInTimeReportsItAndIsLetGo() async throws {
        let (recorder, input, _, _) = make(openingLimit: .milliseconds(100))
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        input.hangs = true
        let began = ContinuousClock.now
        _ = try recorder.start(microphoneUID: "usb")
        #expect(began.duration(to: .now) < .milliseconds(100))
        try await until { interruptions == 1 }
        #expect(began.duration(to: .now) >= .milliseconds(100))
        #expect(input.discarded == 1)

        // The Mac's own microphone can be tried straight away.
        input.hangs = false
        #expect(try recorder.start(microphoneUID: nil) == "MacBook Microphone")
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.1))
        try await Task.sleep(for: .milliseconds(300))
        #expect(interruptions == 1)
        #expect(input.isOpen)
    }

    @Test func theTimeLimitOfAStoppedRecordingDoesNotTouchTheNext() async throws {
        let (recorder, input, _, _) = make(openingLimit: .milliseconds(200))
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        _ = try recorder.start(microphoneUID: nil)
        await recorder.stop()
        try await Task.sleep(for: .milliseconds(120))
        _ = try recorder.start(microphoneUID: nil)
        try await Task.sleep(for: .milliseconds(120))
        input.onBuffer?(tone(rate: 48_000, channels: 1, seconds: 0.1))
        try await Task.sleep(for: .milliseconds(200))
        #expect(interruptions == 0)
    }

    @Test func preparingDoesNotOpenTheMicrophone() {
        let (recorder, input, _, _) = make()
        recorder.prepare(microphoneUID: "usb")
        #expect(input.prepared == ["usb"])
        #expect(!input.isOpen)
        #expect(input.opened.isEmpty)
    }

    @Test func aChangeWhileIdleDoesNothing() {
        let (recorder, input, _, _) = make()
        var interruptions = 0
        recorder.onInterrupted = { interruptions += 1 }
        input.onConfigurationChange?()
        #expect(interruptions == 0)
        #expect(input.opened.isEmpty)
    }
}
