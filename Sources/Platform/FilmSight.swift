import AppKit
import Contracts
import ScreenCaptureKit

/// What can be filmed just now. Windows' titles are in it: it is held for the screen only, and never logged or stored.
public struct FilmSight: Sendable {
    public var screens: [FilmScreen]
    public var apps: [FilmApp]
    /// Each app's identifier, by its number in `apps`.
    public var identifiers: [Int32: String]
    /// The screen the pointer is on.
    public var underPointer: UInt32?

    public init(
        screens: [FilmScreen] = [], apps: [FilmApp] = [], identifiers: [Int32: String] = [:],
        underPointer: UInt32? = nil
    ) {
        self.screens = screens
        self.apps = apps
        self.identifiers = identifiers
        self.underPointer = underPointer
    }

    /// The open windows of the app with this identifier.
    public func windows(of identifier: String) -> [FilmWindow] {
        apps.filter { identifiers[$0.id] == identifier }.flatMap(\.windows)
    }

    /// The app a window is of, where macOS names it.
    public func app(of window: UInt32) -> FilmedApp? {
        guard let app = apps.first(where: { $0.windows.contains { $0.id == window } }), let id = identifiers[app.id]
        else { return nil }
        return FilmedApp(id: id, name: app.name)
    }

    /// Nothing where macOS doesn't allow the screen to be seen: asking it then would put up its question.
    @MainActor public static func now() async -> FilmSight {
        guard CGPreflightScreenCaptureAccess(),
            let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        else { return FilmSight() }
        let screens = NSScreen.screens.compactMap { screen in
            screen.number.map {
                FilmScreen(id: $0, name: screen.localizedName, isBuiltIn: CGDisplayIsBuiltin($0) != 0)
            }
        }
        let seen = content.windows.compactMap { window -> SeenWindow? in
            guard let app = window.owningApplication else { return nil }
            return SeenWindow(
                id: window.windowID, title: window.title ?? "", app: app.processID, appName: app.applicationName,
                identifier: app.bundleIdentifier, layer: window.windowLayer, size: window.frame.size,
                isOnScreen: window.isOnScreen)
        }
        let offered = offered(seen, own: getpid())
        return FilmSight(
            screens: screens, apps: offered.apps, identifiers: offered.identifiers,
            underPointer: NSScreen.underThePointer?.number)
    }

    /// Which windows are offered: ordinary ones of other apps that are on the screen, with a title, and large enough to
    /// be one. A minimised or hidden window isn't, as macOS sends no picture of it.
    static func offered(_ windows: [SeenWindow], own: pid_t) -> (apps: [FilmApp], identifiers: [Int32: String]) {
        let shown = windows.filter {
            $0.isOnScreen && $0.layer == 0 && $0.app != own && !$0.title.isEmpty && !$0.appName.isEmpty
                && $0.size.width >= 100 && $0.size.height >= 60
        }
        let apps = Dictionary(grouping: shown, by: \.app).map { number, windows in
            FilmApp(id: number, name: windows[0].appName, windows: windows.map { FilmWindow(id: $0.id, title: $0.title) })
        }.sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
        let identifiers = Dictionary(
            shown.filter { !$0.identifier.isEmpty }.map { ($0.app, $0.identifier) }, uniquingKeysWith: { first, _ in first })
        return (apps, identifiers)
    }
}

/// One window as macOS lists it.
struct SeenWindow {
    let id: UInt32
    let title: String
    /// The app's process.
    let app: pid_t
    let appName: String
    let identifier: String
    let layer: Int
    let size: CGSize
    let isOnScreen: Bool
}
