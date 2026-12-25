import Contracts
import CoreGraphics
import Foundation
import os

/// Key presses the app sends itself. They carry a marker so the shortcut never reacts to them.
public enum OwnKeys {
    public static let marker: Int64 = 0x5558_4945

    public static func sendPaste() {
        let v: CGKeyCode = 9
        for down in [true, false] {
            guard let event = CGEvent(keyboardEventSource: nil, virtualKey: v, keyDown: down) else { continue }
            event.flags = .maskCommand
            event.setIntegerValueField(.eventSourceUserData, value: marker)
            event.post(tap: .cgSessionEventTap)
        }
    }
}

/// Watches the keyboard for the shortcut. It sees everything that is typed, so it never logs or keeps a key.
/// It runs on its own thread: a busy screen never delays typing.
public final class HotkeyTap: @unchecked Sendable {
    typealias MakeTap = (CGEventMask, CGEventTapCallBack, UnsafeMutableRawPointer) -> CFMachPort?

    private struct State {
        var shortcut = AppSettings().shortcut
        var interpreter = HotkeyInterpreter(shortcut: AppSettings().shortcut, mode: AppSettings().mode)
        var lastEventAt: Date?
        var isPaused = false
        var tap: CFMachPort?
        var onAction: (@MainActor (HotkeyAction) -> Void)?
    }

    /// Everything mutable is behind this lock.
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let makeTap: MakeTap

    public convenience init() {
        self.init { mask, callback, info in
            CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: mask, callback: callback, userInfo: info)
        }
    }

    init(makeTap: @escaping MakeTap) { self.makeTap = makeTap }

    public var onAction: (@MainActor (HotkeyAction) -> Void)? {
        get { state.withLockUnchecked { $0.onAction } }
        set { state.withLockUnchecked { $0.onAction = newValue } }
    }

    /// When the last real key event arrived. Proof that macOS is delivering them.
    public var lastEventAt: Date? { state.withLock { $0.lastEventAt } }

    /// Whether any key of the shortcut is physically down right now. Asks macOS, so a missed event can't make it stick.
    public var isShortcutDown: Bool { state.withLock { $0.shortcut }.isPhysicallyDown }

    public func configure(shortcut: Shortcut, mode: RecordingMode) {
        state.withLock {
            let isRecording = $0.interpreter.isRecording
            let isPanelOpen = $0.interpreter.isPanelOpen
            $0.shortcut = shortcut
            $0.interpreter = HotkeyInterpreter(shortcut: shortcut, mode: mode)
            $0.interpreter.isRecording = isRecording
            $0.interpreter.isPanelOpen = isPanelOpen
        }
    }

    public func setRecording(_ on: Bool) {
        state.withLock { $0.interpreter.isRecording = on }
    }

    public func setPanelOpen(_ on: Bool) {
        state.withLock { $0.interpreter.isPanelOpen = on }
    }

    public var isPaused: Bool { state.withLock { $0.isPaused } }

    /// While paused every key goes through untouched and nothing starts, so a new shortcut can be chosen.
    public func setPaused(_ on: Bool) {
        state.withLock {
            $0.isPaused = on
            // Forgets keys pressed before or during the pause.
            if !on { _ = $0.interpreter.releaseMissed(at: 0) }
        }
    }

    /// False when macOS refuses, which means the permission is missing. Safe to call again.
    public func start() -> Bool {
        if let tap = state.withLockUnchecked({ $0.tap }) {
            CGEvent.tapEnable(tap: tap, enable: true)
            return CGEvent.tapIsEnabled(tap: tap)
        }
        let mask = [CGEventType.flagsChanged, .keyDown, .keyUp].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        // The tap lives as long as the app, so it keeps this object alive.
        let info = Unmanaged.passRetained(self)
        guard
            let tap = makeTap(mask, { _, type, event, info in
                Unmanaged<HotkeyTap>.fromOpaque(info!).takeUnretainedValue().receive(type, event)
            }, info.toOpaque()),
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        else {
            info.release()
            return false
        }
        state.withLockUnchecked { $0.tap = tap }

        nonisolated(unsafe) let threadSource = source
        let attached = DispatchSemaphore(value: 0)
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), threadSource, .commonModes)
            attached.signal()
            CFRunLoopRun()
        }
        thread.name = "uxietranscribe shortcut"
        thread.qualityOfService = .userInteractive
        thread.start()
        attached.wait()
        return CGEvent.tapIsEnabled(tap: tap)
    }

    func receive(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            switchBackOn()
            return pass
        }
        guard event.getIntegerValueField(.eventSourceUserData) != OwnKeys.marker, let input = KeyInput(type, event) else {
            return pass
        }
        let now = ProcessInfo.processInfo.systemUptime
        let (action, swallow) = state.withLock { state -> (action: HotkeyAction?, swallow: Bool) in
            state.lastEventAt = Date()
            if state.isPaused { return (nil, false) }
            return state.interpreter.handle(input, at: now)
        }
        send(action)
        return swallow ? nil : pass
    }

    private func switchBackOn() {
        if let tap = state.withLockUnchecked({ $0.tap }) { CGEvent.tapEnable(tap: tap, enable: true) }
        // A release may have been missed while the tap was off.
        guard !isShortcutDown else { return }
        let now = ProcessInfo.processInfo.systemUptime
        send(state.withLock { $0.interpreter.releaseMissed(at: now) })
    }

    private func send(_ action: HotkeyAction?) {
        guard let action, let onAction else { return }
        // The main queue keeps them in order.
        DispatchQueue.main.async { MainActor.assumeIsolated { onAction(action) } }
    }
}

extension KeyInput {
    init?(_ type: CGEventType, _ event: CGEvent) {
        let key = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .flagsChanged:
            guard let bit = ModifierKeys.bits[key] else { return nil }
            self = .flags(keyCode: key, down: event.flags.rawValue & bit != 0)
        case .keyDown:
            self = .keyDown(
                key, modifiers: event.flags.rawValue, isRepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp:
            self = .keyUp(key)
        default:
            return nil
        }
    }
}

enum ModifierKeys {
    /// The flag bit for each modifier key. Left and right have their own (IOLLEvent.h, NX_DEVICE...KEYMASK).
    static let bits: [UInt16: UInt64] = [
        59: 0x1, 62: 0x2000,  // Control
        56: 0x2, 60: 0x4,  // Shift
        55: 0x8, 54: 0x10,  // Command
        58: 0x20, 61: 0x40,  // Option
        63: 0x80_0000,  // fn
    ]
}

extension Shortcut {
    fileprivate var isPhysicallyDown: Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState).rawValue
        switch self {
        case .modifier(let key): return flags & (ModifierKeys.bits[key] ?? 0) != 0
        case .key(let key): return CGEventSource.keyState(.combinedSessionState, key: key)
        case .combo(let key, let modifiers):
            return CGEventSource.keyState(.combinedSessionState, key: key) || flags & modifiers != 0
        }
    }
}
