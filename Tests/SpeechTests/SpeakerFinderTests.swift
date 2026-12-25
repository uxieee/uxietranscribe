import Contracts
import Foundation
import Testing
import os

@testable import Speech

/// Stands in for the speaker model. A window's "speaker" is read from how loud it is: 0.1 is "a", 0.2 is "b".
private actor FakeVoices: VoicePipeline {
    private let takes: Duration
    private(set) var started = 0
    private(set) var finished = 0
    private(set) var embedded: [Int] = []  // samples in each piece
    private(set) var loudest: [Float] = []

    init(takes: Duration = .zero) {
        self.takes = takes
    }

    func part(_ samples: [Float]) async throws -> any Sendable {
        started += 1
        try await Task.sleep(for: takes)
        finished += 1
        return (samples.map(abs).max() ?? 0, Double(samples.count) / 16_000)
    }

    func speakers(_ parts: [any Sendable], starts: [Double]) async throws -> HeardSpeakers {
        var heard = HeardSpeakers(spans: [])
        for (part, start) in zip(parts, starts) {
            let (peak, seconds) = part as! (Float, Double)
            guard peak > 0.01 else { continue }
            let label = peak > 0.15 ? "b" : "a"
            heard.spans.append((label, start, start + seconds))
        }
        return heard
    }

    func embed(_ samples: [Float]) async throws -> [Float] {
        started += 1
        try await Task.sleep(for: takes)
        finished += 1
        embedded.append(samples.count)
        loudest.append(samples.map(abs).max() ?? 0)
        return [samples.map(abs).max() ?? 0, 1]
    }
}

private func level(_ value: Float, seconds: Double) -> [Float] {
    (0..<Int(seconds * 16_000)).map { $0.isMultiple(of: 2) ? value : -value }
}

private func withSound(_ sound: [Float], _ body: (URL) async throws -> Void) async throws {
    try await withMediaFolder { folder in
        let url = folder.appendingPathComponent("talk.wav")
        try await MediaFile.write(sound, to: url)
        try await body(url)
    }
}

private func finder(_ voices: FakeVoices) -> SpeakerFinder {
    SpeakerFinder(pipeline: { voices })
}

@Suite(.serialized, .timeLimit(.minutes(2)))
struct SpeakerFinderTests {
    @Test func speakersAreNumberedInTheOrderTheyFirstSpeak() async throws {
        // "b" speaks first, so "b" is speaker 1.
        try await withSound(level(0.2, seconds: 10) + level(0.1, seconds: 10) + level(0.2, seconds: 10)) { url in
            let found = try await finder(FakeVoices()).find(in: url) { _ in }
            #expect(found.spans.first?.speaker == 1)
            #expect(found.spans.map(\.start) == found.spans.map(\.start).sorted())
            #expect(Set(found.spans.map(\.speaker)) == [1, 2])
            // Speaker 2 is "a", heard alone only in the window from 10 to 20.
            #expect(found.spans.filter { $0.speaker == 2 } == [SpeakerSpan(speaker: 2, start: 10, end: 20)])
        }
    }

    /// Windows overlap, so the time counted for a speaker is the time covered, not the sum of the windows.
    @Test func secondsOfVoiceAreNotCountedTwice() async throws {
        try await withSound(level(0.1, seconds: 30)) { url in
            let found = try await finder(FakeVoices()).find(in: url) { _ in }
            #expect(found.spans == [SpeakerSpan(speaker: 1, start: 0, end: 30)])
        }
    }

    /// Lengths that don't end where a window does: the rest of the file is heard too.
    @Test(arguments: [10.5, 31.0, 33.7])
    func theEndOfARecordingIsHeard(_ seconds: Double) async throws {
        try await withSound(level(0.1, seconds: seconds)) { url in
            let found = try await finder(FakeVoices()).find(in: url) { _ in }
            #expect(found.spans.count == 1 && found.spans.first?.start == 0)
            #expect(abs((found.spans.last?.end ?? 0) - seconds) < 0.001)
        }
    }

    @Test func aShortRecordingIsOneWindow() async throws {
        try await withSound(level(0.1, seconds: 3)) { url in
            let voices = FakeVoices()
            let found = try await finder(voices).find(in: url) { _ in }
            #expect(await voices.started == 1)
            #expect(found.spans == [SpeakerSpan(speaker: 1, start: 0, end: 3)])
        }
    }

