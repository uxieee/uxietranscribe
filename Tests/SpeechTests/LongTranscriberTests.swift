import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

@Suite(.serialized, .timeLimit(.minutes(3)))
struct LongTranscriberTests {
    /// Three stretches of 70 s with 1 s of silence between them, so it is cut at about 70.5 and 141.5 s.
    static let threeParts =
        TestSound.tone(seconds: 70, level: -20) + TestSound.silence(seconds: 1)
        + TestSound.tone(seconds: 70, level: -20) + TestSound.silence(seconds: 1) + TestSound.tone(seconds: 70, level: -20)

    @Test func wordTimesCountFromTheStartOfTheFile() async throws {
        try await withFile(Self.threeParts) { url in
            let engine = FakeLong()
            let result = try await engine.transcriber().transcribe(url) { _ in }
            #expect(result.words.map(\.text) == ["part0", "part1", "part2"])
            let starts = result.words.map(\.start)
            for (start, expected) in zip(starts, [1, 71.5, 142.5]) { #expect(abs(start - expected) < 0.3, "\(starts)") }
            for word in result.words { #expect(abs(word.end - word.start - 1) < 0.001) }
            #expect(!result.hasGap)
            #expect(abs(result.seconds - 212) < 0.1)
            #expect(result.peaks.count == 600)
            #expect(result.peaks.allSatisfy { (0...1).contains($0) })
            #expect(result.peaks[0] > 0.1 && result.peaks.min()! < result.peaks[0])
        }
    }

    @Test func progressOnlyGoesUpAndEndsAt1() async throws {
        try await withFile(Self.threeParts) { url in
            let seen = OSAllocatedUnfairLock(initialState: [Double]())
            _ = try await FakeLong().transcriber().transcribe(url) { value in seen.withLock { $0.append(value) } }
            let values = seen.withLock { $0 }
            #expect(values.count >= 3)
            #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }, "\(values)")
            #expect(values.first! > 0 && values.first! < 1 && values.last == 1, "\(values)")
        }
    }

    @Test func silentPartsAreSkipped() async throws {
        let sound = TestSound.tone(seconds: 100, level: -20) + TestSound.silence(seconds: 300)
        try await withFile(sound) { url in
            let engine = FakeLong()
            _ = try await engine.transcriber().transcribe(url) { _ in }
            let parts = await engine.lengths
            #expect(parts.count == 1, "\(parts)")
        }
    }

    @Test func aDictationStopsThePartAtOnce() async throws {
        try await withFile(TestSound.tone(seconds: 10, level: -20)) { url in
            let engine = FakeLong(hangs: 1)
            let transcriber = engine.transcriber()
            let work = Task { try await transcriber.transcribe(url) { _ in } }
            try await waitUntil("the part to start") { await engine.started == 1 }
            let start = ContinuousClock.now
            await transcriber.setDictating(true)
            try await waitUntil("the part to stop") { await engine.stopped == 1 }
            #expect(ContinuousClock.now - start < .seconds(1))
            // Nothing runs while the dictation lasts.
            try await Task.sleep(for: .milliseconds(300))
            #expect(await engine.started == 1)
            work.cancel()
            _ = await work.result
        }
    }

    @Test func thePartIsDoneAgainAfterTheDictation() async throws {
        try await withFile(TestSound.tone(seconds: 10, level: -20)) { url in
            let engine = FakeLong(hangs: 1)
            let transcriber = engine.transcriber()
            let work = Task { try await transcriber.transcribe(url) { _ in } }
            try await waitUntil("the part to start") { await engine.started == 1 }
            await transcriber.setDictating(true)
            try await waitUntil("the part to stop") { await engine.stopped == 1 }
            await transcriber.setDictating(false)
            let result = try await work.value
            #expect(result.words.map(\.text) == ["part1"])
            #expect(!result.hasGap)
            let (lengths, memories) = (await engine.lengths, await engine.memories)
            #expect(lengths.count == 2 && lengths[0] == lengths[1], "\(lengths)")
            #expect(memories[0] === memories[1], "finished windows must not be done twice")
        }
    }

    /// Stopped more often than a part may fail: a dictation is not a failure.
    @Test func dictationsNeverLeaveAGap() async throws {
        try await withFile(TestSound.tone(seconds: 10, level: -20)) { url in
            let engine = FakeLong(hangs: 3)
            let transcriber = engine.transcriber()
            let work = Task { try await transcriber.transcribe(url) { _ in } }
            for turn in 1...3 {
                try await waitUntil("try \(turn)") { await engine.started == turn }
                await transcriber.setDictating(true)
                try await waitUntil("stop \(turn)") { await engine.stopped == turn }
                await transcriber.setDictating(false)
            }
            #expect(try await work.value.words.map(\.text) == ["part3"])
        }
    }

    @Test func cancelStopsWithin1Second() async throws {
        try await withFile(TestSound.tone(seconds: 10, level: -20)) { url in
            let engine = FakeLong(hangs: 1)
            let transcriber = engine.transcriber()
            let work = Task { try await transcriber.transcribe(url) { _ in } }
            try await waitUntil("the part to start") { await engine.started == 1 }
            let start = ContinuousClock.now
            work.cancel()
            await #expect(throws: CancellationError.self) { _ = try await work.value }
            #expect(ContinuousClock.now - start < .seconds(1))
            #expect(await engine.stopped == 1)

            // Also while it waits for a dictation to end.
            await transcriber.setDictating(true)
            let waiting = Task { try await transcriber.transcribe(url) { _ in } }
            try await Task.sleep(for: .milliseconds(100))
            let second = ContinuousClock.now
            waiting.cancel()
            await #expect(throws: CancellationError.self) { _ = try await waiting.value }
            #expect(ContinuousClock.now - second < .seconds(1))
        }
    }

    @Test func aFailedPartLeavesAGap() async throws {
        try await withFile(Self.threeParts) { url in
            // The second part is asked twice and fails twice.
            let engine = FakeLong(fails: [1, 2])
            let result = try await engine.transcriber().transcribe(url) { _ in }
            #expect(result.words.map(\.text) == ["part0", "[missing]", "part3"])
            #expect(result.hasGap)
            #expect(abs(result.words[1].start - 70.5) < 0.3 && abs(result.words[1].end - 141.5) < 0.3)
        }
    }

    @Test func aPartThatFailsOnceIsTriedAgain() async throws {
        try await withFile(TestSound.tone(seconds: 10, level: -20)) { url in
            let result = try await FakeLong(fails: [0]).transcriber().transcribe(url) { _ in }
            #expect(result.words.map(\.text) == ["part1"] && !result.hasGap)
        }
    }

    @Test func withoutAModelItFailsAndLeavesNoGap() async throws {
        try await withFile(TestSound.tone(seconds: 10, level: -20)) { url in
            let transcriber = LongTranscriber(model: { nil }, transcribe: { _, _ in throw EngineError.noModel })
            await #expect(throws: EngineError.noModel) { _ = try await transcriber.transcribe(url) { _ in } }
        }
    }

    @Test func aNewModelStartsTheFileAgain() async throws {
        try await withFile(Self.threeParts) { url in
            let engine = FakeLong(switchesModelAt: 2)
            let seen = OSAllocatedUnfairLock(initialState: [Double]())
            let result = try await engine.transcriber().transcribe(url) { value in seen.withLock { $0.append(value) } }
            // Calls 0, 1 and 2 are thrown away. 3, 4 and 5 are the file with the new model.
            #expect(result.words.map(\.text) == ["part3", "part4", "part5"])
            let values = seen.withLock { $0 }
            #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }, "\(values)")
        }
    }

    /// A recording that was cut off, and one with a bad spot: what can be read is not thrown away.
    @Test(arguments: ["cut off", "damaged in the middle"])
    func aDamagedFileKeepsWhatCouldBeRead(_ damage: String) async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("sound.m4a")
            try await MediaFile.write(TestSound.tone(seconds: 200, level: -20), to: url)
            var data = try Data(contentsOf: url)
            if damage == "cut off" {
                data = data.prefix(data.count * 3 / 4)
            } else {
                spoil(&data, data.count / 2..<data.count / 2 + 4_000)
            }
            try data.write(to: url)
            let result = try await FakeLong().transcriber().transcribe(url) { _ in }
            let missing = try #require(result.words.last)
            #expect(result.words.count >= 2 && missing.text == "[missing]", "\(result.words.map(\.text))")
            #expect(result.hasGap)
            #expect(missing.start > 60 && missing.start < 160, "\(missing)")
            #expect(abs(missing.end - 200) < 1 && abs(result.seconds - 200) < 1, "\(missing.end) \(result.seconds)")
            // The drawing keeps its times: nothing is drawn where nothing was read.
            #expect(result.peaks.count == 600 && result.peaks[0] > 0.1 && result.peaks[599] == 0)
        }
    }

