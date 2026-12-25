import AVFoundation
import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

private let environment = ProcessInfo.processInfo.environment
private let appData = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("uxietranscribe")
private let models = appData.appendingPathComponent("Models")
/// Speeds from tests must not reach the Models page.
private let testSpeeds = URL(filePath: "/dev/null")
/// One for all tests, like in the app: two stores must not check the same folder at once.
private let liveStore = ModelStore(root: models, speeds: testSpeeds, fetch: ModelStore.fluidAudio)

/// Real models, real downloads. Run with UXIE_LIVE=1.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: environment["UXIE_LIVE"] == "1"))
struct EngineLiveTests {
    init() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
    }

    @Test func hearsNineWords() async throws {
        let engine = try await readyEngine(.ultra)
        let sound = try await Voice.say("The quick brown fox jumps over the lazy dog")
        let text = try await engine.transcribe(sound, reuse: nil)
        #expect(plain(text) == "the quick brown fox jumps over the lazy dog")
    }

    @Test func hearsYesInUnderASecond() async throws {
        let engine = try await readyEngine(.ultra)
        let sound = Voice.trimmed(try await Voice.say("yes"))
        print("yes lasts \(Double(sound.count) / 16_000) s")
        #expect(sound.count < 16_000)
        #expect(plain(try await engine.transcribe(sound, reuse: nil)) == "yes")
    }

    /// The whole way: a session, a word of 0.45 s, and a model that is still loading when the user stops.
    @Test func aSessionWaitsForTheModelAndHearsYes() async throws {
        try await liveStore.download(.ultra)
        let engine = Engine(store: liveStore)
        let sound = Voice.trimmed(try await Voice.say("yes"))
        async let loading: Void = engine.load(.ultra)
        let session = await engine.makeSession()
        await session.append(sound)
        #expect(await !engine.isReady())
        let outcome = await session.finish()
        try await loading
        guard case .text(let spoken) = outcome else {
            Issue.record("expected text, got \(outcome)")
            return
        }
        print("a 0.45 s yes through a session gives text: \(plain(spoken.text) == "yes")")
        #expect(plain(spoken.text) == "yes" && !spoken.hasGap)
    }

    @Test func wakingLeavesNoSpeedAndKeepsNoSound() async throws {
        let speeds = FileManager.default.temporaryDirectory.appendingPathComponent("uxie-wake-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: speeds) }
        let store = ModelStore(root: models, speeds: speeds, fetch: ModelStore.fluidAudio)
        try await store.download(.ultra)
        let engine = Engine(store: store)
        try await engine.load(.ultra)
        await engine.wake()
        #expect(await store.speed(.ultra) == nil)
        #expect(!FileManager.default.fileExists(atPath: speeds.path))
        let sound = try await Voice.say("The quick brown fox jumps over the lazy dog")
        async let again: Void = engine.wake()
        let text = try await engine.transcribe(sound, reuse: nil)
        _ = await again
        #expect(plain(text) == "the quick brown fox jumps over the lazy dog")
    }

    /// The silent passes end with the recording: afterwards the process does nothing.
    @Test func nothingRunsAfterARecordingEnds() async throws {
        try await liveStore.download(.ultra)
        let engine = Engine(store: liveStore)
        try await engine.load(.ultra)
        let session = await engine.makeSession()
        await session.append(TestSound.tone(seconds: 1, level: -20))
        _ = await session.finish()
        try await Task.sleep(for: .seconds(2))
        func processorTime() -> Double {
            var used = rusage()
            getrusage(RUSAGE_SELF, &used)
            return Double(used.ru_utime.tv_sec + used.ru_stime.tv_sec)
                + Double(used.ru_utime.tv_usec + used.ru_stime.tv_usec) / 1_000_000
        }
        let before = processorTime()
        try await Task.sleep(for: .seconds(10))
        let used = processorTime() - before
        print("processor time in 10 s after a recording: \(Int(used * 1_000)) ms")
        #expect(used < 0.2)
    }

    @Test func oldModelWorksWhileTheNewOneLoads() async throws {
        let store = liveStore
        try await store.download(.ultra)
        try await store.download(.v3)
        let engine = Engine(store: store)
        try await engine.load(.ultra)
        let sound = try await Voice.say("The quick brown fox jumps over the lazy dog")
        let isDone = OSAllocatedUnfairLock(initialState: false)
        let loading = Task {
            try await engine.load(.v3)
            isDone.withLock { $0 = true }
        }
        var answers = 0
        repeat {
            #expect(await engine.isReady())
            let text = plain(try await engine.transcribe(sound, reuse: nil))
            #expect(text == "the quick brown fox jumps over the lazy dog")
            if !isDone.withLock({ $0 }) { answers += 1 }
        } while !isDone.withLock { $0 }
        try await loading.value
        print("answers while v3 was loading: \(answers)")
        #expect(answers > 0)
        #expect(await store.speed(.ultra) != nil)
    }

    @Test func realDownloadCanBeCancelled() async throws {
        let root = appData.appendingPathComponent("CancelTest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelStore(root: root)
        let updates = await store.updates()
        let download = Task { try await store.download(.phonon2) }
        for await (id, status) in updates where id == .phonon2 {
            if case .downloading(let part) = status, part > 0.01 { break }
        }
        await store.cancel(.phonon2)
        await #expect(throws: (any Error).self) { try await download.value }
        #expect(await store.status(.phonon2) == .absent)
        #expect(await ModelStore(root: root).status(.phonon2) == .absent)
    }

    /// Real files, checked against the pinned commit by hash. Only what differs is downloaded.
    @Test(arguments: ModelID.allCases) func filesOnThisMacMatchThePinnedCommit(_ id: ModelID) async throws {
        let store = liveStore
        try await store.download(id)
        #expect(await store.status(id) == .ready)
        let version = try String(contentsOf: store.folder(id).appendingPathComponent(".fluidaudio-revision"), encoding: .utf8)
        #expect(version.trimmingCharacters(in: .whitespacesAndNewlines) == id.commit)
        #expect(ModelHub.offlineMode)
    }

    @Test func leavesNoAudioOnDisk() async throws {
        let engine = try await readyEngine(.ultra)
        _ = try await engine.transcribe(TestSound.tone(seconds: 1, level: -20), reuse: nil)
        let kinds: Set = ["wav", "caf", "m4a", "aif", "aiff", "mp3", "flac", "aac", "ogg", "opus", "pcm", "raw"]
        let files = FileManager.default.enumerator(at: appData, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        let found = try #require(files)
        #expect(!found.isEmpty)
        #expect(found.filter { kinds.contains($0.pathExtension.lowercased()) }.isEmpty)
    }
}

/// The first time, macOS prepares each model for this Mac. Phonon-2 took over 5 minutes on a busy Mac.
@Suite(.serialized, .timeLimit(.minutes(15)), .enabled(if: environment["UXIE_LIVE"] == "1"))
struct OtherModelsEngineLiveTests {
    init() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
    }

    @Test(arguments: [ModelID.phonon2, .v3])
    func otherModelsHearNineWords(_ id: ModelID) async throws {
        let engine = try await readyEngine(id)
        let sound = try await Voice.say("The quick brown fox jumps over the lazy dog")
        #expect(plain(try await engine.transcribe(sound, reuse: nil)) == "the quick brown fox jumps over the lazy dog")
    }
}

/// Speed of Ultra and v3 on 13 s of speech. Run alone, with UXIE_SPEED=1.
@Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: environment["UXIE_SPEED"] == "1"))
struct EngineSpeedTests {
    @Test func ultraAgainstV3() async throws {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        let long = try await Voice.say(
            "Good morning everyone. Today I would like to talk about the garden behind the old library. "
                + "The roses need more water in the summer, and the benches should be painted before the end of the month. "
                + "If anybody has a spare ladder, please bring it on Saturday, because the apple trees are taller than we expected.")
        let sound = Array(long.prefix(13 * 16_000))
        #expect(sound.count == 13 * 16_000)
        let ultra = try await readyEngine(.ultra)
        let v3 = try await readyEngine(.v3)
        var times: [String: [Double]] = [:]
        // Taking turns, so a busy moment on the Mac hits both.
        for run in 0..<33 {
            for (name, engine) in [("ultra", ultra), ("v3", v3)] {
                let start = ContinuousClock.now
                _ = try await engine.transcribe(sound, reuse: nil)
                let took = (ContinuousClock.now - start) / .milliseconds(1)
                if run >= 3 { times[name, default: []].append(took) }
            }
        }
        for name in ["ultra", "v3"] {
            let sorted = times[name]!.sorted()
            let median = (sorted[14] + sorted[15]) / 2
            print(
                "SPEED \(name) runs=\(sorted.count) median=\(String(format: "%.1f", median)) ms "
                    + "slowest5%=\(String(format: "%.1f", sorted[28])) ms max=\(String(format: "%.1f", sorted[29])) ms")
        }
    }
}

