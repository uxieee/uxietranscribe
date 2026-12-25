import Testing

@testable import Coordinator

@MainActor struct QuitGateTests {
    /// Stands for a dictation or a meeting that takes a while to save.
    @MainActor private final class Saving {
        var isBusy = true
        var done: (() -> Void)?
        var asked = 0

        func save(_ done: @escaping () -> Void) -> Bool {
            guard isBusy else { return false }
            asked += 1
            self.done = done
            return true
        }

        func finish() {
            isBusy = false
            done?()
        }
    }

    @MainActor private final class Count { var quits: [String] = [] }

    @Test func nothingToSaveMeansNothingToWaitFor() {
        let idle = Saving()
        idle.isBusy = false
        let gate = QuitGate(savers: [idle.save])
        #expect(!gate.ask { Issue.record("not waiting, so nothing to call") })
    }

    /// Quitting again is how the app goes, so that second question has to be answered "nothing to wait for".
    @Test func onceSavedTheNextQuitGoesThrough() {
        let dictation = Saving(), meeting = Saving(), count = Count()
        let gate = QuitGate(savers: [dictation.save, meeting.save])
        var second: Bool?
        #expect(gate.ask { second = gate.ask {} })
        meeting.finish()
        #expect(second == nil, "the dictation is still being saved")
        dictation.finish()
        #expect(second == false)
        #expect(count.quits.isEmpty)
    }

    /// Quit from the panel and then log out: macOS waits for its answer too.
    @Test func everyQuitAskedForWhileSavingIsAnswered() {
        let meeting = Saving(), count = Count()
        let gate = QuitGate(savers: [meeting.save])
        #expect(gate.ask { count.quits.append("panel") })
        #expect(gate.ask { count.quits.append("log out") })
        #expect(meeting.asked == 1)
        meeting.finish()
        #expect(count.quits == ["panel", "log out"])
    }

    @Test func savingThatNeverEndsDoesNotKeepTheAppOpen() async {
        let meeting = Saving(), count = Count(), clock = Ticks()
        let gate = QuitGate(clock: clock, savers: [meeting.save])
        var second: Bool?
        #expect(gate.ask { count.quits.append("panel"); second = gate.ask {} })
        for _ in 0..<1_000 where count.quits.isEmpty {
            clock.advance(by: .seconds(5))
            try? await Task.sleep(for: .milliseconds(2))
        }
        #expect(count.quits == ["panel"])
        #expect(second == false)
        // Late, it changes nothing.
        meeting.finish()
        #expect(count.quits == ["panel"])
    }
}
