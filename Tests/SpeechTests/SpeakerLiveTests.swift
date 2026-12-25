import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

private let environment = ProcessInfo.processInfo.environment
private let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("uxietranscribe/Models")

private let onDisk = FileManager.default.fileExists(
    atPath: models.appendingPathComponent("speaker-diarization/.fluidaudio-revision").path)

private let sentences = [
    "Good morning everyone, today I would like to talk about the garden behind the old library.",
    "The roses need more water in the summer, and the benches should be painted before the end of the month.",
    "If anybody has a spare ladder, please bring it on Saturday, because the apple trees are taller than we expected.",
    "Our neighbor found a small blue boat near the river and nobody knows who left it there.",
    "After the meeting we walked to the station while it was raining and talked about the broken window.",
    "The old farmer keeps a very long report about every box of apples that leaves the garden gate.",
    "Please remember that the letter from the bank has to be answered before breakfast on Tuesday.",
    "I would rather take the slow train, since the fast one never stops at the little village.",
]

/// The five voices the model keeps furthest apart. It can't separate some others: Karen from Samantha or Moira.
private let cast = ["Samantha", "Daniel", "Rishi", "Tessa", "Fred"]

/// Who really spoke when.
struct Conversation {
    var sound: [Float] = []
    var turns: [(voice: Int, start: Double, end: Double)] = []

    /// People take turns, one or two sentences each, with half a second between.
    static func made(voices: [String], seconds: Double) async throws -> Conversation {
        var talk = Conversation()
        var turn = 0
        while talk.sound.count < Int(seconds * 16_000) {
            let voice = (turn * 2 + turn / voices.count) % voices.count
            let start = Double(talk.sound.count) / 16_000
            for i in 0..<(turn % 3 == 0 ? 2 : 1) {
                let clip = try await Voice.say(sentences[(turn * 3 + i) % sentences.count], voice: voices[voice])
                // Without the silence a voice puts around its sentences, so the times are those of the speech.
                let from = clip.firstIndex { abs($0) > 0.01 } ?? 0
                let to = (clip.lastIndex { abs($0) > 0.01 } ?? clip.count - 1) + 1
                talk.sound += clip[from..<to]
            }
            talk.turns.append((voice, start, Double(talk.sound.count) / 16_000))
            talk.sound += TestSound.silence(seconds: 0.5)
            turn += 1
        }
        return talk
    }

    /// The share of the speaking time that went to the right speaker, matching each found one to one voice.
    func share(rightIn found: [SpeakerSpan]) -> Double {
        var overlap: [Int: [Int: Double]] = [:]  // found speaker, voice, ticks
        var total = 0.0
        for turn in turns {
            for tick in Int(turn.start * 10)..<Int(turn.end * 10) {
                total += 1
                let t = Double(tick) / 10 + 0.05
                for span in found where span.start <= t && t < span.end {
                    overlap[span.speaker, default: [:]][turn.voice, default: 0] += 1
                }
            }
        }
        var taken: Set<Int> = []
        var right = 0.0
        for (_, voices) in overlap.sorted(by: { ($0.value.values.max() ?? 0) > ($1.value.values.max() ?? 0) }) {
            guard let best = voices.filter({ !taken.contains($0.key) }).max(by: { $0.value < $1.value }) else { continue }
            taken.insert(best.key)
            right += best.value
        }
        return right / total
    }
}

nonisolated(nonsending) private func found(in sound: [Float]) async throws -> FoundSpeakers {
    var result = FoundSpeakers(spans: [])
    try await withMediaFolder { folder in
        let url = folder.appendingPathComponent("talk.wav")
        try await MediaFile.write(sound, to: url)
        result = try await SpeakerFinder(models: SpeakerModels(root: models)).find(in: url) { _ in }
    }
    return result
}

