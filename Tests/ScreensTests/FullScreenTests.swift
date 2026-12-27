import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// The window over one screen, and what is asked of macOS for it. macOS is stood in for throughout: nothing here
/// hides a menu bar, and the window stands far off every screen.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct FullScreenTests {
    @MainActor final class Mac {
        var options: [NSApplication.PresentationOptions] = []
        var isActive = true
        var activated = 0
        var pointerShown = 0
        /// The screen the app's window is on; nil once it is unplugged.
        var screen: CGRect? = CGRect(x: -20_000, y: 200, width: 1_440, height: 900)
        /// Whether the window is on the Space being looked at.
        var isOnItsSpace = true
        let app = NotificationCenter()
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()

        var system: FullScreen.System {
            FullScreen.System(
                screen: { [self] _ in screen }, screens: { [self] in screen.map { [$0] } ?? [] },
                isActive: { [self] in isActive }, activate: { [self] in activated += 1 },
                setOptions: { [self] in options.append($0) }, showPointer: { [self] in pointerShown += 1 },
                present: { $0.orderFrontRegardless() }, isOnActiveSpace: { [self] _ in isOnItsSpace }, app: app,
                workspace: workspace, distributed: distributed)
        }

        var inForce: NSApplication.PresentationOptions { options.last ?? [] }
    }

    static let hidden: NSApplication.PresentationOptions = [.hideDock, .hideMenuBar]

    private func opened(_ mac: Mac) -> (FullScreen, NSWindow) {
        let screen = FullScreen(system: mac.system)
        let apps = NSWindow(
            contentRect: CGRect(x: -20_000, y: 200, width: 400, height: 300), styleMask: .borderless, backing: .buffered,
            defer: true)
        apps.isReleasedWhenClosed = false
        screen.open(Text("Made up"), over: apps)
        return (screen, apps)
    }

    @Test func itCoversTheScreenOfTheAppsWindow() throws {
        let mac = Mac()
        let (full, _) = opened(mac)
        defer { full.close() }
        #expect(full.isUp)
        let window = try #require(full.window)
        #expect(window.frame == mac.screen)
        #expect(window.styleMask == .borderless)
        // Another app and the pills come over it as usual.
        #expect(window.level == .normal)
        #expect(window.canBecomeKey)
        #expect(window.isVisible)
    }

    @Test func theMenuBarAndDockAreHiddenOnlyWhileTheAppIsInFront() {
        let mac = Mac()
        let (full, _) = opened(mac)
        #expect(mac.inForce == Self.hidden)
        mac.isActive = false
        mac.app.post(name: NSApplication.didResignActiveNotification, object: nil)
        #expect(mac.inForce == [])
        #expect(full.isUp, "another app comes over it; the film stays up")
        mac.isActive = true
        mac.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(mac.inForce == Self.hidden)
        full.close()
        #expect(mac.inForce == [])
        // Nothing asks for them again once it is closed.
        mac.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(mac.inForce == [])
    }

    @Test func anAppThatIsNotInFrontIsBroughtThereFirst() {
        let mac = Mac()
        mac.isActive = false
        let (full, _) = opened(mac)
        defer { full.close() }
        #expect(mac.activated == 1)
        #expect(mac.inForce == [])
        mac.isActive = true
        mac.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(mac.inForce == Self.hidden)
    }

    @Test(arguments: ["closed", "escape", "the app's window closed", "quit", "the screen unplugged", "another space", "locked"])
    func everyWayOutGivesEverythingBack(_ way: String) throws {
        let mac = Mac()
        let (full, apps) = opened(mac)
        let window = try #require(full.window)
        #expect(mac.inForce == Self.hidden)
        switch way {
        case "closed": full.close()
        case "escape": window.cancelOperation(nil)
        case "the app's window closed": NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: apps)
        case "quit": mac.app.post(name: NSApplication.willTerminateNotification, object: nil)
        case "the screen unplugged":
            mac.screen = nil
            mac.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        case "another space":
            mac.isOnItsSpace = false
            mac.workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        default: mac.distributed.post(name: FullScreen.screenLocked, object: nil)
        }
        #expect(!full.isUp)
        #expect(full.window == nil)
        #expect(!window.isVisible)
        #expect(mac.inForce == [])
        #expect(mac.pointerShown > 0)
    }

    @Test func aChangeThatLeavesItsScreenAndSpaceKeepsItUp() {
        let mac = Mac()
        let (full, _) = opened(mac)
        defer { full.close() }
        mac.app.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        // A swipe on the other display.
        mac.workspace.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        #expect(full.isUp)
    }

    /// The arrows move in the film, so they bring no ring, which would then hold the bar up. Tab brings it.
    @Test func onlyTabBringsTheRing() throws {
        let (full, _) = opened(Mac())
        defer { full.close() }
        let window = try #require(full.window as? RingWindow)
        func press(_ code: UInt16, _ characters: String) throws {
            window.sendEvent(
                try #require(
                    NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: window.windowNumber, context: nil, characters: characters,
                        charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        try press(124, "\u{F703}")
        try press(123, "\u{F702}")
        #expect(!window.ring.shows)
        try press(48, "\t")
        #expect(window.ring.shows)
    }

    @Test func thereIsOnePlaceThatSetsWhatIsHidden() throws {
        let source = try NoticeTests.source("Sources/Screens/Window/FullScreen.swift")
        #expect(source.components(separatedBy: "system.setOptions(").count - 1 == 1)
        #expect(source.components(separatedBy: "presentationOptions = ").count - 1 == 1)
    }

    /// The display doesn't sleep while a film plays; macOS leaves this off unless it is asked for.
    @Test func thePlayerKeepsTheDisplayAwake() {
        #expect(MeetingPlayer().player.preventsDisplaySleepDuringVideoPlayback)
    }
}
