import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

private let environment = ProcessInfo.processInfo.environment
private let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("uxietranscribe/Models")

/// Real models on long files. UXIE_LONG is "words", "hour" or "dictations". Run one at a time, in release.
@Suite(.serialized, .timeLimit(.minutes(20)), .enabled(if: environment["UXIE_LONG"] != nil))
struct LongLiveTests {
    init() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
    }

    /// Word times must come from the model, not from spreading the words evenly.
    @Test(.enabled(if: environment["UXIE_LONG"] == "words"), arguments: ModelID.allCases)
    func everyModelGivesWordTimes(_ id: ModelID) async throws {
        let engine = try await loaded(id)
        let fox = try await Voice.say("The quick brown fox jumps over the lazy dog")
        // Longer than one window, so the times of merged windows are checked too.
        let sound = fox + TestSound.silence(seconds: 20) + fox
        let words = try await engine.transcribeTimed(sound, reuse: nil)
        let seconds = Double(sound.count) / 16_000
        #expect(words.map { $0.text.lowercased().filter(\.isLetter) }.joined(separator: " ")
            == "the quick brown fox jumps over the lazy dog the quick brown fox jumps over the lazy dog")
        #expect(words.allSatisfy { $0.start >= 0 && $0.end >= $0.start && $0.end <= seconds })
        #expect(zip(words, words.dropFirst()).allSatisfy { $0.start <= $1.start })
        let again = Double(fox.count) / 16_000 + 20
        if words.count == 18 {
            #expect(words[0].start < 1 && words[9].start > again - 0.5 && words[9].start < again + 1)
        }
        let lengths = Set(words.map { Int(($0.end - $0.start) * 100) })
        #expect(lengths.count > 3, "evenly spread words mean the model gave no times")
        print("WORDS \(id.rawValue): \(words.count) words, second sentence starts at \(words.count > 9 ? words[9].start : -1) s, expected about \(again) s")
    }

    @Test(.enabled(if: environment["UXIE_LONG"] == "hour"))
    func anHourOfSpeech() async throws {
        let engine = try await loaded(.ultra)
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("hour.wav")
            try await MediaFile.write(try await speech(seconds: 3_600), to: url)
            let before = footprint()
            let peak = OSAllocatedUnfairLock(initialState: before)
            let watch = Task {
                while !Task.isCancelled {
                    let now = footprint()
                    peak.withLock { $0 = max($0, now) }
                    try await Task.sleep(for: .milliseconds(200))
                }
            }
            let start = ContinuousClock.now
            let result = try await LongTranscriber(engine: engine).transcribe(url) { _ in }
            let took = (ContinuousClock.now - start) / .seconds(1)
            watch.cancel()
            let grew = peak.withLock { $0 } - before
            print(String(format: "HOUR audio %.0f s, took %.1f s, words %d, gap %@, memory +%.0f MB, load %.0f",
                result.seconds, took, result.words.count, "\(result.hasGap)", grew, load()))
            #expect(!result.hasGap && result.words.count > 5_000)
            #expect(grew <= 300)
            #expect(took <= 120)
        }
    }

    /// A dictation that stops the file work at its very start, the worst moment, against one while nothing runs.
    @Test(.enabled(if: environment["UXIE_LONG"] == "dictations"))
    func dictationsHardlyWaitForAFile() async throws {
        let engine = try await loaded(.ultra)
        let talk = try await speech(seconds: 20)
        let dictations = [("4 s", Array(talk.prefix(4 * 16_000))), ("13 s", Array(talk.prefix(13 * 16_000)))]
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("long.wav")
            try await MediaFile.write(try await speech(seconds: 1_800), to: url)
            let transcriber = LongTranscriber(engine: engine)
            await transcriber.setDictating(true)
            let done = OSAllocatedUnfairLock(initialState: 0)
            let work = Task {
                while true {
                    _ = try await transcriber.transcribe(url) { _ in }
                    done.withLock { $0 += 1 }
                }
            }
            var times: [String: [Double]] = [:]
            var (tries, inTheWay) = (0, 0)
            var random = SystemRandomNumberGenerator()
            for turn in 0..<42 {
                for (name, sound) in dictations {
                    // Alternating, and in a different order each time, so a busy moment hits both.
                    for withWork in turn % 2 == 0 ? [false, true] : [true, false] {
                        await transcriber.setDictating(!withWork)
                        try await Task.sleep(for: .milliseconds(Int.random(in: 400...900, using: &random)))
                        let isWorking = await transcriber.isWorking
                        if withWork { (tries, inTheWay) = (tries + 1, inTheWay + (isWorking ? 1 : 0)) }
                        await transcriber.setDictating(true)
                        let start = ContinuousClock.now
                        _ = try await engine.transcribe(sound, reuse: nil)
                        let took = (ContinuousClock.now - start) / .milliseconds(1)
                        if turn >= 2 { times["\(name) \(withWork ? "with" : "without")", default: []].append(took) }
                    }
                }
            }
            work.cancel()
            _ = await work.result
            print("DICTATION file work was running at \(inTheWay) of \(tries) starts, whole file done \(done.withLock { $0 }) times")
            // Otherwise "with" measured nothing. At the other starts it was reading the next part.
            #expect(inTheWay >= tries * 3 / 4)
            for (name, _) in dictations {
                let without = times["\(name) without"]!.sorted(), with = times["\(name) with"]!.sorted()
                // 40 of each: the middle is between the 20th and 21st, the slowest 5% starts above the 38th.
                let middle = (with[19] + with[20] - without[19] - without[20]) / 2
                let slow = with[37] - without[37]
                print(String(format: "DICTATION %@ tries %d: without middle %.0f ms slowest5%% %.0f ms | with %.0f / %.0f ms | extra %.0f / %.0f ms | load %.0f",
                    name, with.count, (without[19] + without[20]) / 2, without[37], (with[19] + with[20]) / 2, with[37],
                    middle, slow, load()))
                #expect(middle <= 50 && slow <= 150)
            }
        }
    }

    /// Real public recordings one after another: the times kept for a long file are those of its words.
    /// UXIE_CLIPS is a folder of wav recordings whose names start with a digit.
    @Test(.enabled(if: environment["UXIE_LONG"] == "times"))
    func theKeptTimesOfALongFileAreRight() async throws {
        let engine = try await loaded(.ultra)
        let folder = URL(filePath: environment["UXIE_CLIPS"]!)
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.first?.isNumber == true && $0.hasSuffix(".wav") }.sorted()
        var clips: [(sound: [Float], words: [TimedWord])] = []
        for name in names {
            let reader = try await MediaReader(url: folder.appendingPathComponent(name))
            var sound: [Float] = []
            while let part = try await reader.next() { sound += part }
            clips.append((sound, try await engine.transcribeTimed(sound, reuse: nil)))
        }
        // Ten minutes, mostly without a pause long enough to end a paragraph.
        var sound: [Float] = []
        var expected: [TimedWord] = []
        var turn = 0
        while sound.count < 600 * 16_000 {
            let clip = clips[turn % clips.count], offset = Double(sound.count) / 16_000
            expected += clip.words.map { TimedWord(text: $0.text, start: $0.start + offset, end: $0.end + offset) }
            sound += clip.sound + TestSound.silence(seconds: turn % 5 == 4 ? 3 : 0.5)
            turn += 1
        }
        func plain(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        /// How far a time is from the nearest place that word really is.
        func error(_ word: String, at time: Double) -> Double {
            expected.filter { plain($0.text) == plain(word) }.map { abs($0.start - time) }.min() ?? .infinity
        }
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("long.wav")
            try await MediaFile.write(sound, to: url)
            let result = try await LongTranscriber(engine: engine).transcribe(url) { _ in }
            let paragraphs = Transcript.timedParagraphs(result.words)
            let lines = paragraphs.flatMap { Transcript.lines($0) }
            let errors = lines.map { error(String($0.text.prefix { $0 != " " }), at: $0.start) }
            let right = result.words.count { error($0.text, at: $0.start) <= 1 }
            var gaps: [Double] = []
            for part in paragraphs {
                let starts = Transcript.lines(part).map(\.start)
                gaps += zip(starts, starts.dropFirst()).map { $1 - $0 }
            }
            print(String(
                format: "TIMES %d clips, audio %.0f s, words %d (of %d), paragraphs %d, timed lines %d, "
                    + "a line's time off by at most %.2f s, words within 1 s %d, between two times in a paragraph %.0f to %.0f s",
                clips.count, result.seconds, result.words.count, expected.count, paragraphs.count, lines.count,
                errors.max() ?? -1, right, gaps.min() ?? 0, gaps.max() ?? 0))
            #expect(lines.count > paragraphs.count)
            #expect(errors.allSatisfy { $0 <= 1 })
        }
    }

    private func loaded(_ id: ModelID) async throws -> Engine {
        let engine = Engine(store: ModelStore(root: models, speeds: URL(filePath: "/dev/null"), fetch: { _, _, _ in }))
        try await engine.load(id)
        return engine
    }

    /// The Mac's own voice reading made-up sentences in a changing order, with short pauses.
    private func speech(seconds: Double) async throws -> [Float] {
        var sentences: [[Float]] = []
        for text in [
            "Good morning everyone, today I would like to talk about the garden behind the old library.",
            "The roses need more water in the summer, and the benches should be painted before the end of the month.",
            "If anybody has a spare ladder, please bring it on Saturday, because the apple trees are taller than we expected.",
            "Our neighbor found a small blue boat near the river and nobody knows who left it there.",
            "After the meeting we walked to the station while it was raining and talked about the broken window.",
            "The old farmer keeps a very long report about every box of apples that leaves the garden gate.",
            "Please remember that the letter from the bank has to be answered before breakfast on Tuesday.",
        ] { sentences.append(try await Voice.say(text)) }
        var sound: [Float] = []
        var turn = 0
        let pause = TestSound.silence(seconds: 0.7)
        sound.reserveCapacity(Int(seconds * 16_000))
        while sound.count < Int(seconds * 16_000) {
            sound += sentences[(turn * 3 + turn / 7) % sentences.count]
            sound += pause
            turn += 1
        }
        return Array(sound.prefix(Int(seconds * 16_000)))
    }
}

/// The memory macOS counts against this process, in MB.
private func footprint() -> Double {
    var vm = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    _ = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return Double(vm.phys_footprint) / 1_048_576
}

private func load() -> Double {
    var loads = [0.0, 0, 0]
    getloadavg(&loads, 3)
    return loads[0]
}
