/// Choosing what a meeting films: a whole screen, or one app's window.

/// A screen that can be filmed.
public struct FilmScreen: Identifiable, Equatable, Sendable {
    public let id: UInt32
    public let name: String
    public let isBuiltIn: Bool

    public init(id: UInt32, name: String, isBuiltIn: Bool) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
    }
}

/// An open window. Its title is the user's own words: shown on screen only, never logged, stored or sent in a message.
/// So it isn't `Codable`, and printing it leaves the title out.
public struct FilmWindow: Identifiable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let id: UInt32
    public let title: String

    public init(id: UInt32, title: String) {
        self.id = id
        self.title = title
    }

    public var description: String { "FilmWindow(\(id))" }
    public var debugDescription: String { description }
}

/// An app and its open windows.
public struct FilmApp: Identifiable, Equatable, Sendable {
    /// The process's number.
    public let id: Int32
    public let name: String
    public let windows: [FilmWindow]

    public init(id: Int32, name: String, windows: [FilmWindow]) {
        self.id = id
        self.name = name
        self.windows = windows
    }
}

public enum FilmChoice: Equatable, Sendable {
    case screen(UInt32)
    case window(UInt32)
    /// "Stop filming": the meeting and its film go on, and the film is black.
    case stop
}

/// What the list shows. This app's own windows are never in it.
public struct Filmable: Equatable, Sendable {
    public var screens: [FilmScreen]
    public var apps: [FilmApp]
    /// The entry with the check mark. Nil: none.
    public var chosen: FilmChoice?

    public init(screens: [FilmScreen] = [], apps: [FilmApp] = [], chosen: FilmChoice? = nil) {
        self.screens = screens
        self.apps = apps
        self.chosen = chosen
    }
}

/// Why the film is black although something was chosen to be filmed.
public enum FilmBlack: Equatable, Sendable {
    /// The window is minimised or its app is hidden. It is filmed again by itself when it is back.
    case windowHidden
    case windowClosed
    case screenUnplugged
    /// The remembered app doesn't have exactly one window, so none was taken.
    case chooseWindow
    /// Stopped with macOS' own control. The app doesn't start it again by itself.
    case stoppedByMacOS
    case refused
    /// A switch that didn't work.
    case failed
}

/// The app whose window is filmed from the next meeting on. Its identifier and name, never a window's title.
public struct FilmedApp: Codable, Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// What the pill and the menu bar panel show: of the meeting being recorded, else of what the next one will film.
public struct FilmState: Equatable, Sendable {
    public enum Target: Equatable, Sendable { case screen, window, nothing }

    public var target: Target
    /// The screen's name when there is more than one, or the app's. Nil: the full screen, or nothing.
    public var name: String?
    /// Nil while it is filmed, and before a meeting.
    public var black: FilmBlack?

    public init(target: Target, name: String? = nil, black: FilmBlack? = nil) {
        self.target = target
        self.name = name
        self.black = black
    }
}

/// What the screens call. `Library.film` says what is chosen.
public struct FilmActions {
    /// Read each time the list opens.
    public var list: @MainActor () async -> Filmable
    /// Before a meeting and while it records.
    public var choose: @MainActor (FilmChoice) -> Void

    public init(
        list: @escaping @MainActor () async -> Filmable = { Filmable() },
        choose: @escaping @MainActor (FilmChoice) -> Void = { _ in }
    ) {
        self.list = list
        self.choose = choose
    }
}
