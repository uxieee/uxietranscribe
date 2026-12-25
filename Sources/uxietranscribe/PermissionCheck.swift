import AVFoundation
import AppKit
import Contracts
import Platform

/// `--permission-check`: proves which permissions really work, with someone following the steps in a small window.
/// `--permission-check-quick`: the same without the steps, for checking again after a rebuild.
/// `--permission-check-paste`: only pasting and the password field.
/// Prints yes or no for each check, never a key.
@MainActor final class PermissionCheck {
    private let tap = HotkeyTap()
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 520, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
    private let label = NSTextField(wrappingLabelWithString: "")
    private let plainField = NSTextField()
    private let passwordField = NSSecureTextField()
    private var actions = 0
    private var ownPasteArrived = false

    enum Kind: String {
        case full = "--permission-check"
        case quick = "--permission-check-quick"
        case paste = "--permission-check-paste"
    }

    func run(_ kind: Kind) async {
        showWindow()
        report("full access already given", Permissions.canPost())
        report("shortcut listener starts", tap.start())
        if Permissions.microphone() == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        report("microphone allowed", Permissions.microphone() == .authorized)

        if kind == .full, !Permissions.canPost() || !tap.start() {
            say("Turn on full access for uxietranscribe in System Settings, under System & App Protection Override.")
            Permissions.request()
            let allowed = await wait(seconds: 300) { Permissions.canPost() }
            report("full access given while running", allowed)
            report("shortcut listener starts without a relaunch", tap.start())
            bringToFront()
        }

        tap.onAction = { [weak self] _ in self?.actions += 1 }
        let own = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.cgEvent?.getIntegerValueField(.eventSourceUserData) == OwnKeys.marker {
                self?.ownPasteArrived = true
            }
            return event
        }

        switch kind {
        case .full:
            await ownPaste()
            clipboard()
            await shortcut("right Option", key: 61, "Press and let go of right Option.")
            await shortcut("fn", key: 63, "Press and let go of fn. If another dictation app starts, press Esc.")
            await otherApp()
            await passwordSteps()
        case .paste:
            await otherApp()
            await ownPaste()
            clipboard()
            await passwordSteps()
        case .quick:
            await ownPaste()
            clipboard()
            say("Press any key.")
            let from = Date()
            report("a real key event arrives", await wait(seconds: 30) { (tap.lastEventAt ?? .distantPast) > from })
        }
        if let own { NSEvent.removeMonitor(own) }
        NSApp.terminate(nil)
    }

    /// Whether macOS lets the app read the clipboard, which it must do to give it back. Prints nothing from it.
    private func clipboard() {
        let board = NSPasteboard.general
        let names = [0: "never asked", 1: "asks every time", 2: "always allowed", 3: "always refused"]
        say("If macOS asks about the clipboard, choose Allow.")
        print("clipboard access before reading: \(names[board.accessBehavior.rawValue] ?? "unknown")")
        let began = ContinuousClock.now
        let item = board.pasteboardItems?.first
        report("clipboard can be read", item?.types.first.flatMap { item?.data(forType: $0) } != nil)
        // A long wait here means macOS showed a question.
        print("reading took \(Int(began.duration(to: .now) / .milliseconds(1))) ms")
        print("clipboard access after reading: \(names[board.accessBehavior.rawValue] ?? "unknown")")
    }

    /// ⌘V only reaches this window if it is really in front, so that is checked first.
    private func ownPaste() async {
        bringToFront()
        window.makeFirstResponder(plainField)
        say("Click in the normal field below.")
        report("this window is in front", await wait(seconds: 30) { NSApp.isActive && window.isKeyWindow })
        window.makeFirstResponder(plainField)
        try? await Task.sleep(for: .milliseconds(500))
        plainField.stringValue = ""
        let actionsBefore = actions
        OwnKeys.sendPaste()
        report("own ⌘V arrives in this window", await wait(seconds: 3) { ownPasteArrived })
        report("the copied word appears in the field", await wait(seconds: 1) { !plainField.stringValue.isEmpty })
        report("own ⌘V is ignored by the shortcut", actions == actionsBefore)
        plainField.stringValue = ""
    }

    private func otherApp() async {
        say("Copy any word. A new TextEdit document of this check opens, and the word should appear in it by itself.")
        try? await Task.sleep(for: .seconds(6))
        // A document of its own, never one that is being worked on.
        let folder = URL.temporaryDirectory.appending(path: "uxietranscribe-permission-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let other = await OtherApp.open(in: folder)
        try? await Task.sleep(for: .seconds(1))
        let ready = other != nil && OtherApp.isInFront
        if ready { OwnKeys.sendPaste() }
        report("⌘V sent to TextEdit (did the word appear?)", ready)
        try? await Task.sleep(for: .seconds(2))
        await shortcut("right Option in another app", key: 61, "Stay in TextEdit. Press and let go of right Option.")
        other?.close()
    }

    private func passwordSteps() async {
        bringToFront()
        say("Click in the password field below.")
        _ = await wait(seconds: 30) { NSApp.isActive && window.isKeyWindow }
        window.makeFirstResponder(passwordField)
        try? await Task.sleep(for: .seconds(1))
        report("password field turns on secure input", Permissions.secureInputActive())
        await shortcut("right Option in a password field", key: 61, "In the password field: press and let go of right Option.")
        await shortcut("F5 in a password field", .key(keyCode: 96), "In the password field: press F5, holding fn if you need to.")
    }

    private func shortcut(_ name: String, key: UInt16, _ instruction: String) async {
        await shortcut(name, .modifier(keyCode: key), instruction)
    }

    private func shortcut(_ name: String, _ shortcut: Shortcut, _ instruction: String) async {
        tap.configure(shortcut: shortcut, mode: .toggle)
        let before = actions
        say(instruction)
        report("\(name) arrives", await wait(seconds: 45) { actions > before })
        try? await Task.sleep(for: .seconds(1))
    }

    private func wait(seconds: Double, until done: () -> Bool) async -> Bool {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return done()
    }

    private func report(_ check: String, _ ok: Bool) {
        print("\(check): \(ok ? "yes" : "NO")")
        fflush(stdout)
    }

    private func say(_ text: String) { label.stringValue = text }

    private func bringToFront() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    private func showWindow() {
        plainField.placeholderString = "Normal field"
        passwordField.placeholderString = "Password field"
        label.font = .systemFont(ofSize: 15)
        let stack = NSStackView(views: [label, plainField, passwordField])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        for field in [plainField, passwordField] {
            field.widthAnchor.constraint(equalToConstant: 480).isActive = true
        }
        window.title = "Permission check"
        window.contentView = stack
        window.level = .floating
        window.center()
        bringToFront()
    }
}
