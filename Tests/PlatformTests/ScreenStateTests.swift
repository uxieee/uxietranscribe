import Testing
import os

@testable import Platform

/// A Mac made up for the test: what its session says, its clock and when it was last touched.
private final class Mac: Sendable {
    struct Now {
        var locked = false
        var onConsole = true
        var time = 100.0
        var touched = 0.0
    }
    let now = OSAllocatedUnfairLock(initialState: Now())
    func state() -> ScreenState {
        ScreenState(
            facts: ScreenState.Facts(
                session: { [now] in
                    let is_ = now.withLock { $0 }
                    return ["CGSSessionScreenIsLocked": is_.locked, "kCGSSessionOnConsoleKey": is_.onConsole]
                },
                now: { [now] in now.withLock { $0.time } },
                sinceInput: { [now] in now.withLock { $0.time - $0.touched } }),
            observes: false)
    }
}

@Suite struct ScreenStateTests {
    @Test func aLockedScreenAndAnotherUsersTurnStopPasteAndFilm() {
        let mac = Mac(), state = mac.state()
        #expect(!state.isLocked && !state.isHidden)
        mac.now.withLock { $0.locked = true }
        #expect(state.isLocked && state.isHidden)
        mac.now.withLock { $0.locked = false; $0.onConsole = false }
        #expect(state.isLocked && state.isHidden)
    }

    /// A "stopped" that macOS never delivers must not keep a single dictation from being pasted.
    @Test func theScreenSaverNeverStopsAPaste() {
        let mac = Mac(), state = mac.state()
        state.saverStarted()
        #expect(!state.isLocked)
    }

    /// The film takes it as running until it is said to stop, or until someone touches the Mac, which ends any saver.
    @Test func theScreenSaverHidesTheFilmUntilItStopsOrTheMacIsTouched() {
        let mac = Mac(), state = mac.state()
        state.saverStarted()
        mac.now.withLock { $0.time = 160 }
        #expect(state.isHidden)
        mac.now.withLock { $0.touched = 150 }
        #expect(!state.isHidden)
        // And stays over, however long nothing follows.
        mac.now.withLock { $0.time = 4_000 }
        #expect(!state.isHidden)
        state.saverStarted()
        mac.now.withLock { $0.time = 4_010 }
        #expect(state.isHidden)
        state.saverStopped()
        #expect(!state.isHidden)
    }
}
