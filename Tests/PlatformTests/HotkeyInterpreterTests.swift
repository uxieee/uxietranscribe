import Contracts
import Testing

@testable import Platform

private let fn: UInt16 = 63
private let rightOption: UInt16 = 61
private let leftShift: UInt16 = 56
private let arrow: UInt16 = 123
private let letterA: UInt16 = 0
private let escape: UInt16 = 53
private let f5: UInt16 = 96
private let space: UInt16 = 49
private let control: UInt64 = 0x40000
private let command: UInt64 = 0x100000
private let option: UInt64 = 0x80000

@Suite struct HotkeyInterpreterTests {
    private func make(_ shortcut: Shortcut = .modifier(keyCode: fn), _ mode: RecordingMode = .toggle) -> HotkeyInterpreter {
        HotkeyInterpreter(shortcut: shortcut, mode: mode)
    }

    /// Sends one event and checks both answers.
    private func send(
        _ e: KeyInput, at t: Double = 0, to h: inout HotkeyInterpreter, _ action: HotkeyAction?, swallow: Bool,
        _ location: SourceLocation = #_sourceLocation
    ) {
        let r = h.handle(e, at: t)
        #expect(r.action == action, sourceLocation: location)
        #expect(r.swallow == swallow, sourceLocation: location)
    }

    // MARK: Lone modifier, toggle

    @Test(arguments: [fn, rightOption]) func toggleModifierActsOnRelease(key: UInt16) {
        var h = make(.modifier(keyCode: key))
        send(.flags(keyCode: key, down: true), to: &h, nil, swallow: false)
        send(.flags(keyCode: key, down: false), to: &h, .start, swallow: false)
        h.isRecording = true
        send(.flags(keyCode: key, down: true), to: &h, nil, swallow: false)
        send(.flags(keyCode: key, down: false), to: &h, .stop, swallow: false)
    }

    @Test func toggleModifierWithAnArrowDoesNothing() {
        var h = make()
        send(.flags(keyCode: fn, down: true), to: &h, nil, swallow: false)
        send(.keyDown(arrow, modifiers: 0, isRepeat: false), to: &h, nil, swallow: false)
        send(.keyUp(arrow), to: &h, nil, swallow: false)
        send(.flags(keyCode: fn, down: false), to: &h, nil, swallow: false)
    }

    @Test func toggleModifierWithAnotherModifierDoesNothing() {
        var h = make()
        send(.flags(keyCode: fn, down: true), to: &h, nil, swallow: false)
        send(.flags(keyCode: leftShift, down: true), to: &h, nil, swallow: false)
        send(.flags(keyCode: leftShift, down: false), to: &h, nil, swallow: false)
        send(.flags(keyCode: fn, down: false), to: &h, nil, swallow: false)
    }

    // MARK: Lone modifier, hold

    @Test func holdModifierStartsOnPressAndStopsOnRelease() {
        var h = make(.modifier(keyCode: fn), .hold)
        send(.flags(keyCode: fn, down: true), at: 10, to: &h, .start, swallow: false)
        send(.flags(keyCode: fn, down: false), at: 10.3, to: &h, .stop, swallow: false)
    }

    @Test func holdReleasedTooSoonIsDiscarded() {
        var h = make(.modifier(keyCode: fn), .hold)
        send(.flags(keyCode: fn, down: true), at: 10, to: &h, .start, swallow: false)
        send(.flags(keyCode: fn, down: false), at: 10.29, to: &h, .discard, swallow: false)
    }

    @Test func holdWithAnotherKeyIsDiscardedOnce() {
        var h = make(.modifier(keyCode: fn), .hold)
        send(.flags(keyCode: fn, down: true), at: 10, to: &h, .start, swallow: false)
        h.isRecording = true
        send(.keyDown(letterA, modifiers: 0, isRepeat: false), at: 11, to: &h, .discard, swallow: false)
        send(.keyDown(arrow, modifiers: 0, isRepeat: false), at: 11.1, to: &h, nil, swallow: false)
        send(.flags(keyCode: fn, down: false), at: 12, to: &h, nil, swallow: false)
    }

    // MARK: Function key and combination

