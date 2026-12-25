import AVFoundation
import Contracts
import Testing
import os

@testable import Platform

private let builtIn = Microphone(uid: "built-in", name: "MacBook Microphone", isBluetooth: false, isBuiltIn: true)
private let usb = Microphone(uid: "usb", name: "Desk Microphone", isBluetooth: false)

/// Each sound is made once: thousands of them made on the main actor held every other test back for seconds.
private let made = OSAllocatedUnfairLock(uncheckedState: [String: AVAudioPCMBuffer]())

private func sound(_ level: Float, seconds: Double = 0.1) -> AVAudioPCMBuffer {
    made.withLockUnchecked { made in
        if let buffer = made["\(level) \(seconds)"] { return buffer }
        let buffer = newSound(level, seconds: seconds)
        made["\(level) \(seconds)"] = buffer
        return buffer
    }
}

private func newSound(_ level: Float, seconds: Double) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(48_000 * seconds))!
    buffer.frameLength = buffer.frameCapacity
    for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = Float(sin(Double(i) * 2 * .pi * 440 / 48_000)) * level }
    return buffer
}

/// A device the recorder has open.
private final class FakeInput: SideInput, @unchecked Sendable {
    let name: String
    let send: @Sendable (AVAudioPCMBuffer, Double) -> Void
    private let state = OSAllocatedUnfairLock(initialState: false)
    var isClosed: Bool { state.withLock { $0 } }
    var changed: (@MainActor () -> Void)?
    var lost: Int { 0 }

    init(_ name: String, _ send: @escaping @Sendable (AVAudioPCMBuffer, Double) -> Void) {
        self.name = name
        self.send = send
    }

    func close() { state.withLock { $0 = true } }
}

/// The Mac's devices, made up: tests plug and unplug them and move the clock.
@MainActor private final class Mac {
    var connected = [builtIn, usb]
    var time = 100.0
    var othersPlaying = false
    var microphones: [FakeInput] = []
    var taps: [FakeInput] = []
    /// While true, opening the Mac's sound waits, as it does while macOS asks its question.
    var isAsking = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    var cannotTap = false
    /// Microphones that open and then deliver nothing at all.
    var dead: Set<String> = []
    var devicesChanged: @MainActor () -> Void = {}
    var outputChanged: @MainActor () -> Void = {}

    struct Failed: Error {}

    lazy var recorder = MeetingRecorder(
        devices: .init(
            microphone: { [unowned self] uid in
                connected.first { $0.uid == uid } ?? connected.first(where: \.isBuiltIn) ?? connected.first
            },
            openMicrophone: { [unowned self] microphone, send in
                let input = FakeInput(microphone.uid, send)
                microphones.append(input)
                return input
            },
            another: { [unowned self] silent in connected.first { $0.uid != silent && $0.isBuiltIn } ?? connected.first { $0.uid != silent } },
            openSystem: { [unowned self] send in
                if isAsking { await withCheckedContinuation { waiting.append($0) } }
                if cannotTap { throw Failed() }
                let input = FakeInput("tap", send)
                taps.append(input)
                return input
            },
            watch: { [unowned self] devices, output in
                devicesChanged = devices
                outputChanged = output
            },
            othersPlaying: { [unowned self] in othersPlaying },
            now: { [unowned self] in time }),
        ticksByItself: false)

    func answer() {
        isAsking = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    /// A tenth of a second on each side that is open, `seconds` long.
    func pass(_ seconds: Double, me: Float = 0.3, them: Float = 0.3) async {
        for _ in 0..<Int((seconds * 10).rounded()) {
            if let input = microphones.last, !input.isClosed, !dead.contains(input.name) { input.send(sound(me), time) }
            if let input = taps.last, !input.isClosed { input.send(sound(them), time) }
            time += 0.1
            recorder.tick()
            await Task.yield()
        }
    }

    func settle() async { for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(5)) } }
}

@MainActor @Suite struct MeetingRecorderTests {
    private let folder: URL

