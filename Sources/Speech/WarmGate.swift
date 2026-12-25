/// Decides whether a silent pass is worth running. Such a pass brings the model back into memory, which macOS
/// takes away within seconds when the Mac is short of it. A real pass never waits for this.
struct WarmGate {
    /// After a real pass the model is still in memory for about this long.
    static let stays = Duration.seconds(2)

    private var realPasses = 0
    private var lastRealPass: ContinuousClock.Instant?
    private var isWarming = false

    mutating func realPassStarted() { realPasses += 1 }

    mutating func realPassEnded(at now: ContinuousClock.Instant) {
        realPasses -= 1
        lastRealPass = now
    }

    /// True when a silent pass should run now. Call `warmEnded` when it has.
    mutating func claim(at now: ContinuousClock.Instant) -> Bool {
        guard !isWarming, realPasses == 0, lastRealPass.map({ now - $0 >= Self.stays }) ?? true else { return false }
        isWarming = true
        return true
    }

    mutating func warmEnded() { isWarming = false }
}