    @Test(arguments: [(Shortcut.key(keyCode: f5), f5, UInt64(0)), (.combo(keyCode: space, modifiers: control), space, control)])
    func toggleKeyActsOnPressAndIsSwallowed(shortcut: Shortcut, key: UInt16, modifiers: UInt64) {
        var h = make(shortcut)
        send(.keyDown(key, modifiers: modifiers, isRepeat: false), to: &h, .start, swallow: true)
        h.isRecording = true
        send(.keyDown(key, modifiers: modifiers, isRepeat: true), to: &h, nil, swallow: true)
        send(.keyUp(key), to: &h, nil, swallow: true)
        send(.keyDown(key, modifiers: modifiers, isRepeat: false), to: &h, .stop, swallow: true)
        send(.keyUp(key), to: &h, nil, swallow: true)
    }

    @Test(arguments: [(Shortcut.key(keyCode: f5), f5, UInt64(0)), (.combo(keyCode: space, modifiers: control), space, control)])
    func holdKeyStartsOnPressStopsOnReleaseAndIsSwallowed(shortcut: Shortcut, key: UInt16, modifiers: UInt64) {
        var h = make(shortcut, .hold)
        send(.keyDown(key, modifiers: modifiers, isRepeat: false), at: 1, to: &h, .start, swallow: true)
        send(.keyDown(key, modifiers: modifiers, isRepeat: true), at: 1.5, to: &h, nil, swallow: true)
        send(.keyUp(key), at: 2, to: &h, .stop, swallow: true)
    }

    @Test func holdCombinationEndsOnlyWhenItsKeyIsReleased() {
        var h = make(.combo(keyCode: space, modifiers: control), .hold)
        send(.flags(keyCode: 59, down: true), at: 0, to: &h, nil, swallow: false)
        send(.keyDown(space, modifiers: control, isRepeat: false), at: 1, to: &h, .start, swallow: true)
        send(.flags(keyCode: 59, down: false), at: 2, to: &h, nil, swallow: false)
        send(.keyUp(space), at: 2.1, to: &h, .stop, swallow: true)
    }

    @Test func theSameKeyWithOtherModifiersIsLeftAlone() {
        var h = make(.combo(keyCode: space, modifiers: control))
        for m in [0, command, control | command] {
            send(.keyDown(space, modifiers: m, isRepeat: false), to: &h, nil, swallow: false)
            send(.keyUp(space), to: &h, nil, swallow: false)
        }
        var f = make(.key(keyCode: f5))
        send(.keyDown(f5, modifiers: command, isRepeat: false), to: &f, nil, swallow: false)
    }

    @Test func flagsThatAreNotModifierKeysAreIgnored() {
        // macOS adds the fn flag (0x800000) to function keys, plus bits that say which side a key is on.
        var h = make(.key(keyCode: f5))
        send(.keyDown(f5, modifiers: 0x800100, isRepeat: false), to: &h, .start, swallow: true)
        var c = make(.combo(keyCode: space, modifiers: control))
        send(.keyDown(space, modifiers: control | 0x101, isRepeat: false), to: &c, .start, swallow: true)
    }

    // MARK: Esc

