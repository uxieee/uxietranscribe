import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

private let environment = ProcessInfo.processInfo.environment

/// The app's parts and much shorter ones against FluidAudio on the whole recording, on ten recordings of another dictation app. Run alone with UXIE_JOINS=<folder for the results>.
/// The recordings are only read, straight into memory. The results hold dictated text, so that folder must be ignored by git.
@Suite(.serialized, .timeLimit(.minutes(20)), .enabled(if: environment["UXIE_JOINS"] != nil))
struct JoinComparisonTests {
    struct Word: Codable { let text: String, time: Double }
    struct Result: Codable {
        var seconds = 0.0
        /// FluidAudio on the whole recording.
        var whole: [Word] = []
        /// Per setting: the words, where it cut, and how long `finish` took in milliseconds. The time leaves out
        /// waiting for a transcription that was already running.
        var words: [String: [Word]] = [:]
        var cuts: [String: [Double]] = [:]
        var stop: [String: Double] = [:]
        var sameAsLive: [String: Bool] = [:]
        var liveText: [String: String] = [:]
        /// 12 s windows every 6 s: a second opinion with no join in it.
        var windows: [[Word]] = []
    }

    @Test func compare() async throws {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("uxietranscribe/Models")
        let store = ModelStore(root: models, speeds: URL(filePath: "/dev/null"), fetch: { _, _, _ in })
        let ultra = AsrManager(models: try AsrModels.loadLocal(from: store.folder(.ultra), version: .ultra))
        _ = try await Self.words(in: TestSound.silence(seconds: 1), with: ultra)

        var results: [Result] = []
        for pieces in try OldRecordings.ten() {
            let sound = Array(try pieces.flatMap(OldRecordings.samples).prefix(600 * 16_000))
            var result = Result(seconds: Double(sound.count) / 16_000)
            result.whole = try await Self.words(in: sound, with: ultra)
            for (name, plan) in [("pauses", PauseSegmenter(mode: .pauses)), ("short", PauseSegmenter(earliest: 6, decision: 14))] {
                var segmenter = plan
                var parts = segmenter.append(sound)
                result.cuts[name] = parts.map { Double($0.upperBound) / 16_000 }
                if let last = segmenter.finish() { parts.append(last) }
                var all: [Word] = []
                for part in parts where SpeechGate.hasAnySound(Array(sound[part])) {
                    all += try await Self.words(in: Array(sound[part]), with: ultra, from: Double(part.lowerBound) / 16_000)
                }
                result.words[name] = all
                guard name == "pauses" else { continue }
                let live = try await dictate(sound, with: ultra, segmenter: plan)
                result.stop[name] = live.stop
                result.liveText[name] = live.text
                result.sameAsLive[name] = live.text.split(separator: " ").joined() == all.map(\.text).joined()
            }
            for start in stride(from: 0.0, to: max(result.seconds - 6, 1), by: 6) {
                let part = Int(start * 16_000)..<min(Int((start + 12) * 16_000), sound.count)
                result.windows.append(try await Self.words(in: Array(sound[part]), with: ultra, from: start))
            }
            results.append(result)
            print("JOINS \(results.count): \(Int(result.seconds)) s, words \(result.whole.count)")
        }
        let folder = URL(filePath: environment["UXIE_JOINS"]!)
        try JSONEncoder().encode(results).write(to: folder.appendingPathComponent("joins.json"))
    }

    static func words(in sound: [Float], with model: AsrManager, from start: Double = 0) async throws -> [Word] {
        var state = TdtDecoderState.make()
        let result = try await model.transcribe(Engine.padded(sound), decoderState: &state, language: .english)
        var words: [Word] = []
        for token in result.tokenTimings ?? [] {
            let piece = token.token.replacingOccurrences(of: "▁", with: " ")
            if piece.hasPrefix(" ") || words.isEmpty {
                words.append(Word(text: piece.trimmingCharacters(in: .whitespaces), time: start + token.startTime))
            } else {
                words[words.count - 1] = Word(text: words.last!.text + piece, time: words.last!.time)
            }
        }
        return words.filter { !$0.text.isEmpty }
    }

