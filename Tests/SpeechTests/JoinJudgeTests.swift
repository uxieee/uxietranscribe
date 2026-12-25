import Contracts
import FluidAudio
import Foundation
import Testing
import os

@testable import Speech

private let environment = ProcessInfo.processInfo.environment

/// Our parts and FluidAudio's own joining, both against a judge that has no join in it. Prints counts only and writes nothing.
/// The speech is made up, so its text is known. Runs when UXIE_JUDGE is set.
/// UXIE_MINUTES is the length of each recording: 1, 5 or 10. UXIE_RUN picks one run, counted from 0.
@Suite(.serialized, .timeLimit(.minutes(4)), .enabled(if: environment["UXIE_JUDGE"] != nil))
struct JoinJudgeTests {
    struct Word { let text: String, time: Double }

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
        let runs = minutes == 1 ? 6 : 3

        var total = (ours: Errors(), fluid: Errors(), oursNear: Errors(), fluidNear: Errors(), cuts: 0, words: 0)
        let only = environment["UXIE_RUN"].flatMap { Int($0) }
        for run in 0..<runs where only == nil || only == run {
            let (sound, judge) = try await madeUp(seconds: Double(minutes) * 60, seed: UInt64(100 * minutes + run))
            let fluid = try await Self.words(in: sound, with: ultra)
            var segmenter = PauseSegmenter(mode: Engine.joinMode)
            var parts = segmenter.append(sound)
            let cuts = parts.map { Double($0.upperBound) / 16_000 }
            if let last = segmenter.finish() { parts.append(last) }
            var ours: [Word] = []
            for part in parts where SpeechGate.hasAnySound(Array(sound[part])) {
                ours += try await Self.words(in: Array(sound[part]), with: ultra, from: Double(part.lowerBound) / 16_000)
            }
            let (a, b) = (errors(in: ours, judge, near: cuts), errors(in: fluid, judge, near: cuts))
            print(
                "JUDGE \(minutes) min #\(run + 1): \(sound.count / 16_000) s, words \(judge.count), cuts \(cuts.count)"
                    + " | near our cuts: ours \(a.near.text) FluidAudio \(b.near.text) | whole: ours \(a.all.text) FluidAudio \(b.all.text)")
            total.ours += a.all
            total.fluid += b.all
            total.oursNear += a.near
            total.fluidNear += b.near
            total.cuts += cuts.count
            total.words += judge.count
        }
        print(
            "JUDGE \(minutes) min TOTAL: words \(total.words), cuts \(total.cuts)"
                + " | near our cuts: ours \(total.oursNear.text) FluidAudio \(total.fluidNear.text)"
                + " | whole: ours \(total.ours.text) FluidAudio \(total.fluid.text)   [errors (lost/added/garbled)]")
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