    @Test func escWhileRecordingCancelsAndIsSwallowed() {
        var h = make()
        h.isRecording = true
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, .cancel, swallow: true)
        send(.keyDown(escape, modifiers: 0, isRepeat: true), to: &h, nil, swallow: true)
        send(.keyUp(escape), to: &h, nil, swallow: true)
    }

    @Test func escWhenIdleIsLeftAlone() {
        var h = make()
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, nil, swallow: false)
        send(.keyUp(escape), to: &h, nil, swallow: false)
    }

    @Test func escIsSwallowedOnlyOnceEvenIfTheAppNeverAnswers() {
        var h = make()
        h.isRecording = true
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, .cancel, swallow: true)
        send(.keyUp(escape), to: &h, nil, swallow: true)
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, nil, swallow: false)
        send(.keyUp(escape), to: &h, nil, swallow: false)
    }

    @Test func escWithCommandAndOptionStillOpensForceQuit() {
        var h = make()
        h.isRecording = true
        send(.keyDown(escape, modifiers: command | option, isRepeat: false), to: &h, nil, swallow: false)
    }

    @Test func escWhileHoldingAModifierCancelsAndIsSwallowed() {
        var h = make(.modifier(keyCode: rightOption), .hold)
        send(.flags(keyCode: rightOption, down: true), at: 1, to: &h, .start, swallow: false)
        h.isRecording = true
        send(.keyDown(escape, modifiers: option, isRepeat: false), at: 2, to: &h, .cancel, swallow: true)
        send(.keyUp(escape), at: 2.1, to: &h, nil, swallow: true)
        send(.flags(keyCode: rightOption, down: false), at: 3, to: &h, nil, swallow: false)
    }

    @Test func escWithThePanelOpenIsLeftToThePanelAndCancelsNothing() {
        var h = make()
        h.isRecording = true
        h.isPanelOpen = true
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, nil, swallow: false)
        send(.keyUp(escape), to: &h, nil, swallow: false)
        #expect(h.isRecording)
        // Once the panel is closed, Esc cancels again.
        h.isPanelOpen = false
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, .cancel, swallow: true)
    }

    @Test func escWithThePanelOpenDoesNotCancelAHold() {
        var h = make(.modifier(keyCode: rightOption), .hold)
        send(.flags(keyCode: rightOption, down: true), at: 1, to: &h, .start, swallow: false)
        h.isRecording = true
        h.isPanelOpen = true
        send(.keyDown(escape, modifiers: option, isRepeat: false), at: 2, to: &h, nil, swallow: false)
        send(.keyUp(escape), at: 2.1, to: &h, nil, swallow: false)
        send(.flags(keyCode: rightOption, down: false), at: 3, to: &h, .stop, swallow: false)
    }

    @Test(arguments: [RecordingMode.toggle, .hold]) func anEscHeldAfterClosingThePanelCancelsNothing(mode: RecordingMode) {
        var h = make(.modifier(keyCode: rightOption), mode)
        if mode == .hold { send(.flags(keyCode: rightOption, down: true), at: 1, to: &h, .start, swallow: false) }
        h.isRecording = true
        h.isPanelOpen = true
        send(.keyDown(escape, modifiers: 0, isRepeat: false), at: 2, to: &h, nil, swallow: false)
        h.isPanelOpen = false
        // Its repeats belong to the panel it closed, so the app behind doesn't get them either.
        send(.keyDown(escape, modifiers: 0, isRepeat: true), at: 2.5, to: &h, nil, swallow: true)
        send(.keyDown(escape, modifiers: 0, isRepeat: true), at: 2.6, to: &h, nil, swallow: true)
        send(.keyUp(escape), at: 2.7, to: &h, nil, swallow: false)
        // A new press cancels.
        send(.keyDown(escape, modifiers: 0, isRepeat: false), at: 3, to: &h, .cancel, swallow: true)
    }

    @Test func aKeyThatWasLetThroughDoesNothingNewWhenItRepeats() {
        var h = make()
        send(.keyDown(escape, modifiers: 0, isRepeat: false), to: &h, nil, swallow: false)
        h.isRecording = true
        send(.keyDown(escape, modifiers: 0, isRepeat: true), to: &h, nil, swallow: false)

        var hold = make(.modifier(keyCode: rightOption), .hold)
        send(.keyDown(letterA, modifiers: 0, isRepeat: false), at: 0.9, to: &hold, nil, swallow: false)
        send(.flags(keyCode: rightOption, down: true), at: 1, to: &hold, .start, swallow: false)
        send(.keyDown(letterA, modifiers: option, isRepeat: true), at: 1.5, to: &hold, nil, swallow: false)

        var combination = make(.combo(keyCode: space, modifiers: control), .toggle)
        send(.keyDown(space, modifiers: 0, isRepeat: false), to: &combination, nil, swallow: false)
        send(.keyDown(space, modifiers: control, isRepeat: true), to: &combination, nil, swallow: false)
    }

    // MARK: Events missed while macOS had the tap switched off

    @Test func aReleaseThatWasMissedEndsTheHold() {
        var h = make(.modifier(keyCode: fn), .hold)
        send(.flags(keyCode: fn, down: true), at: 1, to: &h, .start, swallow: false)
        #expect(h.releaseMissed(at: 3) == .stop)
        #expect(h.releaseMissed(at: 4) == nil)
    }

    @Test func aReleaseThatWasMissedNeverStartsAToggle() {
        var h = make()
        send(.flags(keyCode: fn, down: true), to: &h, nil, swallow: false)
        #expect(h.releaseMissed(at: 1) == nil)
        send(.flags(keyCode: fn, down: false), at: 2, to: &h, nil, swallow: false)
    }
}
