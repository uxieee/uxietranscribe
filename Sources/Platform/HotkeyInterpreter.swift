import Contracts
import Foundation

public enum KeyInput: Equatable, Sendable {
    case flags(keyCode: UInt16, down: Bool)
    case keyDown(UInt16, modifiers: UInt64, isRepeat: Bool)
    case keyUp(UInt16)
}

/// `cancel` is Esc: the recording ends and its text is kept. `discard` is a press that was never meant: a hold too short
/// to say anything, or another key with the shortcut held. Nothing is kept of it.
public enum HotkeyAction: Equatable, Sendable { case start, stop, cancel, discard }

/// Turns key events into start, stop, cancel and discard. Knows nothing about macOS, so it can be tested on its own.
public struct HotkeyInterpreter: Sendable {
    private static let escape: UInt16 = 53
    private static let shortestHold: TimeInterval = 0.3
    /// Shift, Control, Option and Command. The other flags describe the key itself, not a choice to hold a modifier.
    private static let modifierMask: UInt64 = 0x1E0000

    private let shortcut: Shortcut
    private let mode: RecordingMode

    /// Set by the controller. Cancelling also clears it here, so if the app hangs, Esc is swallowed only once.
    public var isRecording = false

    /// The menu bar panel is open and has the keyboard. Esc is for closing it then, so it cancels nothing.
    public var isPanelOpen = false

    /// Toggle with a lone modifier: it is down and nothing else has been pressed since.
    private var pressedAlone = false
    /// Hold: when the current hold began.
    private var holdBegan: TimeInterval?
    /// Keys whose press was swallowed. Their repeats and release are swallowed too.
    private var swallowed: Set<UInt16> = []
    /// The last press of Esc went to the open panel. Its repeats mustn't reach anything else.
    private var escapeClosedPanel = false

    public init(shortcut: Shortcut, mode: RecordingMode) {
        self.shortcut = shortcut
        self.mode = mode
    }

    public mutating func handle(_ e: KeyInput, at time: TimeInterval) -> (action: HotkeyAction?, swallow: Bool) {
        switch e {
        case .flags(let key, let down):
            return (flagsChanged(key, down: down, at: time), false)
        case .keyDown(let key, let modifiers, let isRepeat):
            return keyDown(key, modifiers: modifiers & Self.modifierMask, isRepeat: isRepeat, at: time)
        case .keyUp(let key):
            let action = shortcut.key == key ? endHold(at: time) : nil
            return (action, swallowed.remove(key) != nil)
        }
    }

    /// Call when the shortcut turns out to be up without its release having arrived, so a hold can't get stuck.
    public mutating func releaseMissed(at time: TimeInterval) -> HotkeyAction? {
        pressedAlone = false
        swallowed.removeAll()
        return endHold(at: time)
    }

    private mutating func flagsChanged(_ key: UInt16, down: Bool, at time: TimeInterval) -> HotkeyAction? {
        guard shortcut == .modifier(keyCode: key) else { return down ? otherKeyPressed() : nil }
        switch (mode, down) {
        case (.toggle, true):
            pressedAlone = true
            return nil
        case (.toggle, false):
            defer { pressedAlone = false }
            return pressedAlone ? toggled : nil
        case (.hold, true):
            holdBegan = time
            return .start
        case (.hold, false):
            return endHold(at: time)
        }
    }

    private mutating func keyDown(
        _ key: UInt16, modifiers: UInt64, isRepeat: Bool, at time: TimeInterval
    ) -> (HotkeyAction?, Bool) {
        // A repeat is never a new press: it does nothing that the press didn't.
        if isRepeat {
            if swallowed.contains(key) || key == Self.escape && escapeClosedPanel { return (nil, true) }
            pressedAlone = false
            return (nil, false)
        }
        // Before anything else: during a hold, Esc would count as another key and cancel.
        if key == Self.escape {
            escapeClosedPanel = isPanelOpen
            if isPanelOpen { return (nil, false) }
        }

        if key == Self.escape, holdBegan != nil || (isRecording && modifiers == 0) {
            swallowed.insert(key)
            return (end(.cancel), true)
        }
        if shortcut.key == key, shortcut.modifiers == modifiers {
            swallowed.insert(key)
            guard mode == .hold else { return (toggled, true) }
            holdBegan = time
            return (.start, true)
        }
        return (otherKeyPressed(), false)
    }

    private var toggled: HotkeyAction { isRecording ? .stop : .start }

    private mutating func otherKeyPressed() -> HotkeyAction? {
        pressedAlone = false
        return holdBegan == nil ? nil : end(.discard)
    }

    private mutating func endHold(at time: TimeInterval) -> HotkeyAction? {
        guard let began = holdBegan else { return nil }
        // The small allowance is for rounding: 10.3 - 10 is a hair under 0.3.
        guard time - began >= Self.shortestHold - 0.000_001 else { return end(.discard) }
        holdBegan = nil
        return .stop
    }

    /// Ends the recording without a paste.
    private mutating func end(_ action: HotkeyAction) -> HotkeyAction {
        holdBegan = nil
        isRecording = false
        return action
    }
}

extension Shortcut {
    /// The ordinary key in the shortcut. A lone modifier has none.
    var key: UInt16? {
        switch self {
        case .modifier: nil
        case .key(let code), .combo(let code, _): code
        }
    }

    var modifiers: UInt64 {
        if case .combo(_, let modifiers) = self { modifiers } else { 0 }
    }
}