    /// As in the app: sound arrives bit by bit, and the model has time to keep up.
    private func dictate(_ sound: [Float], with model: AsrManager, segmenter: PauseSegmenter) async throws -> (text: String, stop: Double) {
        let busy = OSAllocatedUnfairLock(initialState: 0)
        let session = LiveSession(
            transcribe: { samples, memory in
                busy.withLock { $0 += 1 }
                defer { busy.withLock { $0 -= 1 } }
                var state = TdtDecoderState.make()
                return try await model.transcribe(
                    Engine.padded(samples), decoderState: &state, language: .english, reuse: memory
                ).text
            }, segmenter: segmenter)
        for start in stride(from: 0, to: sound.count, by: 8_000) {
            await session.append(Array(sound[start..<min(start + 8_000, sound.count)]))
            // Long enough for the session's own tasks to reach the model.
            try await Task.sleep(for: .microseconds(200))
            while busy.withLock({ $0 }) > 0 { try await Task.sleep(for: .milliseconds(1)) }
        }
        let start = ContinuousClock.now
        let outcome = await session.finish()
        let stop = (ContinuousClock.now - start) / .milliseconds(1)
        guard case .text(let spoken) = outcome else { return ("", stop) }
        return (spoken.text, stop)
    }
}

/// Our parts and FluidAudio's own joining, both against a judge that has no join in it. Prints counts only and writes nothing.
/// UXIE_JUDGE is "known" (made-up speech whose text is known) or "windows" (SpeakType's saved dictations, judged by 12 s windows).
/// UXIE_MINUTES is 1, 5 or 10, and 3 for twelve more of 3 to 4 minutes. UXIE_RUN picks one run, counted from 0.
@Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: environment["UXIE_JUDGE"] != nil))
struct JoinJudgeTests {
    typealias Word = JoinComparisonTests.Word

    struct Errors {
        var lost = 0, added = 0, garbled = 0
        var text: String { "\(lost + added + garbled) (\(lost)/\(added)/\(garbled))" }
        static func += (a: inout Errors, b: Errors) {
            a.lost += b.lost
            a.added += b.added
            a.garbled += b.garbled
        }
    }

    @Test func countErrors() async throws {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("uxietranscribe/Models")
        let store = ModelStore(root: models, speeds: URL(filePath: "/dev/null"), fetch: { _, _, _ in })
        let ultra = AsrManager(models: try AsrModels.loadLocal(from: store.folder(.ultra), version: .ultra))
        let minutes = Int(environment["UXIE_MINUTES"]!)!
        let isKnown = environment["UXIE_JUDGE"] == "known"
        let runs = isKnown ? (minutes == 1 ? 6 : 3) : try OldRecordings.closest(to: Self.old[minutes]!).count

        var total = (ours: Errors(), fluid: Errors(), oursNear: Errors(), fluidNear: Errors(), cuts: 0, words: 0)
        let only = environment["UXIE_RUN"].flatMap { Int($0) }
        for run in 0..<runs where only == nil || only == run {
            let sound: [Float]
            let judge: [Word]
            if isKnown {
                (sound, judge) = try await madeUp(seconds: Double(minutes) * 60, seed: UInt64(100 * minutes + run))
            } else {
                sound = Array(try OldRecordings.closest(to: Self.old[minutes]!)[run].flatMap(OldRecordings.samples).prefix(600 * 16_000))
                judge = try await windows(sound, with: ultra)
            }
            let fluid = try await JoinComparisonTests.words(in: sound, with: ultra)
            var segmenter = PauseSegmenter(mode: Engine.joinMode)
            var parts = segmenter.append(sound)
            let cuts = parts.map { Double($0.upperBound) / 16_000 }
            if let last = segmenter.finish() { parts.append(last) }
            var ours: [Word] = []
            for part in parts where SpeechGate.hasAnySound(Array(sound[part])) {
                ours += try await JoinComparisonTests.words(in: Array(sound[part]), with: ultra, from: Double(part.lowerBound) / 16_000)
            }
            let (a, b) = (errors(in: ours, judge, near: cuts), errors(in: fluid, judge, near: cuts))
            print(
                "JUDGE \(isKnown ? "known" : "windows") \(minutes) min #\(run + 1): \(sound.count / 16_000) s, words \(judge.count), cuts \(cuts.count)"
                    + " | near our cuts: ours \(a.near.text) FluidAudio \(b.near.text) | whole: ours \(a.all.text) FluidAudio \(b.all.text)")
            total.ours += a.all
            total.fluid += b.all
            total.oursNear += a.near
            total.fluidNear += b.near
            total.cuts += cuts.count
            total.words += judge.count
        }
        print(
            "JUDGE \(isKnown ? "known" : "windows") \(minutes) min TOTAL: words \(total.words), cuts \(total.cuts)"
                + " | near our cuts: ours \(total.oursNear.text) FluidAudio \(total.fluidNear.text)"
                + " | whole: ours \(total.ours.text) FluidAudio \(total.fluid.text)   [errors (lost/added/garbled)]")
    }

