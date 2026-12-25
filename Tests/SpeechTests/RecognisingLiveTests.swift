import Contracts
import FluidAudio
import Foundation
import Testing

@testable import Speech

private let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
private let voicesFolder = folder.appending(path: ".build/voices/LibriSpeech")
private let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("uxietranscribe/Models")

/// One real person: what their print is made from, and the same person later, three ways.
private struct Reader {
    let enrolled: [Float]
    let later: [Float]
    var otherMicrophone: [Float] = []
    var throughACall: [Float] = []
}

/// Files of one chapter, one after another, until there are `seconds` of them.
nonisolated(nonsending) private func sound(of files: [URL], seconds: Double) async throws -> [Float] {
    var all: [Float] = []
    for file in files where Double(all.count) < seconds * 16_000 {
        let reader = try await MediaReader(url: file)
        while let piece = try await reader.next() { all += piece }
    }
    return Array(all.prefix(Int(seconds * 16_000)))
}

/// A cheaper microphone farther away: less bass, quieter, with the room in it.
private func otherMicrophone(_ sound: [Float]) -> [Float] {
    var (out, low) = (sound, Float(0))
    for i in out.indices {
        low += 0.06 * (sound[i] - low)  // about 160 Hz
        out[i] = sound[i] - low
        if i >= 480 { out[i] += 0.25 * out[i - 480] }
        out[i] *= 0.4
    }
    return out
}

/// Roughly a call: only 300 to 3400 Hz, with a little hiss.
private func call(_ sound: [Float]) -> [Float] {
    var (low, high, last) = (Float(0), Float(0), Float(0))
    var random = SystemRandomNumberGenerator()
    return sound.map { x in
        low += 0.74 * (x - low)
        high = 0.89 * (high + low - last)
        last = low
        return high + Float.random(in: -0.003...0.003, using: &random)
    }
}