    @Test func aFileWithNothingToReadCannotBeOpened() async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("sound.m4a")
            try await MediaFile.write(TestSound.tone(seconds: 20, level: -20), to: url)
            var data = try Data(contentsOf: url)
            // The sound itself, not the index in front of it.
            let sound = try #require(data.range(of: Data("mdat".utf8)))
            spoil(&data, sound.upperBound..<data.count)
            try data.write(to: url)
            await #expect(throws: MediaError.cannotOpen) {
                _ = try await FakeLong().transcriber().transcribe(url) { _ in }
            }
        }
    }

    /// A damaged file can claim any length. It must not be believed.
    @Test func aClaimedLengthIsOnlyBelievedWithinReason() {
        #expect(LongTranscriber.end(claimed: 200, read: 145) == 200)
        #expect(LongTranscriber.end(claimed: 100, read: 145) == 145)
        for claimed: Double in [1e18, .infinity, .nan, -5, 3_600_000] {
            #expect(LongTranscriber.end(claimed: claimed, read: 145) == 145, "\(claimed)")
        }
    }

    @Test func musicUnderTheVoiceStillFinishes() async throws {
        try await withFile(TestSound.tone(seconds: 20 * 60, level: -20)) { url in
            let engine = FakeLong()
            let transcriber = engine.transcriber()
            _ = try await transcriber.transcribe(url) { _ in }
            let lengths = await engine.lengths
            #expect(lengths.allSatisfy { $0 <= 180 * 16_000 }, "\(lengths.map { $0 / 16_000 })")
            #expect(lengths.reduce(0, +) == 20 * 60 * 16_000)
            #expect(await transcriber.mostHeld <= 185 * 16_000)
        }
    }

    /// The dictation cuts, pinned before long files got their own rule.
    @Test func dictationsAreCutAsBefore() {
        var segmenter = PauseSegmenter(mode: .pauses)
        let sound = Self.threeParts + TestSound.tone(seconds: 400, level: -20)
        var parts = segmenter.append(sound)
        if let last = segmenter.finish() { parts.append(last) }
        #expect(parts.map(\.upperBound) == [1_128_000, 2_264_000, sound.count])
    }

    @Test func aLongStretchIsCutAtItsQuietestMomentAfter2Minutes() {
        var sound = TestSound.tone(seconds: 200, level: -20)
        // A small dip, too small to be a pause.
        for i in 150 * 16_000..<150 * 16_000 + 4_800 { sound[i] *= 0.5 }
        var segmenter = PauseSegmenter(mode: .longMedia)
        let parts = segmenter.append(sound)
        #expect(parts.count == 1)
        #expect(abs(Double(parts.first?.upperBound ?? 0) / 16_000 - 150.15) < 0.2, "\(parts)")
    }

    @Test func wordsComeFromTokenTimes() {
        let timings = [("▁Hel", 0.1, 0.2), ("lo", 0.2, 0.4), ("▁there", 0.6, 0.9), (".", 0.9, 1.4)].map {
            TokenTiming(token: $0.0, tokenId: 0, startTime: $0.1, endTime: $0.2, confidence: 1)
        }
        #expect(
            Engine.words("Hello there.", timings: timings, seconds: 1)
                == [TimedWord(text: "Hello", start: 0.1, end: 0.4), TimedWord(text: "there.", start: 0.6, end: 1)])
    }

    @Test func withoutTokenTimesWordsAreSpreadEvenly() {
        #expect(
            Engine.words("one two", timings: nil, seconds: 4)
                == [TimedWord(text: "one", start: 0, end: 2), TimedWord(text: "two", start: 2, end: 4)])
        #expect(Engine.words(" ", timings: [], seconds: 4) == [])
    }
}

