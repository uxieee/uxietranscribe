import AppKit
import SwiftUI

/// The borderless window of the app's own over the screen the app's window is on. The other display stays as it is,
/// and another app and the pills come over it as usual. The menu bar and the Dock are hidden only while it is up and
/// the app is in front, and every way out gives them and the pointer back.
@MainActor final class FullScreen {
    /// What is asked of macOS. Tests stand in for it.
    struct System {
        /// The frame of the screen the window is on.
        var screen: (NSWindow) -> CGRect?
        var screens: () -> [CGRect]
        var isActive: () -> Bool
        var activate: () -> Void
        var setOptions: (NSApplication.PresentationOptions) -> Void
        var showPointer: () -> Void
        var present: (NSWindow) -> Void
        var isOnActiveSpace: (NSWindow) -> Bool
        var app: NotificationCenter
        var workspace: NotificationCenter
        var distributed: NotificationCenter

        static var mac: System {
            System(
                screen: { ($0.screen ?? NSScreen.main)?.frame }, screens: { NSScreen.screens.map(\.frame) },
                isActive: { NSApp.isActive }, activate: { NSApp.activate() },
                setOptions: { NSApp.presentationOptions = $0 },
                showPointer: { NSCursor.setHiddenUntilMouseMoves(false) }, present: { $0.makeKeyAndOrderFront(nil) },
                isOnActiveSpace: { $0.isOnActiveSpace }, app: .default,
                workspace: NSWorkspace.shared.notificationCenter, distributed: DistributedNotificationCenter.default())
        }
    }

    /// macOS says this to every app when the screen locks.
    static let screenLocked = Notification.Name("com.apple.screenIsLocked")

    private let system: System
    private(set) var window: NSWindow?
    var isUp: Bool { window != nil }
    /// Told when it closes, by whichever way.
    var closed: () -> Void = {}
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []

    init(system: System = .mac) { self.system = system }

    /// - Parameter key: A key pressed in the window, by its code. False leaves it to macOS; Escape always closes.
    func open(_ content: some View, over apps: NSWindow, key: @escaping (UInt16) -> Bool = { _ in false }) {
        guard window == nil, let frame = system.screen(apps) else { return }
        let window = Window(frame: frame)
        // The pages' ring, which here only Tab turns on: the arrows move in the film.
        window.ring.arrowsTurnItOn = false
        let hosting = NSHostingView(rootView: Ringed(ring: window.ring, content: content.environment(window.ring)))
        // The window is the screen's size, whatever is in it.
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setFrame(frame, display: false)
        window.cancel = { [weak self] in self?.close() }
        window.key = key
        self.window = window
        watch(system.app, NSApplication.didResignActiveNotification) { $0.apply() }
        watch(system.app, NSApplication.didBecomeActiveNotification) { $0.apply() }
        watch(system.app, NSApplication.willTerminateNotification) { $0.close() }
        watch(system.app, NSApplication.didChangeScreenParametersNotification) {
            if !$0.system.screens().contains(frame) { $0.close() }
        }
        // A swipe on the other display is a change of Space too, and no reason to go.
        watch(system.workspace, NSWorkspace.activeSpaceDidChangeNotification) {
            if let up = $0.window, !$0.system.isOnActiveSpace(up) { $0.close() }
        }
        watch(system.workspace, NSWorkspace.sessionDidResignActiveNotification) { $0.close() }
        watch(system.distributed, Self.screenLocked) { $0.close() }
        watch(.default, NSWindow.willCloseNotification, of: apps) { $0.close() }
        if !system.isActive() { system.activate() }
        system.present(window)
        apply()
    }

    func close() {
        guard let window else { return }
        self.window = nil
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
        apply()
        system.showPointer()
        window.orderOut(nil)
        window.contentView = nil
        closed()
    }

    /// The one place that says what is hidden, from how things stand.
    private func apply() {
        system.setOptions(isUp && system.isActive() ? [.hideDock, .hideMenuBar] : [])
    }

    private func watch(
        _ center: NotificationCenter, _ name: Notification.Name, of object: AnyObject? = nil,
        _ then: @escaping @MainActor (FullScreen) -> Void
    ) {
        let observer = center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { if let self { then(self) } }
        }
        observers.append((center, observer))
    }

    private final class Window: RingWindow {
        var cancel: () -> Void = {}
        var key: (UInt16) -> Bool = { _ in false }

        init(frame: CGRect) {
            super.init(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            isReleasedWhenClosed = false
            animationBehavior = .none
            backgroundColor = .black
            // Another app comes over it as over any window.
            level = .normal
        }

        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
        override func cancelOperation(_ sender: Any?) { cancel() }
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 53 { return cancel() }
            if !event.modifierFlags.isDisjoint(with: [.command, .control, .option]) || !key(event.keyCode) {
                super.keyDown(with: event)
            }
        }
    }
}
