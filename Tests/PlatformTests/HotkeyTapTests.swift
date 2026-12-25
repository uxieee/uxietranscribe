import Contracts
import CoreGraphics
import Foundation
import Testing

@testable import Platform

@MainActor @Suite struct HotkeyTapTests {
    private final class Box { var port: CFMachPort? }

    /// A real tap, but one that only listens for a rare mouse event, so the test never sees anyone's typing.
    /// Without `connected`, macOS's own messages don't reach the code under test: only the test's calls do.
    private func makeTap(connected: Bool) throws -> (HotkeyTap, CFMachPort) {
        let box = Box()
        let tap = HotkeyTap { _, callback, info in
            box.port = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                eventsOfInterest: 1 << CGEventType.otherMouseDragged.rawValue,
                callback: connected ? callback : { _, _, event, _ in Unmanaged.passUnretained(event) }, userInfo: info)
            return box.port
        }
        #expect(tap.start())
        return (tap, try #require(box.port))
    }

    private func key(_ code: UInt16, down: Bool = true, marked: Bool = false) throws -> CGEvent {
        let e = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down))
        e.flags = []
        if marked { e.setIntegerValueField(.eventSourceUserData, value: 0x5558_4945) }
        return e
    }

    private func waitForMainQueue() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    @Test(arguments: [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput])
    func switchesItselfBackOn(reason: CGEventType) throws {
        let (tap, port) = try makeTap(connected: false)
        defer { CFMachPortInvalidate(port) }
        CGEvent.tapEnable(tap: port, enable: false)
        #expect(!CGEvent.tapIsEnabled(tap: port))
        _ = tap.receive(reason, try key(0))
        #expect(CGEvent.tapIsEnabled(tap: port))
    }

    @Test func recoversByItselfWhenReallySwitchedOff() async throws {
        let (_, port) = try makeTap(connected: true)
        defer { CFMachPortInvalidate(port) }
        for _ in 0..<5 {
            CGEvent.tapEnable(tap: port, enable: false)
            for _ in 0..<200 where !CGEvent.tapIsEnabled(tap: port) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(CGEvent.tapIsEnabled(tap: port))
        }
    }

    @Test func aRefusedTapReportsFalse() {
        #expect(!HotkeyTap { _, _, _ in nil }.start())
    }

    @Test func ownKeysNeverReachTheShortcut() async throws {
        let tap = HotkeyTap { _, _, _ in nil }
        var actions: [HotkeyAction] = []
        tap.onAction = { actions.append($0) }
        tap.configure(shortcut: .key(keyCode: 96), mode: .toggle)

        #expect(tap.receive(.keyDown, try key(96, marked: true)) != nil)
        await waitForMainQueue()
        #expect(actions.isEmpty)
        #expect(tap.lastEventAt == nil)

        #expect(tap.receive(.keyDown, try key(96)) == nil)
        await waitForMainQueue()
        #expect(actions == [.start])
        #expect(tap.lastEventAt != nil)
    }

    @Test func whilePausedEveryKeyPassesAndNothingHappens() async throws {
        let tap = HotkeyTap { _, _, _ in nil }
        var actions: [HotkeyAction] = []
        tap.onAction = { actions.append($0) }
        tap.configure(shortcut: .key(keyCode: 96), mode: .toggle)
        tap.setPaused(true)
        // The settings page may change the shortcut meanwhile.
        #expect(tap.receive(.keyDown, try key(96)) != nil)
        #expect(tap.receive(.keyUp, try key(96, down: false)) != nil)
        tap.configure(shortcut: .key(keyCode: 97), mode: .toggle)
        #expect(tap.receive(.keyDown, try key(97)) != nil)
        await waitForMainQueue()
        #expect(actions.isEmpty)
        #expect(tap.lastEventAt != nil)

        // The key that was just chosen is still down: letting go of it must not start anything.
        tap.setPaused(false)
        #expect(tap.receive(.keyUp, try key(97, down: false)) != nil)
        await waitForMainQueue()
        #expect(actions.isEmpty)
        #expect(tap.receive(.keyDown, try key(97)) == nil)
        await waitForMainQueue()
        #expect(actions == [.start])
    }

    @Test func aModifierChosenWhilePausedDoesNotStartWhenLetGo() async throws {
        let tap = HotkeyTap { _, _, _ in nil }
        var actions: [HotkeyAction] = []
        tap.onAction = { actions.append($0) }
        tap.configure(shortcut: .key(keyCode: 96), mode: .toggle)
        func option(down: Bool) throws -> CGEvent {
            let e = try key(61)
            e.flags = CGEventFlags(rawValue: down ? 0x80040 : 0)
            return e
        }
        tap.setPaused(true)
        _ = tap.receive(.flagsChanged, try option(down: true))
        tap.configure(shortcut: .modifier(keyCode: 61), mode: .toggle)
        tap.setPaused(false)
        _ = tap.receive(.flagsChanged, try option(down: false))
        await waitForMainQueue()
        #expect(actions.isEmpty)
        _ = tap.receive(.flagsChanged, try option(down: true))
        _ = tap.receive(.flagsChanged, try option(down: false))
        await waitForMainQueue()
        #expect(actions == [.start])
    }

    @Test func escReachesAnOpenPanelEvenAfterTheShortcutChanges() async throws {
        let tap = HotkeyTap { _, _, _ in nil }
        var actions: [HotkeyAction] = []
        tap.onAction = { actions.append($0) }
        tap.setRecording(true)
        tap.setPanelOpen(true)
        tap.configure(shortcut: .key(keyCode: 96), mode: .toggle)
        #expect(tap.receive(.keyDown, try key(53)) != nil)
        #expect(tap.receive(.keyUp, try key(53, down: false)) != nil)
        await waitForMainQueue()
        #expect(actions.isEmpty)

        tap.setPanelOpen(false)
        #expect(tap.receive(.keyDown, try key(53)) == nil)
        await waitForMainQueue()
        #expect(actions == [.cancel])
    }

    @Test func leftAndRightOptionAreToldApart() async throws {
        let tap = HotkeyTap { _, _, _ in nil }
        var actions: [HotkeyAction] = []
        tap.onAction = { actions.append($0) }
        tap.configure(shortcut: .modifier(keyCode: 61), mode: .hold)
        let e = try key(58)
        e.flags = CGEventFlags(rawValue: 0x80020)
        _ = tap.receive(.flagsChanged, e)
        await waitForMainQueue()
        #expect(actions.isEmpty)

        let r = try key(61)
        r.flags = CGEventFlags(rawValue: 0x80040)
        _ = tap.receive(.flagsChanged, r)
        await waitForMainQueue()
        #expect(actions == [.start])
    }
}