    private static let old: [Int: [Double]] = [
        1: [60, 65, 70, 75], 3: Array(stride(from: 180.0, through: 235, by: 5)), 5: [270, 300, 330, 360], 10: [900],
    ]

    // MARK: Judges

    /// The middle 6 s of 12 s windows, one after the other.
    private func windows(_ sound: [Float], with model: AsrManager) async throws -> [Word] {
        let seconds = Double(sound.count) / 16_000
        var words: [Word] = []
        for middle in stride(from: 3.0, to: seconds + 3, by: 6) {
            let from = max(0, middle - 6)
            let part = Int(from * 16_000)..<min(Int((middle + 6) * 16_000), sound.count)
            guard part.count > 1_600 else { continue }
            words += try await JoinComparisonTests.words(in: Array(sound[part]), with: model, from: from)
                .filter { $0.time >= middle - 3 && $0.time < middle + 3 }
        }
        return words
    }

    /// Sentences in the Mac's own voice with pauses of 0.1 to 1.2 s between them and a little room noise.
    private func madeUp(seconds: Double, seed: UInt64) async throws -> ([Float], [Word]) {
        var dice = Dice(seed: seed)
        let who = ["the teacher", "my neighbor", "our manager", "a young doctor", "the old farmer", "her brother", "the driver", "a friend of mine"]
        let did = ["opened", "carried", "repaired", "forgot about", "described", "painted", "looked for", "borrowed"]
        let what = ["the wooden table", "a small blue boat", "the letter from the bank", "an empty bottle", "the garden gate", "a box of apples", "the broken window", "a very long report"]
        let when = ["before breakfast", "in the middle of the night", "while it was raining", "after the meeting", "without telling anyone", "on the way to the station", "because nobody else wanted to", "and then went home"]
        var sound = [Float](repeating: 0, count: 8_000)
        var words: [Word] = []
        while Double(sound.count) / 16_000 < seconds {
            let sentence = [who, did, what, when].map { $0.randomElement(using: &dice)! }.joined(separator: " ")
            let voice = Voice.trimmed(try await Voice.say(sentence))
            let spoken = sentence.split(separator: " ")
            let start = Double(sound.count) / 16_000
            let step = Double(voice.count) / 16_000 / Double(spoken.count)
            words += spoken.enumerated().map { Word(text: String($1), time: start + Double($0) * step) }
            sound += voice + [Float](repeating: 0, count: Int(Double.random(in: 0.1...1.2, using: &dice) * 16_000))
        }
        return (zip(sound, TestSound.noise(seconds: Double(sound.count) / 16_000, level: -58)).map(+), words)
    }