private func spoil(_ data: inout Data, _ range: Range<Int>) {
    data.replaceSubrange(range, with: range.indices.map { UInt8(truncatingIfNeeded: $0 * 91 + 5) })
}

private func withFile(_ sound: [Float], _ body: (URL) async throws -> Void) async throws {
    try await withMediaFolder { folder in
        let url = folder.appendingPathComponent("sound.wav")
        try await MediaFile.write(sound, to: url)
        try await body(url)
    }
}

/// Answers each call with "partN", where N counts the calls, as a word from 1 to 2 s into the part.
private actor FakeLong {
    struct Broke: Error {}

    private var hangs: Int
    private let fails: Set<Int>
    private let switchesModelAt: Int?
    private var model = ModelID.ultra
    private(set) var started = 0
    private(set) var stopped = 0
    private(set) var lengths: [Int] = []
    private(set) var memories: [BatchWindowReuseContext?] = []

    /// `hangs` calls never answer until they are cancelled.
    init(hangs: Int = 0, fails: Set<Int> = [], switchesModelAt: Int? = nil) {
        self.hangs = hangs
        self.fails = fails
        self.switchesModelAt = switchesModelAt
    }

    nonisolated func transcriber() -> LongTranscriber {
        LongTranscriber(model: { await self.model }, transcribe: { try await self.hear($0, $1) })
    }

    private func hear(_ sound: [Float], _ memory: BatchWindowReuseContext?) async throws -> [TimedWord] {
        let call = started
        started += 1
        lengths.append(sound.count)
        memories.append(memory)
        if hangs > 0 {
            hangs -= 1
            do { try await Task.sleep(for: .seconds(60)) } catch {
                stopped += 1
                throw error
            }
        }
        if call == switchesModelAt { model = .v3 }
        if fails.contains(call) { throw Broke() }
        return [TimedWord(text: "part\(call)", start: 1, end: 2)]
    }
}
