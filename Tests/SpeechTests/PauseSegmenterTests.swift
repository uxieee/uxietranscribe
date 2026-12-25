import Foundation
import Testing

@testable import Speech

@Suite(.serialized)
struct PauseSegmenterTests {
    @Test(arguments: [JoinMode.pauses, .fluidAudio]) func thirteenSecondsStayWhole(_ mode: JoinMode) {
        let sound = speech(seconds: 13, pausesAt: [4, 8])
        #expect(parts(of: sound, mode: mode) == [0..<sound.count])
    }

    @Test(arguments: [1, 160, 4_096]) func fortySecondsAreCutInsidePauses(_ size: Int) {
        let pauses = [5.0, 11, 22, 33]
        let sound = speech(seconds: 40, pausesAt: pauses)
        let found = parts(of: sound, size: size)
        #expect(found.count == 4)
        #expect(found.allSatisfy { $0.count <= 15 * 16_000 })
        for cut in found.dropLast().map(\.upperBound) {
            #expect(pauses.contains { abs(Double(cut) / 16_000 - $0) < 0.25 }, "cut at \(Double(cut) / 16_000) s")
        }
        expectEverySampleOnce(found, sound)
    }

    @Test(arguments: [1, 160, 4_096]) func thirtySecondsWithoutAPauseStayWhole(_ size: Int) {
        let sound = speech(seconds: 30, pausesAt: [])
        #expect(parts(of: sound, size: size) == [0..<sound.count])
    }