    @Test func progressRisesAndEndsAtOne() async throws {
        try await withSound(level(0.1, seconds: 45)) { url in
            let seen = OSAllocatedUnfairLock(initialState: [Double]())
            _ = try await finder(FakeVoices()).find(in: url) { p in seen.withLock { $0.append(p) } }
            let all = seen.withLock { $0 }
            #expect(all.count > 3 && all == all.sorted() && all.last == 1 && all.dropLast().allSatisfy { $0 < 1 })
        }
    }

    @Test func cancelStopsSoon() async throws {
        try await withSound(level(0.1, seconds: 120)) { url in
            let voices = FakeVoices(takes: .milliseconds(300))
            let finder = finder(voices)
            let work = Task { try await finder.find(in: url) { _ in } }
            while await voices.started == 0 { try await Task.sleep(for: .milliseconds(5)) }
            let start = ContinuousClock.now
            work.cancel()
            await #expect(throws: CancellationError.self) { try await work.value }
            #expect(ContinuousClock.now - start < .milliseconds(200))
            #expect(await voices.started == 1)
        }
    }

    @Test func aDictationStopsTheWindowAndItIsDoneAgain() async throws {
        try await withSound(level(0.1, seconds: 30)) { url in
            let voices = FakeVoices(takes: .milliseconds(100))
            let finder = finder(voices)
            let work = Task { try await finder.find(in: url) { _ in } }
            while await voices.started == 0 { try await Task.sleep(for: .milliseconds(5)) }
            await finder.setDictating(true)
            try await Task.sleep(for: .milliseconds(300))
            let during = await (voices.started, voices.finished)
            try await Task.sleep(for: .milliseconds(300))
            #expect(await voices.started == during.0, "nothing starts while dictating")
            #expect(during.1 == 0, "the window in the way was stopped")
            await finder.setDictating(false)
            let found = try await work.value
            #expect(found.spans == [SpeakerSpan(speaker: 1, start: 0, end: 30)])
            #expect(await voices.finished == voices.started - 1)
        }
    }

    @Test func aFileWithNoSoundAtAllIsNobody() async throws {
        try await withSound(level(0, seconds: 25)) { url in
            let voices = FakeVoices()
            let found = try await finder(voices).find(in: url) { _ in }
            #expect(found == FoundSpeakers(spans: []))
            #expect(await voices.started == 0, "silence is not worth a model pass")
        }
    }

    @Test func aVoiceIsMadeFromTheGivenSpansOnly() async throws {
        try await withSound(level(0.3, seconds: 20) + level(0.1, seconds: 15) + level(0.3, seconds: 5)) { url in
            let voices = FakeVoices()
            let voice = try await finder(voices).voice(
                in: url, spans: [SpeakerSpan(speaker: 1, start: 21, end: 33)])
            #expect(voice?.seconds == 12)
            #expect(await voices.embedded.reduce(0, +) == 12 * 16_000)
            #expect(await voices.loudest.allSatisfy { $0 < 0.2 })
        }
    }

    @Test func underTenSecondsOfVoiceIsNil() async throws {
        try await withSound(level(0.1, seconds: 40)) { url in
            let voices = FakeVoices()
            // The second span runs past the end: only 1 s of it is there.
            let spans = [SpeakerSpan(speaker: 1, start: 0, end: 8), SpeakerSpan(speaker: 1, start: 39, end: 60)]
            let short = try await finder(voices).voice(in: url, spans: spans)
            #expect(short == nil)
            #expect(await voices.started == 0)
            let none = try await finder(voices).voice(in: url, spans: [])
            #expect(none == nil)
        }
    }

    @Test func longerStretchesCountForMore() async throws {
        try await withSound(level(0.3, seconds: 10) + level(0.1, seconds: 5)) { url in
            let voice = try await finder(FakeVoices()).voice(
                in: url,
                spans: [SpeakerSpan(speaker: 1, start: 0, end: 10), SpeakerSpan(speaker: 1, start: 10, end: 15)])
            #expect(abs(voice!.numbers[0] - (0.3 * 2 + 0.1) / 3) < 0.01)
        }
    }

    @Test func withoutTheModelItSaysSo() async throws {
        try await withSound(level(0.1, seconds: 12)) { url in
            let empty = url.deletingLastPathComponent().appendingPathComponent("Models")
            let finder = SpeakerFinder(models: SpeakerModels(root: empty))
            await #expect(throws: EngineError.notDownloaded) { try await finder.find(in: url) { _ in } }
            await #expect(throws: EngineError.notDownloaded) {
                try await finder.voice(in: url, spans: [SpeakerSpan(speaker: 1, start: 0, end: 11)])
            }
            #expect(!FileManager.default.fileExists(atPath: empty.path), "asking must not create or fetch anything")
        }
    }
}
