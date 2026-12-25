import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

@Suite(.timeLimit(.minutes(1)))
struct LiveSessionTests {
    @Test func partsComeBackInOrderEvenWhenALaterOneIsFirst() async {
        let model = FakeModel()
        await model.hold(0, until: 1)
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .text(SpokenText(text: "part0 part1 part2", hasGap: false)))
        #expect(await model.finished.first != 0)
    }

    @Test func onlyTheLastPartIsLeftAtStop() async throws {
        let model = FakeModel()
        let session = session(model)
        await feed(session, parts: 3)
        try await waitUntil("two finished parts") { await model.finished.count >= 2 }
        #expect(await model.calls.map(\.part) == [0, 1])
        let result = await session.finish()
        #expect(await model.calls.map(\.part) == [0, 1, 2])
        #expect(await model.calls.last!.samples < 11 * 16_000)
        #expect(result == .text(SpokenText(text: "part0 part1 part2", hasGap: false)))
    }

    @Test func oneFailureIsRetriedOnce() async {
        let model = FakeModel(answers: [1: [nil]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .text(SpokenText(text: "part0 part1 part2", hasGap: false)))
        #expect(await model.count(1) == 2)
    }

    @Test func twoFailuresLeaveAMarkedGap() async {
        let model = FakeModel(answers: [1: [nil, nil]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .text(SpokenText(text: "part0 [missing] part2", hasGap: true)))
        #expect(await model.count(1) == 2)
    }

    @Test func everyPartFailingIsAFailure() async {
        let model = FakeModel(answers: [0: [nil, nil], 1: [nil, nil], 2: [nil, nil]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .failed)
    }

    @Test func quietSoundNeverReachesTheModel() async {
        for sound in [TestSound.noise(seconds: 20, level: -60), TestSound.silence(seconds: 3), []] {
            let model = FakeModel()
            let session = session(model)
            await session.append(sound)
            #expect(await session.finish() == .quiet)
            #expect(await model.calls.isEmpty)
        }
    }

    @Test(arguments: [0.05, 0.12, 0.45]) func aShortWordReachesTheModel(_ seconds: Double) async {
        let model = FakeModel()
        let session = session(model)
        await session.append(TestSound.silence(seconds: 0.33) + voice(0, seconds: seconds))
        #expect(await session.finish() == .text(SpokenText(text: "part0", hasGap: false)))
    }

    @Test func clearSoundWithoutAnAnswerIsRetriedThenAFailure() async {
        let model = FakeModel(answers: [0: ["", "  "]])
        let session = session(model)
        await session.append(voice(0, seconds: 2))
        #expect(await session.finish() == .failed)
        #expect(await model.count(0) == 2)
    }

    @Test func clearSoundIsHeardOnTheSecondTry() async {
        let model = FakeModel(answers: [0: [""]])
        let session = session(model)
        await session.append(voice(0, seconds: 2))
        #expect(await session.finish() == .text(SpokenText(text: "part0", hasGap: false)))
    }

    @Test func aClickWithoutAnAnswerIsQuietWithoutARetry() async {
        let model = FakeModel(answers: [0: ["", ""]])
        let session = session(model)
        await session.append(voice(0, seconds: 0.2) + TestSound.silence(seconds: 1))
        #expect(await session.finish() == .quiet)
        #expect(await model.count(0) == 1)
    }

    @Test func aClickBetweenTwoPartsIsNotAGap() async {
        let model = FakeModel(answers: [1: ["", ""]])
        let session = session(model)
        let quiet = TestSound.silence(seconds: 0.5)
        await session.append(voice(0, seconds: 10) + quiet)
        await session.append(TestSound.silence(seconds: 5) + voice(1, seconds: 0.2) + TestSound.silence(seconds: 5))
        await session.append(voice(2, seconds: 10))
        guard case .text(let spoken) = await session.finish() else {
            Issue.record("expected text")
            return
        }
        #expect(!spoken.hasGap)
        #expect(!spoken.text.contains("[missing]"))
    }

    /// 14 dB under the voice: clear sound, but not somebody talking.
    @Test func noiseBetweenTwoPartsAddsNothingAndIsNotTriedAgain() async {
        let noise = -8
        let model = FakeModel(answers: [noise: ["", "never asked"]])
        let session = session(model)
        await feed(session, [0, noise, 2])
        guard case .text(let spoken) = await session.finish() else {
            Issue.record("expected text")
            return
        }
        #expect(!spoken.hasGap && !spoken.text.contains("missing") && !spoken.text.contains("never"))
        #expect(await model.count(noise) == 1)
    }

    @Test func aLoudEmptyPartIsTriedAgainWithSilenceInFront() async {
        let model = FakeModel(answers: [1: [""]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .text(SpokenText(text: "part0 part1 part2", hasGap: false)))
        let calls = await model.calls.filter { $0.part == 1 }
        #expect(calls.count == 2)
        #expect(calls[1].samples - calls[0].samples == 4_800 && calls[1].startsSilent)
    }

    @Test func aLoudPartThatStaysEmptyIsMissing() async {
        let model = FakeModel(answers: [1: ["", ""]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .text(SpokenText(text: "part0 [missing] part2", hasGap: true)))
        #expect(await model.count(1) == 2)
    }

    @Test func aLoudPartThatFailsOnTheSecondTryIsMissing() async {
        let model = FakeModel(answers: [1: ["", nil]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .text(SpokenText(text: "part0 [missing] part2", hasGap: true)))
    }

    @Test func everyPartEmptyIsAFailure() async {
        let model = FakeModel(answers: [0: ["", ""], 1: ["", ""], 2: ["", ""]])
        let session = session(model)
        await feed(session, parts: 3)
        #expect(await session.finish() == .failed)
    }

    @Test func aFailedPartAndAQuietPartIsAFailure() async {
        let model = FakeModel(answers: [0: [nil, nil]])
        let session = session(model)
        await session.append(voice(0, seconds: 10) + TestSound.silence(seconds: 12))
        #expect(await session.finish() == .failed)
    }

    @Test func soundIsKeptUntilFinishReturns() async {
        let model = FakeModel(answers: [0: [nil]])
        let session = session(model)
        await model.hold(2, until: 0)
        await feed(session, parts: 3)
        let all = await session.samplesHeld
        #expect(all > 30 * 16_000)
        await model.onCall { #expect(await session.samplesHeld == all) }
        _ = await session.finish()
        #expect(await session.samplesHeld == 0)
    }

    @Test func cancelReleasesTheSoundAndStopsTheWork() async throws {
        let model = FakeModel()
        let session = session(model)
        await model.hold(0, until: 9)
        await feed(session, parts: 2)
        try await waitUntil("the first call") { await !model.calls.isEmpty }
        await session.cancel()
        #expect(await session.samplesHeld == 0)
        await session.append(voice(1, seconds: 1))
        #expect(await session.samplesHeld == 0)
        #expect(await session.finish() == .quiet)
        #expect(await model.calls.count == 1)
    }

    @Test func cancelDuringFinishEndsIt() async throws {
        let model = FakeModel()
        let session = session(model)
        await model.hold(0, until: 9)
        await session.append(voice(0, seconds: 2))
        async let result = session.finish()
        try await waitUntil("the first call") { await !model.calls.isEmpty }
        await session.cancel()
        #expect(await result == .quiet)
        #expect(await session.samplesHeld == 0)
    }

    @Test(arguments: [JoinMode.pauses, .fluidAudio])
    func aLongPartIsTranscribedAgainEveryThirteenSecondsWithOneMemory(_ mode: JoinMode) async throws {
        let model = FakeModel()
        let session = session(model, mode: mode)
        for second in 1...45 {
            await session.append(voice(0, seconds: 1))
            let expected = second < 16 ? 0 : (second - 16) / 13 + 1
            try await waitUntil("pass \(expected) at \(second) s") { await model.finished.count >= expected }
        }
        #expect(await model.calls.map(\.samples) == [16, 29, 42].map { $0 * 16_000 })
        #expect(await session.finish() == .text(SpokenText(text: "part0", hasGap: false)))
        let calls = await model.calls
        #expect(calls.map(\.samples) == [16, 29, 42, 45].map { $0 * 16_000 })
        #expect(Set(calls.map(\.memory)).count == 1 && calls[0].memory != nil)
    }

    @Test func shortPartsNeedNoMemory() async {
        let model = FakeModel()
        let session = session(model)
        await feed(session, parts: 3)
        _ = await session.finish()
        #expect(await model.calls.allSatisfy { $0.memory == nil })
    }

    /// Parts of 6 to 14 s, to keep the sound short, unless a mode is given.
    // MARK: Keeping the model in memory

    @Test func theModelIsWokenAtTheFirstSoundAndEveryTwoSeconds() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let session = waking { count.withLock { $0 += 1 } }
        var expected = 1
        for tenth in 1...100 {  // ten seconds in 0.1 s bites
            await session.append(voice(0, seconds: 0.1))
            if tenth == 21 || tenth == 41 || tenth == 61 || tenth == 81 { expected += 1 }
            try await waitUntil("wake \(expected) at \(tenth) tenths") { count.withLock { $0 } >= expected }
            #expect(count.withLock { $0 } == expected, "at \(tenth) tenths")
        }
    }

    @Test func nothingIsWokenBeforeSoundOrAfterTheEnd() async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let wake: @Sendable () async -> Void = { count.withLock { $0 += 1 } }
        let silent = waking(wake)
        _ = await silent.finish()
        #expect(count.withLock { $0 } == 0)
        let cancelled = waking(wake)
        await cancelled.cancel()
        await cancelled.append(voice(0, seconds: 5))
        try await Task.sleep(for: .milliseconds(20))
        #expect(count.withLock { $0 } == 0)
    }

    /// Stop, Esc, sleep and a lost microphone all end a session with `finish` or `cancel`.
    @Test(arguments: [true, false]) func aWakeThatHasNotStartedIsDroppedWhenTheRecordingEnds(_ finishes: Bool) async throws {
        let count = OSAllocatedUnfairLock(initialState: 0)
        let isOver = OSAllocatedUnfairLock(initialState: false)
        let pauses = OSAllocatedUnfairLock(initialState: 0)
        let session = LiveSession(
            transcribe: { try await FakeModel().hear($0, memory: $1) }, segmenter: PauseSegmenter(earliest: 6, decision: 14),
            wake: { count.withLock { $0 += 1 } },
            pause: {
                // Holds on until the test lets go, cancelled or not. So an end of the recording that waited for it
                // would only get through after it gave up, and would find it over. No time is measured.
                await Task.detached {
                    let givingUp = ContinuousClock.now + .seconds(30)
                    while !isOver.withLock({ $0 }), ContinuousClock.now < givingUp {
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                }.value
                pauses.withLock { $0 += 1 }
            })
        await session.append(voice(0, seconds: 1))
        if finishes { _ = await session.finish() } else { await session.cancel() }
        #expect(pauses.withLock { $0 } == 0, "the end of a recording must not wait for the pause")
        isOver.withLock { $0 = true }
        try await waitUntil("the pause to end") { pauses.withLock { $0 } == 1 }
        for _ in 0..<50 { await Task.yield() }
        #expect(count.withLock { $0 } == 0)
    }

    @Test func aSlowWakeNeverHoldsUpTheSoundOrTheText() async throws {
        let session = waking { try? await Task.sleep(for: .seconds(30)) }
        let start = ContinuousClock.now
        await feed(session, parts: 1)
        #expect(await session.finish() == .text(SpokenText(text: "part0", hasGap: false)))
        #expect(ContinuousClock.now - start < .seconds(10))
    }

    private func waking(_ wake: @escaping @Sendable () async -> Void) -> LiveSession {
        let model = FakeModel()
        return LiveSession(
            transcribe: { try await model.hear($0, memory: $1) }, segmenter: PauseSegmenter(earliest: 6, decision: 14), wake: wake, pause: {})
    }

    private func session(_ model: FakeModel, mode: JoinMode? = nil) -> LiveSession {
        let segmenter = mode.map(PauseSegmenter.init(mode:)) ?? PauseSegmenter(earliest: 6, decision: 14)
        return LiveSession(transcribe: { try await model.hear($0, memory: $1) }, segmenter: segmenter)
    }

    /// Ten seconds of voice per part with half a second between them, in 0.1 s bites like a microphone.
    private func feed(_ session: LiveSession, parts: Int) async { await feed(session, Array(0..<parts)) }

    private func feed(_ session: LiveSession, _ parts: [Int]) async {
        let sound = parts.map { voice($0, seconds: 10) }.joined(separator: TestSound.silence(seconds: 0.5)).map(\.self)
        for start in stride(from: 0, to: sound.count, by: 1_600) {
            await session.append(Array(sound[start..<min(start + 1_600, sound.count)]))
        }
    }
}

/// Steady sound whose height says which part it is, so the fake model can tell.
private func voice(_ part: Int, seconds: Double) -> [Float] {
    [Float](repeating: 0.1 + 0.01 * Float(part), count: Int(seconds * 16_000))
}

private actor FakeModel {
    struct Call { let part: Int, samples: Int, memory: ObjectIdentifier?, startsSilent: Bool }
    struct Failure: Error {}

    private(set) var calls: [Call] = []
    private(set) var finished: [Int] = []
    /// What to answer first, per part. nil is a failure. After that it answers "part<n>".
    private var answers: [Int: [String?]]
    private var holds: [Int: Int] = [:]
    private var check: (@Sendable () async -> Void)?

    init(answers: [Int: [String?]] = [:]) { self.answers = answers }
    func hold(_ part: Int, until other: Int) { holds[part] = other }
    func onCall(_ check: @escaping @Sendable () async -> Void) { self.check = check }
    func count(_ part: Int) -> Int { calls.count { $0.part == part } }

    func hear(_ samples: [Float], memory: BatchWindowReuseContext?) async throws -> String {
        let part = Int(((samples.max()! - 0.1) / 0.01).rounded())
        calls.append(Call(part: part, samples: samples.count, memory: memory.map(ObjectIdentifier.init), startsSilent: samples[0] == 0))
        await check?()
        if let other = holds[part] {
            try await waitUntil("part \(other)") { finished.contains(other) }
        }
        let answer = answers[part]?.isEmpty == false ? answers[part]!.removeFirst() : "part\(part)"
        finished.append(part)
        guard let answer else { throw Failure() }
        return answer
    }
}