    init() throws {
        folder = URL.temporaryDirectory.appending(path: "uxie-meeting-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// The loudest sample of a side between two times.
    private func loudest(_ side: Side, _ from: Double, _ to: Double) throws -> Float {
        let file = try AVAudioFile(forReading: folder.appending(path: "\(side.rawValue).mov"))
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let all = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        let rate = file.processingFormat.sampleRate
        return all[min(Int(from * rate), all.count)..<min(Int(to * rate), all.count)].reduce(0) { max($0, abs($1)) }
    }

    @Test func bothSidesAreRecordedInTheFolderGivenAndNowhereElse() async throws {
        defer { cleanUp() }
        let mac = Mac()
        #expect(await mac.recorder.start(in: folder, microphoneUID: "usb") == [.me, .them])
        #expect(mac.microphones.map(\.name) == ["usb"])
        await mac.pass(2)
        #expect(abs(await mac.recorder.stop() - 2) < 0.05)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["me.mov", "them.mov"])
        #expect(try loudest(.me, 0.5, 1.5) > 0.2)
        #expect(try loudest(.them, 0.5, 1.5) > 0.2)
        #expect(mac.microphones[0].isClosed && mac.taps[0].isClosed)
        #expect(mac.recorder.gaps == [.me: 0, .them: 0])
    }

    @Test func aLostMicrophoneLeavesTheOtherSide() async throws {
        defer { cleanUp() }
        let mac = Mac()
        var lost: [Side] = [], back: [Side] = []
        mac.recorder.onSideLost = { lost.append($0) }
        mac.recorder.onSideBack = { back.append($0) }
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        await mac.pass(1)
        mac.connected = []
        mac.devicesChanged()
        #expect(lost == [.me])
        await mac.pass(1)
        mac.connected = [builtIn]
        mac.devicesChanged()
        #expect(back == [.me])
        await mac.pass(1)
        #expect(abs(await mac.recorder.stop() - 3) < 0.05)
        #expect(try loudest(.me, 1.2, 1.8) < 0.01)
        #expect(try loudest(.me, 2.2, 2.8) > 0.2)
        #expect(try loudest(.them, 1.2, 1.8) > 0.2)
    }

    /// The rule dictation has: the chosen one, else another; and back to the chosen one when it returns.
    @Test func theMicrophoneGoesBackToTheChosenOne() async throws {
        defer { cleanUp() }
        let mac = Mac()
        var lost: [Side] = []
        mac.recorder.onSideLost = { lost.append($0) }
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        mac.connected = [builtIn]
        mac.devicesChanged()
        mac.connected = [builtIn, usb]
        mac.devicesChanged()
        // Something else being plugged in changes nothing.
        mac.devicesChanged()
        #expect(mac.microphones.map(\.name) == ["usb", "built-in", "usb"])
        #expect(mac.microphones.map(\.isClosed) == [true, true, false])
        #expect(lost.isEmpty)
        _ = await mac.recorder.stop()
    }

    /// It opened, so nothing failed, but no buffer ever comes: a whole meeting would be lost without a word.
    @Test func aMicrophoneThatDeliversNothingGivesWayToAnother() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.dead = ["usb"]
        var lost: [Side] = []
        mac.recorder.onSideLost = { lost.append($0) }
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        await mac.pass(2)
        #expect(mac.microphones.map(\.name) == ["usb"], "too early")
        await mac.pass(4)
        #expect(mac.microphones.map(\.name) == ["usb", "built-in"])
        #expect(mac.microphones[0].isClosed && lost.isEmpty)
        // Something else being plugged in doesn't bring the silent one back.
        mac.devicesChanged()
        #expect(mac.microphones.count == 2)
        // Unplugged and in again, it is tried once more.
        mac.dead = []
        mac.connected = [builtIn]
        mac.devicesChanged()
        mac.connected = [builtIn, usb]
        mac.devicesChanged()
        #expect(mac.microphones.map(\.name) == ["usb", "built-in", "usb"])
        _ = await mac.recorder.stop()
        #expect(try loudest(.me, 4, 5.5) > 0.2)
    }

    @Test func aMicrophoneThatStopsMidwayIsReplaced() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        await mac.pass(2)
        mac.dead = ["usb"]
        await mac.pass(5)
        #expect(mac.microphones.map(\.name) == ["usb", "built-in"])
        _ = await mac.recorder.stop()
    }