    @Test(arguments: [nil, JoinMode.pauses, .fluidAudio]) func partsAreTheSameForEveryAppendSize(_ mode: JoinMode?) {
        let sound = speech(seconds: 61.3, pausesAt: [3, 9, 12.5, 31, 40, 48]) + TestSound.noise(seconds: 1.01, level: -50)
        let reference = parts(of: sound, size: sound.count, mode: mode)
        expectEverySampleOnce(reference, sound)
        for size in [1, 160, 4_096] { #expect(parts(of: sound, size: size, mode: mode) == reference) }
    }

    @Test func theLongestPauseWins() {
        var sound = speech(seconds: 20, pausesAt: [7, 12])
        for i in Int(9 * 16_000)..<Int(10 * 16_000) { sound[i] = 0 }  // one second long
        let cut = parts(of: sound)[0].upperBound
        #expect(abs(Double(cut) / 16_000 - 9.5) < 0.05)
    }

    @Test func shortGapsAreNotPauses() {
        var sound = speech(seconds: 30, pausesAt: [])
        for second in 1..<30 { for i in 0..<4_000 { sound[second * 16_000 + i] = 0 } }  // 0.25 s each
        #expect(parts(of: sound).count == 1)
    }

    @Test func afterFifteenSecondsTheNextPauseCuts() {
        let sound = speech(seconds: 30, pausesAt: [20, 27])
        let found = parts(of: sound)
        #expect(found.count == 2)
        #expect(abs(Double(found[0].upperBound) / 16_000 - 20) < 0.25)
    }

    @Test func pausesInANoisyRoomAreFound() {
        let sound = speech(seconds: 20, pausesAt: [10])
        let noise = TestSound.noise(seconds: 20, level: -42)
        #expect(parts(of: zip(sound, noise).map(+)).count == 2)
    }

    /// As in some real rooms: the noise is above -45 dBFS and fills more of the time than the voice does.
    @Test func pausesAreFoundWhenTheRoomIsLoudAndTheVoiceIsRare() {
        var sound = TestSound.noise(seconds: 40, level: -41)
        let voice = TestSound.tone(seconds: 2, level: -25)
        for second in stride(from: 0, to: 40, by: 6) { for i in voice.indices { sound[second * 16_000 + i] += voice[i] } }
        let cuts = parts(of: sound).dropLast().map { Double($0.upperBound) / 16_000 }
        #expect(cuts.count >= 2)
        #expect(cuts.allSatisfy { $0.truncatingRemainder(dividingBy: 6) > 2 }, "a cut inside the voice: \(cuts)")
    }

    @Test func softSpeechAfterLoudSpeechIsNotAPause() {
        let loud = TestSound.tone(seconds: 20, level: -15)
        let soft = TestSound.tone(seconds: 40, level: -32)
        let cuts = parts(of: loud + soft).dropLast().map { Double($0.upperBound) / 16_000 }
        #expect(cuts.count <= 1, "only the drop itself may look like a pause, not everything after it: \(cuts)")
    }

    @Test func theAppCutsAtTheLongestPauseBetweenOneAndTwoMinutes() {
        var sound = speech(seconds: 300, pausesAt: [20, 50, 70, 110, 150, 260])
        for i in 84 * 16_000..<85 * 16_000 { sound[i] = 0 }  // one second long
        let found = parts(of: sound, mode: .pauses)
        let cuts = found.dropLast().map { Double($0.upperBound) / 16_000 }
        #expect(cuts.count == 3)
        for (cut, pause) in zip(cuts, [84.5, 150, 260]) { #expect(abs(cut - pause) < 0.25, "\(cuts)") }
        expectEverySampleOnce(found, sound)
    }

    @Test(arguments: [13, 16, 20] as [Float]) func aVoiceThatChangesLoudnessIsNotAPause(_ step: Float) {
        let (soft, loud) = (-20 - step, Float(-20))
        for sound in [
            steady(104, soft) + steady(26, loud), steady(70, soft) + steady(80, loud), steady(70, loud) + steady(80, soft),
            steady(110, loud) + steady(40, soft), steady(75, loud) + steady(20, soft) + steady(55, loud),
            steady(125, loud) + steady(40, soft),
        ] { #expect(parts(of: sound, mode: .pauses).count == 1) }
    }

    @Test func aRealPauseIsFoundWhereTheVoiceChanges() {
        let pause = TestSound.silence(seconds: 0.6)
        for (sound, middle) in [
            (steady(70, -32) + pause + steady(29.4, -32) + steady(30, -15), 70.3),
            (steady(80, -32) + pause + steady(50, -15), 80.3),  // just before it gets louder
            (steady(80, -15) + pause + steady(50, -32), 80.3),  // just before it gets softer
            (steady(70, -15) + steady(20, -32) + pause + steady(40, -32), 90.3),  // some time after
            (steady(130, -15) + pause + steady(20, -32), 130.3),  // later than two minutes
        ] {
            let found = parts(of: sound, mode: .pauses)
            #expect(found.count == 2)
            #expect(abs(Double(found[0].upperBound) / 16_000 - middle) < 0.31, "\(Double(found[0].upperBound) / 16_000)")
        }
    }

    /// Sentences of 2 to 9 s with pauses between them, in a voice that moves by up to 15 dB.
    @Test(arguments: [-62, -90] as [Float]) func cutsStayInsidePausesWhenTheVoiceMoves(_ room: Float) {
        var dice = Dice(seed: 7)
        var cuts = 0
        for _ in 0..<12 {
            var sound: [Float] = []
            var pauses: [ClosedRange<Int>] = []
            var level: Float = -22
            while sound.count < 260 * 16_000 {
                if Float.random(in: 0...1, using: &dice) < 0.35 { level = -22 - .random(in: 0...15, using: &dice) }
                sound += steady(.random(in: 2...9, using: &dice), level)
                let start = sound.count
                sound += steady(.random(in: 0.12...1.3, using: &dice), room)
                pauses.append(start...sound.count)
            }
            for part in parts(of: sound, mode: .pauses).dropLast() {
                cuts += 1
                #expect(pauses.contains { $0.contains(part.upperBound) }, "\(Double(part.upperBound) / 16_000)")
            }
        }
        #expect(cuts > 20)
    }

    @Test func fluidAudioModeCutsAtTheFirstPauseAfterSixMinutes() {
        let sound = speech(seconds: 400, pausesAt: [10, 100, 350, 370, 390])
        let found = parts(of: sound, mode: .fluidAudio)
        #expect(found.count == 2)
        #expect(abs(Double(found[0].upperBound) / 16_000 - 370) < 0.25)
        expectEverySampleOnce(found, sound)
    }

    @Test func nothingGivesNoPart() { #expect(parts(of: []) == []) }
}

/// Sound that never changes, at an average level in dBFS.
private func steady(_ seconds: Double, _ level: Float) -> [Float] {
    [Float](repeating: pow(10, level / 20), count: Int(seconds * 16_000))
}

struct Dice: RandomNumberGenerator {
    var seed: UInt64
    mutating func next() -> UInt64 {
        seed &+= 0x9E37_79B9_7F4A_7C15
        var z = seed
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A steady tone with half-second pauses around the given times.
private func speech(seconds: Double, pausesAt pauses: [Double]) -> [Float] {
    var sound = TestSound.tone(seconds: seconds, level: -20)
    for pause in pauses { for i in Int((pause - 0.25) * 16_000)..<Int((pause + 0.25) * 16_000) { sound[i] = 0 } }
    return sound
}

/// The cutting rule with small numbers (a cut between 6 and 14 s), unless a mode is given.
private func parts(of sound: [Float], size: Int = 1_600, mode: JoinMode? = nil) -> [Range<Int>] {
    var segmenter = mode.map(PauseSegmenter.init(mode:)) ?? PauseSegmenter(earliest: 6, decision: 14)
    var found: [Range<Int>] = []
    var start = 0
    while start < sound.count {
        let end = min(start + size, sound.count)
        found += segmenter.append(Array(sound[start..<end]))
        start = end
    }
    if let last = segmenter.finish() { found.append(last) }
    return found
}

private func expectEverySampleOnce(_ parts: [Range<Int>], _ sound: [Float], at place: SourceLocation = #_sourceLocation) {
    var next = 0
    for part in parts {
        #expect(part.lowerBound == next && !part.isEmpty, sourceLocation: place)
        next = part.upperBound
    }
    #expect(next == sound.count, sourceLocation: place)
}