private func readyEngine(_ id: ModelID) async throws -> Engine {
    let store = liveStore
    try await store.download(id)
    let engine = Engine(store: store)
    try await engine.load(id)
    return engine
}

private func plain(_ text: String) -> String {
    text.lowercased().filter { $0.isLetter || $0 == " " }
}

/// Speech from the Mac's own voice, kept in memory. Each sentence is made once.
@MainActor enum Voice {
    enum Problem: Error { case noSpeech, cancelled, tookTooLong }

    private static var made: [String: [Float]] = [:]

    /// `name` is one of the Mac's voices; without it, the usual American one.
    static func say(_ text: String, voice name: String? = nil) async throws -> [Float] {
        let key = "\(name ?? ""):\(text)"
        if let samples = made[key] { return samples }
        let (buffers, feed) = AsyncThrowingStream.makeStream(of: [Float].self)
        // The voice doesn't always send an empty last buffer, so the delegate ends the wait.
        let ending = Ending(feed)
        let speaker = AVSpeechSynthesizer()
        speaker.delegate = ending
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = try voice(name)
        let limit = Task {
            try await Task.sleep(for: .seconds(30))
            feed.finish(throwing: Problem.tookTooLong)
        }
        defer { limit.cancel() }
        let converter = AudioConverter()
        speaker.write(utterance) { buffer in
            guard let buffer = buffer as? AVAudioPCMBuffer, buffer.frameLength > 0 else { return }
            do { feed.yield(try converter.resampleBuffer(buffer)) } catch { feed.finish(throwing: error) }
        }
        var samples: [Float] = []
        for try await part in buffers { samples += part }
        withExtendedLifetime((speaker, ending)) {}
        guard !samples.isEmpty else { throw Problem.noSpeech }
        made[key] = samples
        return samples
    }

