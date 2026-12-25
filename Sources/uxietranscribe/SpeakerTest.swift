import AppKit
import AVFoundation
import Contracts
import Coordinator
import Platform
import Screens

/// `--self-test speakers --data <folder> [--step whole|hour]`: the whole app with speakers switched on, which only
/// this check does. Three made-up voices for the others in a meeting; `<folder>/Models` holds its own copies of the
/// models. No key is pressed, nothing is pasted and no window of anyone's is touched. Prints counts, times, made-up
/// names and yes or NO.
@MainActor final class SpeakerTest {
    private static let cast = ["Samantha", "Daniel", "Rishi"]
    private static let sentences = [
        [
            "The harbour walk starts at nine so bring a warm coat with you",
            "Remember to water the green plants before the long weekend begins",
            "Our neighbour painted the garden fence a very bright shade of yellow",
            "The bakery on the corner sells fresh rye bread every Saturday morning",
            "Please send me the drawings of the new staircase before Friday",
            "I counted seventeen swans resting on the frozen pond yesterday",
        ],
        [
            "Seven sailors sing by the old lighthouse whenever the tide is high",
            "A short note about the blue bicycle was left beside the door",
            "The museum closes early on Mondays because the floors are polished",
            "My grandfather kept his fishing hooks in a small tin box",
            "We should order more paper for the printer on the second floor",
            "The orchestra tuned their violins while the audience found their seats",
        ],
        [
            "Fresh snow covered the mountain road and the buses stopped running",
            "She planted three apple trees behind the school last spring",
            "The recipe asks for two spoons of honey and a pinch of salt",
            "An engineer checked the bridge and found nothing that worried him",
            "Children were flying paper kites across the wide empty beach",
            "The library opens a quiet reading room for students after dinner",
        ],
    ]
    private static let dictated = "Pineapples ripen slowly on the kitchen windowsill"
    private static let rate = 16_000

    private let data: URL
    private let fed = FedMeeting()
    private let dictation = FedRecorder()
    private let parts: AppParts
    private var failures = 0
    /// Each voice's sentences, at 16 kHz.
    private var voices: [[[Float]]] = []
    private var secret: [Float] = []

    private init(_ data: URL) {
        self.data = data
        parts = AppParts(
            places: .other(data, models: data.appending(path: "Models")), recorder: dictation,
            prepareMicrophone: { _ in }, sendPaste: {},
            pasteboard: NSPasteboard(name: .init("uxietranscribe-speaker-test")), meetingRecorder: fed.recorder,
            tellsSpeakersApart: true)
    }

