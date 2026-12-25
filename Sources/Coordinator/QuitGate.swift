/// Quit waits for whoever still has something to save, and then is not asked to wait again: quitting once more is how
/// the app goes.
@MainActor public final class QuitGate {
    /// Returns false when it has nothing to save; otherwise it calls `done` once it has.
    public typealias Saver = (_ done: @escaping () -> Void) -> Bool

    private let savers: [Saver]
    private let clock: any Clock<Duration>
    /// One for each time Quit was asked for while saving.
    private var waiting: [() -> Void] = []
    private var left = 0
    private var round = 0
    private var isDone = false

    public init(clock: any Clock<Duration> = ContinuousClock(), savers: [Saver]) {
        self.clock = clock
        self.savers = savers
    }

    /// False when the app can quit at once. Otherwise `quit` is called once everything is saved, or after 5 seconds at
    /// the latest; what isn't finished by then is recovered at the next start.
    public func ask(then quit: @escaping () -> Void) -> Bool {
        guard !isDone else { return false }
        guard waiting.isEmpty else {
            waiting.append(quit)
            return true
        }
        round += 1
        let this = round
        waiting = [quit]
        left = savers.count
        var isWaiting = false
        for save in savers {
            if save({ self.saved(this) }) { isWaiting = true } else { left -= 1 }
        }
        guard isWaiting else {
            waiting = []
            return false
        }
        Task { [clock] in
            try? await clock.sleep(for: .seconds(5))
            finish(this)
        }
        return true
    }

    private func saved(_ asked: Int) {
        guard asked == round else { return }
        left -= 1
        if left == 0 { finish(asked) }
    }

    private func finish(_ asked: Int) {
        guard asked == round, !waiting.isEmpty else { return }
        let callbacks = waiting
        waiting = []
        round += 1
        isDone = true
        for quit in callbacks { quit() }
        isDone = false
    }
}