    @Test func whenNoMicrophoneDeliversTheSideIsLost() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.dead = ["usb", "built-in"]
        var lost: [Side] = []
        mac.recorder.onSideLost = { lost.append($0) }
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        await mac.pass(12)
        #expect(lost == [.me])
        #expect(mac.microphones.map(\.name) == ["usb", "built-in"])
        #expect(mac.microphones.filter { !$0.isClosed }.isEmpty)
        _ = await mac.recorder.stop()
    }

    /// A USB microphone may send near silence when nobody speaks: that is a working microphone.
    @Test func aQuietMicrophoneStays() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        await mac.pass(10, me: 0)
        #expect(mac.microphones.map(\.name) == ["usb"])
        _ = await mac.recorder.stop()
    }

    @Test func aNewSampleRateReopensTheMicrophone() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: "usb")
        mac.microphones[0].changed?()
        #expect(mac.microphones.map(\.name) == ["usb", "usb"])
        #expect(mac.microphones[0].isClosed)
        _ = await mac.recorder.stop()
    }

    @Test func leftOutMicrophoneIsSilentInTheFile() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: nil)
        await mac.pass(1)
        mac.recorder.leaveOutMicrophone(true)
        await mac.pass(1)
        // Still left out after the microphone changes.
        mac.connected = [usb]
        mac.devicesChanged()
        await mac.pass(1)
        mac.recorder.leaveOutMicrophone(false)
        await mac.pass(1)
        _ = await mac.recorder.stop()
        #expect(try loudest(.me, 0.2, 0.8) > 0.2)
        #expect(try loudest(.me, 1.2, 2.8) < 0.01)
        #expect(try loudest(.me, 3.2, 3.8) > 0.2)
        #expect(try loudest(.them, 1.2, 2.8) > 0.2)
    }

    /// A dictation that runs from one recording into the next is left out of both.
    @Test func leftOutStaysUntilItIsTakenBack() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.recorder.leaveOutMicrophone(true)
        for _ in 0..<2 {
            _ = await mac.recorder.start(in: folder, microphoneUID: nil)
            await mac.pass(1)
            _ = await mac.recorder.stop()
            #expect(try loudest(.me, 0.2, 0.8) < 0.01)
        }
    }

    /// The first time, opening the Mac's sound waits for the user's answer. The microphone doesn't.
    @Test func theMicrophoneRecordsWhileTheQuestionIsOpen() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.isAsking = true
        let recorder = mac.recorder, folder = folder
        let started = Task { await recorder.start(in: folder, microphoneUID: nil) }
        await mac.settle()
        #expect(mac.microphones.count == 1 && mac.taps.isEmpty)
        await mac.pass(3)
        mac.answer()
        #expect(await started.value == [.me, .them])
        await mac.pass(1)
        #expect(abs(await recorder.stop() - 4) < 0.05)
        #expect(try loudest(.me, 0.5, 2.5) > 0.2)
        // The others' track begins late, at its own time.
        #expect(try loudest(.them, 0, 2.8) < 0.01)
        #expect(try loudest(.them, 3.2, 3.8) > 0.2)
        #expect(mac.recorder.gaps == [.me: 0, .them: 0])
    }

    @Test func stoppingWhileTheQuestionIsOpenLeavesNothingOpen() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.isAsking = true
        let recorder = mac.recorder, folder = folder
        let started = Task { await recorder.start(in: folder, microphoneUID: nil) }
        await mac.settle()
        await mac.pass(1)
        #expect(abs(await recorder.stop() - 1) < 0.05)
        mac.answer()
        #expect(await started.value == [.me])
        #expect(mac.taps.filter { !$0.isClosed }.isEmpty)
        #expect(mac.microphones.filter { !$0.isClosed }.isEmpty)
    }

    @Test func aMacWhoseSoundCannotBeTappedStillRecordsTheMicrophone() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.cannotTap = true
        #expect(await mac.recorder.start(in: folder, microphoneUID: nil) == [.me])
        await mac.pass(1)
        #expect(abs(await mac.recorder.stop() - 1) < 0.05)
    }

    @Test func whenNeitherSideOpensNothingIsLeftRunning() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.connected = []
        mac.cannotTap = true
        #expect(await mac.recorder.start(in: folder, microphoneUID: nil) == [])
        mac.connected = [builtIn]
        mac.devicesChanged()
        #expect(mac.microphones.isEmpty, "the failed start was still listening")
        #expect(await mac.recorder.start(in: folder, microphoneUID: nil) == [.me])
        _ = await mac.recorder.stop()
    }

    /// The controller may stop a recording that is still starting, and again once it has started.
    @Test func stoppingAgainGivesTheSameLength() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: nil)
        await mac.pass(1)
        let length = await mac.recorder.stop()
        #expect(await mac.recorder.stop() == length && length > 0.9)
    }

    @Test func aNewRecordingGetsItsOwnTapWhileAnOldOneStillWaits() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.isAsking = true
        let recorder = mac.recorder, folder = folder
        let first = Task { await recorder.start(in: folder, microphoneUID: nil) }
        await mac.settle()
        _ = await recorder.stop()
        // Each meeting has a folder of its own.
        let next = folder.appending(path: "next")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let second = Task { await recorder.start(in: next, microphoneUID: nil) }
        await mac.settle()
        mac.answer()
        #expect(await first.value == [.me])
        #expect(await second.value == [.me, .them])
        #expect(mac.taps.filter { !$0.isClosed }.count == 1)
        _ = await recorder.stop()
    }

    @Test func aTrackThatCannotBeWrittenIsReported() async throws {
        defer { cleanUp() }
        let mac = Mac()
        var failed: [Side] = []
        mac.recorder.onWriteFailed = { failed.append($0) }
        // Something is where the others' file would go.
        try FileManager.default.createDirectory(at: folder.appending(path: "them.mov"), withIntermediateDirectories: true)
        #expect(await mac.recorder.start(in: folder, microphoneUID: nil) == [.me])
        #expect(failed == [.them])
        #expect(mac.taps.filter { !$0.isClosed }.isEmpty)
        await mac.pass(1)
        mac.recorder.breakDisk(.me)
        await mac.pass(1)
        await mac.settle()
        #expect(failed == [.them, .me])
        _ = await mac.recorder.stop()
        #expect(mac.recorder.notWritten == [.me, .them])
    }

    @Test func aTapThatGoesSilentIsRebuilt() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: nil)
        await mac.pass(1)
        // Zeros while nothing plays are just a quiet Mac.
        await mac.pass(8, them: 0)
        await mac.settle()
        #expect(mac.taps.count == 1)
        mac.othersPlaying = true
        await mac.pass(5.2, them: 0)
        await mac.settle()
        #expect(mac.taps.count == 2)
        #expect(mac.taps[0].isClosed)
        await mac.pass(1)
        _ = await mac.recorder.stop()
        // The same track goes on, at the right time.
        #expect(try loudest(.them, 14.5, 15.0) > 0.2)
    }

    /// A refused permission also gives zeros. Rebuilding for ever would help nothing.
    @Test func rebuildingGivesUpUntilSoundOrADeviceChange() async throws {
        defer { cleanUp() }
        let mac = Mac()
        mac.othersPlaying = true
        _ = await mac.recorder.start(in: folder, microphoneUID: nil)
        for _ in 0..<8 {
            await mac.pass(5.2, them: 0)
            await mac.settle()
        }
        #expect(mac.taps.count == 4)
        mac.outputChanged()
        await mac.settle()
        #expect(mac.taps.count == 5)
        _ = await mac.recorder.stop()
    }

    @Test func anotherOutputRebuildsTheTap() async throws {
        defer { cleanUp() }
        let mac = Mac()
        _ = await mac.recorder.start(in: folder, microphoneUID: nil)
        mac.outputChanged()
        await mac.settle()
        #expect(mac.taps.count == 2 && mac.taps[0].isClosed && !mac.taps[1].isClosed)
        _ = await mac.recorder.stop()
        // Nothing is opened once stopped.
        mac.outputChanged()
        mac.devicesChanged()
        await mac.settle()
        #expect(mac.taps.count == 2 && mac.microphones.count == 1)
    }

    @Test func levelsArriveForBothSides() async throws {
        defer { cleanUp() }
        let mac = Mac()
        var levels: [(Float, Float)] = []
        mac.recorder.onLevels = { levels.append(($0, $1)) }
        _ = await mac.recorder.start(in: folder, microphoneUID: nil)
        await mac.pass(0.5, me: 0.3, them: 0)
        _ = await mac.recorder.stop()
        let last = try #require(levels.last)
        // 0.3 of full scale as a sine is -13.5 dB, root mean square.
        #expect(abs(last.0 + 13.5) < 1)
        #expect(last.1 < -100)
    }
}
