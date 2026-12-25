import AppKit
import SwiftUI
import Testing

@testable import Screens

/// Five faults of the look that nothing else noticed.
@MainActor @Suite(.timeLimit(.minutes(5)), .serialized) struct NoticeTests {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func source(_ path: String) throws -> String {
        try String(contentsOf: root.appending(path: path), encoding: .utf8)
    }

    private func window(_ view: some View) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: -6_000, y: 200, width: 300, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        return window
    }

    private struct Probe: View {
        @Environment(\.isFocusEffectEnabled) private var isRinged
        let say: (Bool) -> Void

        var body: some View { Color.clear.onChange(of: isRinged, initial: true) { say(isRinged) } }
    }

    @Test func aWindowsContentHasNoRingFromTheStart() async {
        let ring = KeyRing()
        var said: [Bool] = []
        let window = window(Ringed(ring: ring, content: Probe { said.append($0) }))
        defer { window.close() }
        await eventually { !said.isEmpty }
        #expect(said == [false])
        ring.pass(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: "\u{F701}", charactersIgnoringModifiers: "\u{F701}", isARepeat: false,
                keyCode: 125)!, in: window
        ) { _ in }
        await eventually { said.count > 1 }
        #expect(said == [false, true])
    }

    /// macOS gives no way to ask a view for its pointer, so this reads the one place the hand is set.
    @Test func theOnePlaceThatSetsTheHandSetsIt() throws {
        let source = try Self.source("Sources/Screens/Parts/Clickable.swift")
        #expect(source.contains("pointerStyle(isOn && isEnabled ? .link : nil)"))
    }

    /// As when macOS is set to always show its bars: a page's bar goes back to the thin one.
    @Test func aPageTakesTheThinBarBackFromMacOS() async throws {
        let window = window(ScrollView { Group { Color.clear.frame(height: 900) }.thinScrollBars() })
        defer { window.close() }
        func scroll(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroll).first
        }
        // In a busy test process the scroll view can take a moment to be there.
        await eventually { window.contentView.flatMap(scroll) != nil }
        try await Task.sleep(for: .milliseconds(300))
        let page = try #require(window.contentView.flatMap(scroll))
        page.scrollerStyle = .legacy
        NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
        await eventually { page.scrollerStyle == .overlay }
        #expect(page.scrollerStyle == .overlay)
    }

    /// Where macOS always shows its bars, the rows must still be as wide as their list.
    @Test func aLongListIsAsWideAsItsRoomWithMacOSsBarsAlwaysShown() async throws {
        let method = try #require(class_getClassMethod(NSScroller.self, #selector(getter: NSScroller.preferredScrollerStyle)))
        let legacy: @convention(block) (AnyObject) -> Int = { _ in NSScroller.Style.legacy.rawValue }
        let real = method_setImplementation(method, imp_implementationWithBlock(legacy))
        defer { method_setImplementation(method, real) }
        let window = window(
            ScrollView {
                Group { LazyVStack(spacing: 0) { ForEach(0..<60, id: \.self) { Color.ink.opacity(0.1).frame(height: 40).id($0) } } }
                    .thinScrollBars()
            }
            .frame(width: 224, height: 300))
        defer { window.close() }
        func scroll(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroll).first
        }
        await eventually { window.contentView.flatMap(scroll) != nil }
        try await Task.sleep(for: .milliseconds(600))
        let list = try #require(window.contentView.flatMap(scroll))
        let content = try #require(list.documentView)
        #expect(content.frame.width == list.contentView.bounds.width, "\(content.frame.width) in \(list.contentView.bounds.width)")
    }

    /// The app's own line: a test process has none of it.
    @Test func theAppTakesTheLightLookAsItStarts() throws {
        let source = try Self.source("Sources/uxietranscribe/AppDelegate.swift")
        #expect(source.contains("NSApp.appearance = NSAppearance(named: .aqua)"))
    }

    @Test func aListRowIsAsHighAsTheMockups() {
        struct Row: View {
            @Namespace var marker
            var body: some View {
                ListRow(title: "Made-up", detail: "Today 14:02", isChosen: true, marker: marker, action: {}).frame(width: 220)
            }
        }
        #expect(NSHostingView(rootView: Row()).fittingSize.height == 59)
    }
}