    // MARK: Counting

    /// The fewest changes that turn the judge's words into these.
    private func errors(in heard: [Word], _ judge: [Word], near cuts: [Double]) -> (all: Errors, near: Errors) {
        func plain(_ words: [Word]) -> [Word] {
            words.map { Word(text: $0.text.lowercased().filter { $0.isLetter || $0.isNumber }, time: $0.time) }.filter { !$0.text.isEmpty }
        }
        let (a, b) = (plain(judge), plain(heard))
        var cost = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count {
            for j in 0...b.count {
                if i == 0 || j == 0 { cost[i][j] = i + j } else {
                    cost[i][j] = min(cost[i - 1][j - 1] + (a[i - 1].text == b[j - 1].text ? 0 : 1), cost[i - 1][j] + 1, cost[i][j - 1] + 1)
                }
            }
        }
        var (all, near) = (Errors(), Errors())
        var (i, j) = (a.count, b.count)
        func count(_ time: Double, _ kind: WritableKeyPath<Errors, Int>) {
            all[keyPath: kind] += 1
            if cuts.contains(where: { abs($0 - time) <= 2.5 }) { near[keyPath: kind] += 1 }
        }
        while i > 0 || j > 0 {
            if i > 0, j > 0, cost[i][j] == cost[i - 1][j - 1] + (a[i - 1].text == b[j - 1].text ? 0 : 1) {
                if a[i - 1].text != b[j - 1].text { count(b[j - 1].time, \.garbled) }
                (i, j) = (i - 1, j - 1)
            } else if i > 0, cost[i][j] == cost[i - 1][j] + 1 {
                count(a[i - 1].time, \.lost)
                i -= 1
            } else {
                count(b[j - 1].time, \.added)
                j -= 1
            }
        }
        return (all, near)
    }
}

/// SpeakType, another dictation app, wrote each dictation as pieces of 4 s that follow each other exactly. The name of a piece is when it began.
private enum OldRecordings {
    static let lengths: [Double] = [65, 75, 90, 120, 150, 180, 210, 270, 330, 900]

    /// The dictations closest to the lengths above.
    static func ten() throws -> [[URL]] { try closest(to: lengths) }

    static func closest(to lengths: [Double]) throws -> [[URL]] {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakType/Chunks")
        let pieces = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .compactMap { url -> (began: Double, seconds: Double, url: URL)? in
                let name = url.deletingPathExtension().lastPathComponent
                guard url.pathExtension == "wav", let began = Double(name.dropFirst("chunk-".count)) else { return nil }
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                return (began, Double(max(0, size - 4_096)) / 32_000, url)
            }
            .sorted { $0.began < $1.began }
        var dictations: [(seconds: Double, end: Double, last: Double, urls: [URL])] = []
        for piece in pieces {
            if let last = dictations.last, last.last >= 3.9, abs(piece.began - last.end) < 0.35 {
                dictations[dictations.count - 1] = (
                    last.seconds + piece.seconds, piece.began + piece.seconds, piece.seconds, last.urls + [piece.url]
                )
            } else {
                dictations.append((piece.seconds, piece.began + piece.seconds, piece.seconds, [piece.url]))
            }
        }
        return lengths.map { length in
            let best = dictations.indices.min { abs(dictations[$0].seconds - length) < abs(dictations[$1].seconds - length) }!
            return dictations.remove(at: best).urls
        }
    }

    /// 16-bit, 16 kHz, mono.
    static func samples(_ url: URL) throws -> [Float] {
        let file = try Data(contentsOf: url)
        guard let mark = file.range(of: Data("data".utf8)) else { return [] }
        return file[(mark.upperBound + 4)...].withUnsafeBytes { bytes in
            (0..<bytes.count / 2).map { Float(bytes.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self)) / 32_768 }
        }
    }
}
