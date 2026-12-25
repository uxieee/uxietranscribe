import CoreGraphics
import Foundation
import os

/// Whether the screen is out of the user's sight.
public final class ScreenState: NSObject, Sendable {
    struct Facts: Sendable {
        let session: @Sendable () -> [String: Any]?
        /// Seconds of the Mac's uptime.
        let now: @Sendable () -> Double
        /// Seconds since a key or the mouse was last used.
        let sinceInput: @Sendable () -> Double
    }

    /// First asked for at launch, so that a screen saver that starts later is noticed by the film.
    @MainActor public static let shared = ScreenState(
        facts: Facts(
            session: { CGSessionCopyCurrentDictionary() as? [String: Any] },
            now: { ProcessInfo.processInfo.systemUptime },
            sinceInput: {
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
            }),
        observes: true)

    private let facts: Facts
    /// When the screen saver said it started, by `facts.now`; nil once it is over.
    private let saverSince = OSAllocatedUnfairLock(initialState: Double?.none)

    init(facts: Facts, observes: Bool) {
        self.facts = facts
        super.init()
        guard observes else { return }
        // At once: otherwise macOS holds these back from an app that has been in front and isn't any more.
        for (name, heard) in [("didstart", #selector(saverStarted)), ("didstop", #selector(saverStopped))] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: heard, name: .init("com.apple.screensaver.\(name)"), object: nil,
                suspensionBehavior: .deliverImmediately)
        }
    }

    @objc func saverStarted() {
        let now = facts.now()
        saverSince.withLock { $0 = now }
    }
    @objc func saverStopped() { saverSince.withLock { $0 = nil } }

    /// Locked, or another user's turn: nothing is pasted then. Asked of macOS afresh each time, so that nothing
    /// remembered can ever keep a dictation back.
    public var isLocked: Bool {
        let session = facts.session()
        return session?["CGSSessionScreenIsLocked"] as? Bool == true || session?[kCGSessionOnConsoleKey] as? Bool == false
    }

    /// Nothing is filmed then: also behind the screen saver.
    public var isHidden: Bool { isLocked || saverRuns }

    private var saverRuns: Bool {
        saverSince.withLock { since in
            guard let started = since else { return false }
            // A key or the mouse ends a screen saver, also one whose end macOS never told.
            if facts.sinceInput() < facts.now() - started {
                since = nil
                return false
            }
            return true
        }
    }
}
