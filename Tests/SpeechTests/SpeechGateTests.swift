import Foundation
import Testing

@testable import Speech

struct SpeechGateTests {
    @Test func silenceIsNotClearSound() {
        #expect(!SpeechGate.hasClearSound(TestSound.silence(seconds: 2)))
        #expect(!SpeechGate.hasClearSound([]))
    }

    @Test func quietNoiseIsNotClearSound() {
        #expect(!SpeechGate.hasClearSound(TestSound.noise(seconds: 2, level: -60)))
    }

    @Test func toneOfSixTenthsIsClearSound() {
        #expect(SpeechGate.hasClearSound(TestSound.tone(seconds: 0.6, level: -20)))
    }

    @Test func toneInTheMiddleOfSilenceIsClearSound() {
        let quiet = TestSound.silence(seconds: 1.05)
        #expect(SpeechGate.hasClearSound(quiet + TestSound.tone(seconds: 0.6, level: -20) + quiet))
    }

    @Test func shortClickIsNotClearSound() {
        let quiet = TestSound.silence(seconds: 1)
        #expect(!SpeechGate.hasClearSound(quiet + TestSound.tone(seconds: 0.2, level: -20) + quiet))
    }

    @Test func clicksWithGapsDoNotAddUp() {
        let click = TestSound.tone(seconds: 0.3, level: -20) + TestSound.silence(seconds: 0.3)
        #expect(!SpeechGate.hasClearSound(click + click + click))
    }

    @Test func levelIsInDecibels() {
        #expect(abs(SpeechGate.level(TestSound.tone(seconds: 0.5, level: -20)[...]) - -20) < 0.1)
        #expect(abs(SpeechGate.level(TestSound.noise(seconds: 0.5, level: -60)[...]) - -60) < 0.1)
        #expect(SpeechGate.level(TestSound.silence(seconds: 0.1)[...]) < -100)
        #expect(SpeechGate.level([]) < -100)
    }
}