/// The voice numbers of each sound, through the same call the app uses.
nonisolated(nonsending) private func voices(_ sounds: [[Float]], _ finder: SpeakerFinder) async throws -> [VoiceNumbers] {
    var result: [VoiceNumbers] = []
    try await withMediaFolder { temp in
        let url = temp.appendingPathComponent("voice.wav")
        for sound in sounds {
            try await MediaFile.write(sound, to: url)
            let span = SpeakerSpan(speaker: 1, start: 0, end: Double(sound.count) / 16_000)
            result.append(try #require(try await finder.voice(in: url, spans: [span])))
            try FileManager.default.removeItem(at: url)
        }
    }
    return result
}

private struct Known {
    let people: [Person]
    let later: [[VoiceNumbers]]  // per way of recording, per person
}

private let ways = ["same recording setup", "another microphone", "through a call"]

private func known(_ set: String, _ finder: SpeakerFinder) async throws -> Known {
    let root = voicesFolder.appending(path: set)
    let files = FileManager.default
    var readers: [Reader] = []
    for speaker in try files.contentsOfDirectory(atPath: root.path).sorted() where !speaker.hasPrefix(".") {
        let chapters = try files.contentsOfDirectory(atPath: root.appending(path: speaker).path).sorted()
            .filter { !$0.hasPrefix(".") }
            .map { chapter in
                let path = root.appending(path: speaker).appending(path: chapter)
                return try files.contentsOfDirectory(atPath: path.path).filter { $0.hasSuffix(".flac") }.sorted()
                    .map { path.appending(path: $0) }
            }
        // A later recording is another chapter, where the reader has one.
        let first = chapters[0]
        let second = chapters.count > 1 ? chapters[1] : first.reversed()
        var reader = Reader(
            enrolled: try await sound(of: first, seconds: 30), later: try await sound(of: second, seconds: 30))
        reader.otherMicrophone = otherMicrophone(reader.later)
        reader.throughACall = call(reader.later)
        readers.append(reader)
    }
    let enrolled = try await voices(readers.map(\.enrolled), finder)
    let people = enrolled.map {
        Person(
            id: UUID(), name: "p",
            prints: [VoicePrint(numbers: $0.numbers, seconds: $0.seconds, source: PrintSource(recording: UUID(), speaker: 1))])
    }
    var later: [[VoiceNumbers]] = []
    for way in [\Reader.later, \Reader.otherMicrophone, \Reader.throughACall] {
        later.append(try await voices(readers.map { $0[keyPath: way] }, finder))
    }
    return Known(people: people, later: later)
}

private struct Counts {
    var pairs = 0, wrongInPairs = 0  // one person known, a stranger speaks
    var crowds = 0, wrongInCrowds = 0  // everyone else known, a stranger speaks
    var returns = 0, named = 0, misnamed = 0  // a known person speaks, everyone known
}

private func count(_ set: Known, way: Int, near: Float, margin: Float) -> Counts {
    var counts = Counts()
    for (i, voice) in set.later[way].enumerated() {
        for (j, person) in set.people.enumerated() where i != j {
            counts.pairs += 1
            if !Speakers.recognise([1: voice], among: [person], near: near, margin: margin).isEmpty { counts.wrongInPairs += 1 }
        }
        var others = set.people
        others.remove(at: i)
        counts.crowds += 1
        if !Speakers.recognise([1: voice], among: others, near: near, margin: margin).isEmpty { counts.wrongInCrowds += 1 }
        counts.returns += 1
        if let found = Speakers.recognise([1: voice], among: set.people, near: near, margin: margin)[1] {
            if found.person == set.people[i].id { counts.named += 1 } else { counts.misnamed += 1 }
        }
    }
    return counts
}

private func spread(_ values: [Float]) -> String {
    let sorted = values.sorted()
    func at(_ share: Double) -> Float { sorted[Int(share * Double(sorted.count - 1))] }
    return String(format: "lowest %.2f, 1%% %.2f, 5%% %.2f, middle %.2f, 95%% %.2f, highest %.2f",
        sorted[0], at(0.01), at(0.05), at(0.5), at(0.95), sorted[sorted.count - 1])
}

/// Real public voices: LibriSpeech dev-clean and test-clean (openslr.org/12, CC BY 4.0), in .build/voices.
/// Only counts and distances are printed.
@Suite(.serialized, .timeLimit(.minutes(20)))
struct RecognisingLiveTests {
    init() {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
    }

    @Test(.enabled(
        if: FileManager.default.fileExists(atPath: voicesFolder.path),
        "needs LibriSpeech dev-clean and test-clean in .build/voices, delete them afterwards"))
    func strangersStayStrangers() async throws {
        let finder = SpeakerFinder(models: SpeakerModels(root: models))
        let dev = try await known("dev-clean", finder)
        let test = try await known("test-clean", finder)
        let all = Known(people: dev.people + test.people, later: zip(dev.later, test.later).map { $0 + $1 })
        #expect(all.people.count == 80)

        for (way, name) in ways.enumerated() {
            var (same, other) = ([Float](), [Float]())
            for (i, voice) in all.later[way].enumerated() {
                for (j, person) in all.people.enumerated() {
                    let d = Speakers.distance(voice.numbers, person.prints[0].numbers)
                    if i == j { same.append(d) } else { other.append(d) }
                }
            }
            print("DISTANCE \(name): same person \(spread(same))")
            print("DISTANCE \(name): stranger \(spread(other))")
        }
        // The limits the app uses: no stranger gets a name, and nearly everyone is known again.
        for way in ways.indices {
            var chosen = Counts()
            for (i, voice) in all.later[way].enumerated() {
                for (j, person) in all.people.enumerated() where i != j {
                    chosen.pairs += 1
                    if !Speakers.recognise([1: voice], among: [person]).isEmpty { chosen.wrongInPairs += 1 }
                }
                var others = all.people
                others.remove(at: i)
                chosen.crowds += 1
                if !Speakers.recognise([1: voice], among: others).isEmpty { chosen.wrongInCrowds += 1 }
                chosen.returns += 1
                if let found = Speakers.recognise([1: voice], among: all.people)[1] {
                    if found.person == all.people[i].id { chosen.named += 1 } else { chosen.misnamed += 1 }
                }
            }
            print("CHOSEN \(ways[way]): wrong names \(chosen.wrongInPairs)/\(chosen.pairs) pairs, "
                + "\(chosen.wrongInCrowds)/\(chosen.crowds) with 79 known; "
                + "recognised \(chosen.named)/\(chosen.returns), as someone else \(chosen.misnamed)")
            #expect(chosen.pairs == 6_320 && chosen.wrongInPairs == 0 && chosen.wrongInCrowds == 0)
            #expect(chosen.misnamed == 0 && chosen.named >= 72)
        }
        for (label, set) in [("dev", dev), ("test", test), ("all", all)] {
            for near: Float in [0.3, 0.35, 0.4, 0.45, 0.5, 0.55] {
                for margin: Float in [0.05, 0.1, 0.15] {
                    var line = String(format: "SWEEP %@ near %.2f margin %.2f:", label, near, margin)
                    for way in ways.indices {
                        let c = count(set, way: way, near: near, margin: margin)
                        line += " | pairs \(c.wrongInPairs)/\(c.pairs) crowds \(c.wrongInCrowds)/\(c.crowds) "
                            + "named \(c.named)/\(c.returns) wrong \(c.misnamed)"
                    }
                    print(line)
                }
            }
        }
    }
}
