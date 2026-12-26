import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// Every field for a name takes the keyboard as it opens, with what is in it selected, and keeps no hold on it.
@MainActor @Suite(.timeLimit(.minutes(5)), .serialized) struct NameFieldKeyboardTests {
    /// A window far off the screen, where another control could have had the keyboard.
    private func window(_ view: some View, _ size: CGSize) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: -6_000, y: 200, width: size.width, height: size.height), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        return window
    }

    private func field(_ window: NSWindow?) -> String? {
        guard let text = window?.firstResponder as? NSTextView else { return nil }
        return text.string
    }

    @Test func aPersonBeingRenamedInSettingsHasTheKeyboard() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let model = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(["Anna"])))
        model.load()
        let window = window(SpeakersSettings(model: model, settings: settings), CGSize(width: 600, height: 500))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        model.startRenaming(try #require(model.people.first))
        await eventually { field(window) != nil }
        #expect(field(window) == "Anna", "\(String(describing: window.firstResponder))")
    }

    @Test func theNameFieldUnderASpeakerHasTheKeyboard() async throws {
        let model = SpeakersModel(SpeakerActions())
        model.typed = "Ben"
        let window = window(NameField(model: model), CGSize(width: 250, height: 200))
        defer { window.close() }
        await eventually { field(window) != nil }
        #expect(field(window) == "Ben", "\(String(describing: window.firstResponder))")
    }

    /// Another control that has the keyboard and, while `keeps` is set, won't give it up.
    private final class Stubborn: NSView {
        var keeps = true
        override var acceptsFirstResponder: Bool { true }
        override func resignFirstResponder() -> Bool { !keeps }
    }

    /// Ten tries are over in half a second. A field kept from the keyboard for longer than that, as on a stalled Mac,
    /// still gets it.
    @Test func aFieldKeepsAskingUntilItHasTheKeyboard() async throws {
        let model = SpeakersModel(SpeakerActions())
        model.typed = "Ben"
        let window = window(Color.clear, CGSize(width: 250, height: 200))
        defer { window.close() }
        let stubborn = Stubborn(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        try #require(window.contentView).addSubview(stubborn)
        try #require(window.makeFirstResponder(stubborn))

        let host = NSHostingView(rootView: NameField(model: model))
        host.frame = CGRect(x: 0, y: 20, width: 250, height: 180)
        try #require(window.contentView).addSubview(host)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(window.firstResponder === stubborn, "it couldn't take it yet")
        stubborn.keeps = false
        await eventually { field(window) != nil }
        #expect(field(window) == "Ben", "\(String(describing: window.firstResponder))")
    }

    /// Asking for the keyboard again and again took back what a Tab had just moved on.
    @Test func aTabRightAfterTheFieldOpensIsNotUndone() async throws {
        let model = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(["Anna"])))
        model.load()
        model.typed = "Ben"
        let window = window(NameField(model: model), CGSize(width: 250, height: 250))
        defer { window.close() }
        await eventually { field(window) != nil }
        try #require(field(window) == "Ben")
        // As soon as the field has it, well inside half a second.
        try await Task.sleep(for: .milliseconds(120))
        window.sendEvent(
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                    isARepeat: false, keyCode: 48)))
        try await Task.sleep(for: .milliseconds(20))

        try #require(field(window) == nil, "Tab moved nowhere")
        try await Task.sleep(for: .milliseconds(700))
        #expect(field(window) == nil)
    }
}