    private static func voice(_ name: String?) throws -> AVSpeechSynthesisVoice? {
        guard let name else { return AVSpeechSynthesisVoice(language: "en-US") }
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en") }
        guard let voice = voices.first(where: { $0.name == name || $0.name.hasPrefix(name + " (") }) else {
            throw Problem.noSpeech
        }
        return voice
    }

    private final class Ending: NSObject, AVSpeechSynthesizerDelegate {
        let feed: AsyncThrowingStream<[Float], Error>.Continuation
        init(_ feed: AsyncThrowingStream<[Float], Error>.Continuation) { self.feed = feed }

        func speechSynthesizer(_: AVSpeechSynthesizer, didFinish _: AVSpeechUtterance) { feed.finish() }
        func speechSynthesizer(_: AVSpeechSynthesizer, didCancel _: AVSpeechUtterance) {
            feed.finish(throwing: Problem.cancelled)
        }
    }

    /// Without the silence at both ends.
    nonisolated static func trimmed(_ samples: [Float]) -> [Float] {
        guard let first = samples.firstIndex(where: { abs($0) > 0.005 }),
            let last = samples.lastIndex(where: { abs($0) > 0.005 })
        else { return [] }
        return Array(samples[first...last])
    }
}

/// Parakeet v2 and Redux, fetched, used and deleted the app's way, in a folder of their own:
/// UXIE_NEW_MODELS=<folder>, and UXIE_NEW_MODEL_IDS=v2 or v2,redux for the ones to fetch.
@Suite(.serialized, .timeLimit(.minutes(20)), .enabled(if: environment["UXIE_NEW_MODELS"] != nil))
struct NewModelLiveTests {
    static let chosen = (environment["UXIE_NEW_MODEL_IDS"] ?? "").split(separator: ",").compactMap {
        ModelID(rawValue: String($0))
    }

    @Test(arguments: chosen)
    func isDownloadedUsedAndDeleted(_ id: ModelID) async throws {
        let root = URL(filePath: environment["UXIE_NEW_MODELS"]!)
        let store = ModelStore(root: root, speeds: testSpeeds, fetch: ModelStore.fluidAudio)
        try await store.download(id)
        #expect(await store.status(id) == .ready)
        print("\(id.rawValue) files: \(try FileManager.default.contentsOfDirectory(atPath: store.folder(id).path).sorted())")
        let engine = Engine(store: store)
        try await engine.load(id)
        let sound = try await Voice.say("The quick brown fox jumps over the lazy dog")
        let text = try await engine.transcribe(sound, reuse: nil)
        #expect(plain(text) == "the quick brown fox jumps over the lazy dog")
        try await store.delete(id, inUse: .ultra)
        #expect(await store.status(id) == .absent)
        #expect(!FileManager.default.fileExists(atPath: store.folder(id).path))
    }
}