/// The real speaker model, from the app's own Models folder. UXIE_SPEAKERS is "download", "accuracy", "hour" or
/// "dictations". Measure speed in release builds.
@Suite(.serialized, .timeLimit(.minutes(10)))
struct SpeakerLiveTests {
    init() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
    }

    @Test(.enabled(if: environment["UXIE_SPEAKERS"] == "download"))
    func theApprovedModelIsDownloaded() async throws {
        let speakers = SpeakerModels(root: models)
        try await speakers.download()
        #expect(await speakers.status() == .ready)
        let top = try FileManager.default.contentsOfDirectory(atPath: speakers.folder.path).sorted()
        print("FILES \(top)")
        #expect(top.filter { !$0.hasPrefix(".") }.sorted() == SpeakerModels.items.sorted())
    }

    @Test(.enabled(if: onDisk))
    func oneVoiceIsOneSpeaker() async throws {
        let talk = try await Conversation.made(voices: ["Samantha"], seconds: 60)
        let result = try await found(in: talk.sound)
        #expect(Set(result.spans.map(\.speaker)) == [1])
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("talk.wav")
            try await MediaFile.write(talk.sound, to: url)
            let voice = try await SpeakerFinder(models: SpeakerModels(root: models)).voice(in: url, spans: result.spans)
            #expect(voice?.numbers.count == 256)
        }
    }

    @Test(.enabled(if: onDisk))
    func silenceIsNobody() async throws {
        // Faint noise, so the model itself has to say that nobody talks.
        var random = SystemRandomNumberGenerator()
        let hiss = (0..<30 * 16_000).map { _ in Float.random(in: -0.001...0.001, using: &random) }
        #expect(try await found(in: hiss) == FoundSpeakers(spans: []))
        #expect(try await found(in: TestSound.silence(seconds: 30)) == FoundSpeakers(spans: []))
    }

    @Test(.enabled(if: environment["UXIE_SPEAKERS"] == "accuracy"), arguments: [1, 2, 3, 5])
    func conversationsAreToldApart(_ people: Int) async throws {
        let talk = try await Conversation.made(voices: Array(cast.prefix(people)), seconds: 40 + Double(people) * 40)
        let result = try await found(in: talk.sound)
        let speakers = Set(result.spans.map(\.speaker)).count
        let right = talk.share(rightIn: result.spans)
        print(String(format: "VOICES %d: %d speakers, %.1f%% of the time right, %.0f s of sound",
            people, speakers, right * 100, Double(talk.sound.count) / 16_000))
        #expect(speakers == people)
        #expect(right >= 0.9)
    }

    /// The model's limit, kept in sight: these five are heard as four, because Karen and Moira sound alike to it.
    /// FluidAudio's own whole-recording method hears the same four.
    @Test(.enabled(if: environment["UXIE_SPEAKERS"] == "accuracy"))
    func twoAlikeVoicesAreHeardAsOne() async throws {
        let talk = try await Conversation.made(voices: ["Samantha", "Daniel", "Karen", "Moira", "Rishi"], seconds: 240)
        let result = try await found(in: talk.sound)
        let speakers = Set(result.spans.map(\.speaker)).count
        print(String(format: "ALIKE VOICES 5: %d speakers, %.1f%% of the time right",
            speakers, talk.share(rightIn: result.spans) * 100))
        withKnownIssue("Karen and Moira are put together") { #expect(speakers == 5) }
    }

    @Test(.enabled(if: environment["UXIE_SPEAKERS"] == "hour"))
    func anHourOfTalk() async throws {
        let talk = try await Conversation.made(voices: Array(cast.prefix(3)), seconds: 3_600)
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("hour.wav")
            try await MediaFile.write(talk.sound, to: url)
            let finder = SpeakerFinder(models: SpeakerModels(root: models))
            let before = load()
            let start = ContinuousClock.now
            let result = try await finder.find(in: url) { _ in }
            let took = (ContinuousClock.now - start) / .seconds(1)
            let right = talk.share(rightIn: result.spans)
            print(String(format: "HOUR audio %.0f s, took %.1f s, %d speakers, %.1f%% right, load %.0f to %.0f",
                Double(talk.sound.count) / 16_000, took, Set(result.spans.map(\.speaker)).count, right * 100,
                before, load()))
            // The limit is for a calm Mac: on a busy one the number and its load are what counts.
            if before < Double(ProcessInfo.processInfo.activeProcessorCount) / 2 { #expect(took <= 60) }
        }
    }

    /// A dictation that stops the speaker work at its very start, against one while nothing runs.
    @Test(.enabled(if: environment["UXIE_SPEAKERS"] == "dictations"))
    func dictationsHardlyWaitForSpeakers() async throws {
        let engine = Engine(store: ModelStore(root: models, speeds: URL(filePath: "/dev/null"), fetch: { _, _, _ in }))
        try await engine.load(.ultra)
        let talk = try await Conversation.made(voices: Array(cast.prefix(2)), seconds: 600)
        let dictations = [("4 s", Array(talk.sound.prefix(4 * 16_000))), ("13 s", Array(talk.sound.prefix(13 * 16_000)))]
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("long.wav")
            try await MediaFile.write(talk.sound, to: url)
            let finder = SpeakerFinder(models: SpeakerModels(root: models))
            await finder.setDictating(true)
            let heard = OSAllocatedUnfairLock(initialState: 0.0)  // how far the current pass has got
            let work = Task {
                while true {
                    heard.withLock { $0 = 0 }
                    _ = try await finder.find(in: url) { p in heard.withLock { $0 = p } }
                }
            }
            var times: [String: [Double]] = [:]
            var (tries, inTheWay) = (0, 0)
            var random = SystemRandomNumberGenerator()
            for turn in 0..<32 {
                for (name, sound) in dictations {
                    // Alternating, and in a different order each time, so a busy moment hits both.
                    for withWork in turn % 2 == 0 ? [false, true] : [true, false] {
                        await finder.setDictating(!withWork)
                        try await Task.sleep(for: .milliseconds(Int.random(in: 400...900, using: &random)))
                        let isWorking = await finder.isWorking
                        let reached = heard.withLock { $0 }
                        if withWork { (tries, inTheWay) = (tries + 1, inTheWay + (isWorking ? 1 : 0)) }
                        await finder.setDictating(true)
                        let start = ContinuousClock.now
                        _ = try await engine.transcribe(sound, reuse: nil)
                        let took = (ContinuousClock.now - start) / .milliseconds(1)
                        if turn >= 2 { times["\(name) \(withWork ? "with" : "without")", default: []].append(took) }
                        // Which step the slow ones met.
                        if took > (name == "4 s" ? 300 : 700) {
                            print(String(format: "SLOW %@ %@ %.0f ms, window in the way %@, progress %.2f, load %.0f",
                                name, withWork ? "with" : "without", took, "\(withWork && isWorking)", reached, load()))
                        }
                    }
                }
            }
            work.cancel()
            _ = await work.result
            print("DICTATION speaker work was running at \(inTheWay) of \(tries) starts")
            // Otherwise "with" measured nothing. At the other starts it was reading or grouping.
            #expect(inTheWay >= tries / 2)
            for (name, _) in dictations {
                let without = times["\(name) without"]!.sorted(), with = times["\(name) with"]!.sorted()
                // 30 of each: the middle is between the 15th and 16th, the slowest 5% starts above the 29th.
                let middle = (with[14] + with[15] - without[14] - without[15]) / 2
                let slow = with[28] - without[28]
                print(String(format: "DICTATION %@ tries %d: without middle %.0f ms slowest5%% %.0f ms | with %.0f / %.0f ms | extra %.0f / %.0f ms | load %.0f",
                    name, with.count, (without[14] + without[15]) / 2, without[28], (with[14] + with[15]) / 2, with[28],
                    middle, slow, load()))
                #expect(middle <= 50 && slow <= 150)
            }
        }
    }
}

private func load() -> Double {
    var loads = [0.0, 0, 0]
    getloadavg(&loads, 3)
    return loads[0]
}