    static func run() async {
        guard let data = LaunchArgument.value(after: "--data") else {
            print("Use --self-test speakers --data <folder>")
            return
        }
        let folder = URL(filePath: data)
        // Its own copies, never the app's: a check must not be able to change those.
        let models = folder.appending(path: "Models")
        guard (try? models.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else {
            print("FAILED: <folder>/Models must hold copies of the models")
            return
        }
        let step = LaunchArgument.value(after: "--step") ?? "whole"
        let test = SpeakerTest(folder)
        let timer = Task {
            try? await Task.sleep(for: .seconds(step == "hour" ? 1_800 : 900))
            if !Task.isCancelled {
                print("FAILED: took too long")
                exit(2)
            }
        }
        await test.run(step)
        timer.cancel()
        print(test.failures == 0 ? "PASSED" : "FAILED: \(test.failures)")
        fflush(stdout)
    }

    private func run(_ step: String) async {
        parts.settings.value.findSpeakers = true
        parts.settings.value.rememberVoices = true
        // The check's settings are kept for the next check.
        defer { parts.settings.value.findSpeakers = false }
        for (voice, lines) in zip(Self.cast, Self.sentences) {
            var said: [[Float]] = []
            for line in lines { said.append(await Voice.says(line + ".", by: voice)) }
            voices.append(said)
        }
        secret = await Voice.says(Self.dictated + ".")
        guard !voices.joined().contains(where: \.isEmpty), !secret.isEmpty else { return report("made-up speech", false) }
        parts.start(listens: false)
        guard await wait(180, until: { await self.parts.engine.isReady() }), parts.speakers != nil else {
            return report("model is ready", false)
        }
        switch step {
        case "whole": await whole()
        case "hour": await hour()
        default: report("a step there is", false)
        }
    }

    private var actions: SpeakerActions { parts.speakers!.actions }
    private var people: [Person] { (try? actions.people?.people()) ?? [] }
    private func prints(of name: String) -> Int { people.filter { $0.name == name }.map(\.prints.count).reduce(0, +) }
    private func meeting(_ id: UUID) -> Meeting? { parts.library.meetings.first { $0.id == id } }

    // MARK: Who is recognised

    private func whole() async {
        guard let first = await record("first meeting", round: 0, order: [0, 1, 2]) else { return }
        report("nobody is known yet", meeting(first.id)?.speakers.isEmpty == true)
        actions.name(first.id, first.number[0], "Anna", nil)
        report("a print is made for Anna", await wait(60) { self.prints(of: "Anna") == 1 })

        guard let second = await record("second meeting", round: 1, order: [2, 0, 1]) else { return }
        report("Anna is guessed, and nobody else", named(second.id) == [second.number[0]: "Anna?"])
        report("a guess is not learned", prints(of: "Anna") == 1)

        actions.name(first.id, first.number[0], "Bea", nil)
        report("corrected: the print is Bea's now", await wait(60) { self.prints(of: "Bea") == 1 && self.prints(of: "Anna") == 0 })

        guard let third = await record("third meeting", round: 0, order: [1, 0, 2]) else { return }
        report("Bea is guessed, never Anna", named(third.id) == [third.number[0]: "Bea?"])

        guard let file = await addFile(order: [2, 1, 0]) else { return }
        report("a file: Bea is guessed", file.names == [file.number[0]: "Bea?"])
        let bea = people.first { $0.name == "Bea" }
        actions.name(file.id, file.number[0], "Bea", bea?.id)
        report("confirmed in the file: a second print", await wait(60) { self.prints(of: "Bea") == 2 })

        // The first numbers of every print, as they would be written.
        let needles = people.flatMap(\.prints).map { print in
            print.numbers.prefix(3).map { String(data: try! JSONEncoder().encode($0), encoding: .utf8)! }.joined(separator: ",")
        }
        report("the numbers are in People, and nowhere else", !needles.isEmpty && filesHolding(needles) == ["people.json"])

        do { try actions.people?.forgetAll() } catch { return report("forgetting everyone", false) }
        actions.forgetGuesses(nil)
        report("no numbers are left in the data folder", filesHolding(needles).isEmpty)
        let guesses = parts.library.meetings.flatMap(\.speakers.values).filter(\.isGuess).count
            + parts.library.files.flatMap(\.speakers.values).filter(\.isGuess).count
        report("no guess is left", guesses == 0)
        report("the confirmed names stay", named(first.id).values.contains("Bea"))

        guard let fourth = await record("fourth meeting", round: 1, order: [0, 1, 2]) else { return }
        report("forgotten: nobody is guessed", named(fourth.id).isEmpty && people.isEmpty)
    }

    private func named(_ id: UUID) -> [Int: String] {
        let names = meeting(id)?.speakers ?? parts.library.files.first { $0.id == id }?.speakers ?? [:]
        return names.mapValues { $0.isGuess ? $0.name + "?" : $0.name }
    }

    private func filesHolding(_ needles: [String]) -> [String] {
        var found: Set<String> = []
        let all = FileManager.default.enumerator(at: data, includingPropertiesForKeys: [.isRegularFileKey])
        while let url = all?.nextObject() as? URL {
            if url.lastPathComponent == "Models" { all?.skipDescendants(); continue }
            guard let bytes = try? Data(contentsOf: url) else { continue }
            if needles.contains(where: { bytes.range(of: Data($0.utf8)) != nil }) { found.insert(url.lastPathComponent) }
        }
        return found.sorted()
    }

    /// Three turns each, two sentences a turn, a second between them.
    private func conversation(round: Int, order: [Int]) -> [Float] {
        var sound = [Float](repeating: 0, count: Self.rate)
        for turn in 0..<3 {
            for voice in order {
                for part in 0..<2 {
                    sound += voices[voice][(round * 3 + turn * 2 + part) % 6]
                    sound += [Float](repeating: 0, count: Self.rate * 3 / 10)
                }
                sound += [Float](repeating: 0, count: Self.rate)
            }
        }
        return sound
    }

    private struct Found {
        let id: UUID
        /// Each voice's speaker number.
        let number: [Int]
        let names: [Int: String]
    }

    /// Which voice said a piece of text: the one most of whose words it has.
    private static func voice(of text: String) -> Int {
        let words = Set(Self.words(text))
        return (0..<cast.count).max { a, b in
            sentences[a].flatMap(Self.words).filter(words.contains).count < sentences[b].flatMap(Self.words).filter(words.contains).count
        }!
    }

    /// Every piece of text with a number: each voice has one number of its own.
    private func numbers(_ what: String, _ pieces: [(text: String, speaker: Int?)]) -> [Int]? {
        var seen: [Int: [Int: Int]] = [:]
        for piece in pieces {
            guard let speaker = piece.speaker else { continue }
            seen[Self.voice(of: piece.text), default: [:]][speaker, default: 0] += 1
        }
        let numbers = (0..<Self.cast.count).compactMap { seen[$0]?.max { $0.value < $1.value }?.key }
        let right = pieces.filter { $0.speaker == numbers.indices.map { numbers[$0] }[safe: Self.voice(of: $0.text)] }.count
        print("\(what): \(Set(pieces.compactMap(\.speaker)).count) speakers, \(right) of \(pieces.count) pieces of text with their own")
        // Made-up sentences only, so the others can be shown.
        for piece in pieces where piece.speaker != numbers.indices.map({ numbers[$0] })[safe: Self.voice(of: piece.text)] {
            print("  voice \(Self.voice(of: piece.text)) given \(piece.speaker.map(String.init) ?? "nobody"): \"\(piece.text)\"")
        }
        report("\(what): three speakers, one number for each voice", numbers.count == 3 && Set(numbers).count == 3)
        return numbers.count == 3 && Set(numbers).count == 3 ? numbers : nil
    }

    private func record(_ what: String, round: Int, order: [Int]) async -> Found? {
        let id = await meeting(of: conversation(round: round, order: order))
        report("\(what): its speakers are found", await wait(300) { self.meeting(id)?.spans.isEmpty == false || self.actions.note(id) != nil })
        if let note = actions.note(id) { print("\(what) says: \(note)") }
        guard let meeting = meeting(id), let number = numbers(what, meeting.turns.filter { $0.side == .them }.map { ($0.text, $0.speaker) })
        else { return nil }
        return Found(id: id, number: number, names: named(id))
    }

    /// Records the others saying that, and returns once its text is there.
    private func meeting(of them: [Float]) async -> UUID {
        await parts.meetings.start()
        let id = parts.library.meetings.first!.id
        let second = 48_000
        let quiet = [Float](repeating: 0, count: second)
        for n in 0..<(them.count + Self.rate - 1) / Self.rate {
            var piece = Array(them[n * Self.rate..<min((n + 1) * Self.rate, them.count)])
            piece += quiet.prefix(Self.rate - piece.count)
            fed.deliver(me: quiet, them: Self.at48k(piece), at: Double(n))
            try? await Task.sleep(for: .milliseconds(10))
        }
        await parts.meetings.stop(.user)
        _ = await wait(400) { self.meeting(id)?.state == .done }
        return id
    }

    private func addFile(order: [Int]) async -> Found? {
        let url = data.appending(path: "talk.wav")
        let sound = conversation(round: 1, order: order)
        do {
            let format = AVAudioFormat(standardFormatWithSampleRate: Double(Self.rate), channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sound.count))!
            buffer.frameLength = buffer.frameCapacity
            sound.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: sound.count) }
            // Closed before it is read.
            do { try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer) }
        } catch {
            report("a file of made-up voices", false)
            return nil
        }
        parts.files.add([url])
        let id = parts.library.files.first!.id
        let file = { self.parts.library.files.first { $0.id == id } }
        report("the file: its speakers are found", await wait(300) { file()?.spans.isEmpty == false || self.actions.note(id) != nil })
        guard let found = file(), let number = numbers("the file", found.paragraphs.map { ($0.text, $0.speaker) }) else { return nil }
        return Found(id: id, number: number, names: named(id))
    }

    // MARK: Timings

    /// An hour with three voices, twice: first how long finding its speakers takes, then ten seconds apart a
    /// dictation while they are being found, each timed from the end of speaking until its text is saved.
    private func hour() async {
        let cycle = conversation(round: 0, order: [0, 1, 2])
        var sound: [Float] = []
        while sound.count < 3_600 * Self.rate { sound += cycle }
        sound.removeLast(sound.count - 3_600 * Self.rate)

        var alone: [Double] = []
        for _ in 0..<5 { if let took = await dictate() { alone.append(took) } }

        let first = await meeting(of: sound)
        report("an hour has its text", meeting(first)?.state == .done)
        let began = ContinuousClock.now
        report("its speakers are found", await wait(900) { self.meeting(first)?.spans.isEmpty == false })
        print(String(format: "finding the speakers in an hour: %.0f s, %@", began.duration(to: .now) / .seconds(1), load()))
        print("speakers: \(Set(meeting(first)?.spans.map(\.speaker) ?? []).count)")

        let second = await meeting(of: sound)
        report("a second hour has its text", meeting(second)?.state == .done)
        var during: [Double] = []
        let again = ContinuousClock.now
        while meeting(second)?.spans.isEmpty == true, actions.note(second) == nil, during.count < 60 {
            try? await Task.sleep(for: .seconds(6))
            guard meeting(second)?.spans.isEmpty == true else { break }
            if let took = await dictate() { during.append(took) }
        }
        _ = await wait(900) { self.meeting(second)?.spans.isEmpty == false }
        print(String(format: "with those dictations, finding took %.0f s", again.duration(to: .now) / .seconds(1)))
        for (what, times) in [("alone", alone), ("while speakers are found", during)] {
            let sorted = times.sorted()
            print(
                "a dictation \(what): \(times.count) times, ms: \(times.map { String(Int($0)) }.joined(separator: " ")), "
                    + "middle \(sorted.isEmpty ? 0 : Int(sorted[sorted.count / 2])), slowest \(Int(sorted.last ?? 0))")
        }
        report("dictations were timed while the speakers were found", during.count >= 3)
    }

    /// Milliseconds from the end of speaking until the text is saved.
    private func dictate() async -> Double? {
        let newest = { (try? self.parts.store?.recent(1).first?.id) ?? nil }
        let before = newest()
        parts.controller.handle(.start)
        await dictation.feed(secret, atRealSpeed: true)
        let began = ContinuousClock.now
        parts.controller.handle(.stop)
        guard await wait(30, until: { newest() != before }) else {
            report("a dictation is delivered", false)
            return nil
        }
        return began.duration(to: .now) / .milliseconds(1)
    }

    // MARK: Small things

    private func load() -> String {
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        return "load of the Mac \(Int(load[0]))"
    }

    private static func at48k(_ samples: [Float]) -> [Float] {
        samples.indices.flatMap { i in
            let next = i + 1 < samples.count ? samples[i + 1] : samples[i]
            return [samples[i], (2 * samples[i] + next) / 3, (samples[i] + 2 * next) / 3]
        }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "harbour", with: "harbor")
            .replacingOccurrences(of: "neighbour", with: "neighbor")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count > 3 }
    }

    private func wait(_ seconds: Double, until done: () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await done()
    }

    private func report(_ check: String, _ ok: Bool) {
        if !ok { failures += 1 }
        print("\(check): \(ok ? "yes" : "NO")")
        fflush(stdout)
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
