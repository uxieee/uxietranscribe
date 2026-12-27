import AppKit

/// macOS' own windows for opening and saving files follow the Mac's look. The app keeps its windows light and forces
/// that look on itself, which a file window would take over.
@MainActor enum SystemLook {
    /// macOS tells every app this when the Mac changes between light and dark.
    static let changed = Notification.Name("AppleInterfaceThemeChangedNotification")

    /// The Mac's setting: asked of the app, the answer would be the look forced on it.
    static var style: String? { UserDefaults.standard.string(forKey: "AppleInterfaceStyle") }

    /// Gives the panel the Mac's look now and at every change, until the token is removed from `center`.
    static func follow(
        _ panel: NSSavePanel, style: @escaping @MainActor () -> String? = { SystemLook.style },
        center: NotificationCenter = DistributedNotificationCenter.default()
    ) -> any NSObjectProtocol {
        let dress: @MainActor () -> Void = { [weak panel] in
            panel?.appearance = NSAppearance(named: style() == "Dark" ? .darkAqua : .aqua)
        }
        dress()
        return center.addObserver(forName: changed, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { dress() }
        }
    }

    typealias Show = @MainActor (NSSavePanel, @escaping (NSApplication.ModalResponse) -> Void) -> Void

    /// As a sheet on the window that has the keyboard, or by itself without one.
    static let onScreen: Show = { panel, done in
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: done)
        } else {
            panel.begin(completionHandler: done)
        }
    }

    static func present(_ panel: NSSavePanel, show: Show = onScreen, chosen: @escaping @MainActor () -> Void) {
        let center = DistributedNotificationCenter.default()
        let token = follow(panel, center: center)
        let done: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated {
                center.removeObserver(token)
                if response == .OK { chosen() }
            }
        }
        show(panel, done)
    }
}
