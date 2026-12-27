import AppKit
import Observation
import SwiftUI

/// Whether the keyboard's focus ring shows in a window: only once a navigation key is used, and no longer
/// after a click. With keyboard navigation on, macOS would otherwise ring the first control as the window opens.
@MainActor @Observable final class KeyRing {
    private(set) var shows = false
    /// Tab and the four arrows.
    private static let tab: UInt16 = 48
    private static let arrows: Set<UInt16> = [123, 124, 125, 126]

    /// Where the arrows move something, as in full screen, only Tab turns the ring on.
    @ObservationIgnored var arrowsTurnItOn = true
    /// Nothing was pressed since the window was opened.
    @ObservationIgnored private var isUntouched = true

    /// The window was opened.
    func reset() { (shows, isUntouched) = (false, true) }

    /// Every event of the window passes here, and `deliver` gives it to the window.
    ///
    /// macOS draws a ring only when the focus moves while rings are on, and SwiftUI turns them on a moment after
    /// `shows` does. So the Tab that turns them on reaches the window that moment later.
    func pass(_ event: NSEvent, in window: NSWindow, deliver: @escaping @MainActor (NSEvent) -> Void) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown: (shows, isUntouched) = (false, false)
        case .keyDown:
            let isTyping = window.firstResponder is NSText
            if event.keyCode == Self.tab, !shows, !isTyping {
                // macOS has already put an unseen focus on the first control of a window just opened.
                let isOnTheFirst =
                    isUntouched && window.firstResponder !== window && !event.modifierFlags.contains(.shift)
                (shows, isUntouched) = (true, false)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.turningOn) {
                    MainActor.assumeIsolated {
                        deliver(event)
                        // And back, so the first control is the one with the ring.
                        if isOnTheFirst, let back = Self.shiftTab(like: event) { deliver(back) }
                    }
                }
                return
            }
            if event.keyCode == Self.tab || (arrowsTurnItOn && Self.arrows.contains(event.keyCode) && !isTyping) {
                (shows, isUntouched) = (true, false)
            }
        default: break
        }
        deliver(event)
    }

    private static let turningOn = 0.05

    private static func shiftTab(like tab: NSEvent) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown, location: tab.locationInWindow, modifierFlags: .shift, timestamp: tab.timestamp,
            windowNumber: tab.windowNumber, context: nil, characters: "\u{19}", charactersIgnoringModifiers: "\u{19}",
            isARepeat: false, keyCode: Self.tab)
    }
}

/// A window's content, with its ring as `KeyRing` says.
struct Ringed<Content: View>: View {
    let ring: KeyRing
    let content: Content

    var body: some View { content.focusEffectDisabled(!ring.shows) }
}

/// A window that keeps its own ring.
class RingWindow: NSWindow {
    let ring = KeyRing()

    override func sendEvent(_ event: NSEvent) {
        ring.pass(event, in: self) { [weak self] in self?.deliver($0) }
    }

    private func deliver(_ event: NSEvent) { super.sendEvent(event) }
}
