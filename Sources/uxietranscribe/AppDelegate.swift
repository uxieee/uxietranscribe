import AppKit
import Platform

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the meeting self-test too, which quits through here.
    var parts: AppParts?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The app is light everywhere, also on a Mac in dark mode: popovers, alerts, menus and the save window would
        // otherwise follow macOS. Before the first window or alert.
        NSApp.appearance = NSAppearance(named: .aqua)
        let recorder = Recorder(microphoneName: { [weak self] in self?.parts?.settings.value.microphoneName })
        let parts = AppParts(places: Places.chosen, recorder: recorder) { recorder.prepare(microphoneUID: $0) }
        self.parts = parts
        parts.start(listens: true)
    }

    /// Quit, from the panel or anywhere else. A recording that is running is saved first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Log out, restart and shut down say why. "Cancel" would stop them, so they are asked to wait. Everything else
        // is refused and asked again: waiting freezes the app when the request comes from a Swift task, because
        // nothing else on the main actor runs meanwhile.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isSystem = event?.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) != nil
        let waits = parts?.saveBeforeQuitting {
            if isSystem { sender.reply(toApplicationShouldTerminate: true) } else { sender.terminate(nil) }
        } ?? false
        guard waits else { return .terminateNow }
        return isSystem ? .terminateLater : .terminateCancel
    }
}

extension Places {
    /// The real place, unless `--data <folder>` names another.
    static var chosen: Places {
        LaunchArgument.value(after: "--data").map { .other(URL(filePath: $0)) } ?? .real
    }
}

enum LaunchArgument {
    static func value(after name: String) -> String? {
        let all = CommandLine.arguments
        guard let i = all.firstIndex(of: name), i + 1 < all.count else { return nil }
        return all[i + 1]
    }
}
