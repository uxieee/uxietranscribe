import Testing

@testable import Speech

struct WarmGateTests {
    private let start = ContinuousClock.now
    private func at(_ seconds: Double) -> ContinuousClock.Instant { start + .milliseconds(Int(seconds * 1_000)) }

    @Test func theFirstSilentPassMayRun() {
        var gate = WarmGate()
        let first = gate.claim(at: at(0))
        #expect(first)
    }

    @Test func oneSilentPassAtATime() {
        var gate = WarmGate()
        _ = gate.claim(at: at(0))
        let second = gate.claim(at: at(10))
        gate.warmEnded()
        let third = gate.claim(at: at(10))
        #expect(!second && third)
    }

    @Test func noSilentPassWhileARealOneRuns() {
        var gate = WarmGate()
        gate.realPassStarted()
        gate.realPassStarted()  // a part and a rehearsal
        gate.realPassEnded(at: at(1))
        let during = gate.claim(at: at(30))
        #expect(!during)
    }

    @Test func noSilentPassForTwoSecondsAfterARealOne() {
        var gate = WarmGate()
        gate.realPassStarted()
        gate.realPassEnded(at: at(1))
        let soon = gate.claim(at: at(2.9))
        let later = gate.claim(at: at(3))
        #expect(!soon && later)
    }
}
