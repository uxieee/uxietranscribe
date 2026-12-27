import Contracts

/// What the pill, the menu bar panel and their list say about the film.
/// `keeping` is true while pictures are being kept: before the first one, and while a dictation holds the picture
/// still, nothing is, and it isn't called filming.
enum FilmWords {
    private static func isNothing(_ film: FilmState) -> Bool { film.black != nil || film.target == .nothing }

    /// The pill's button.
    static func button(_ film: FilmState, keeping: Bool) -> String {
        if isNothing(film) { return "Not filming" }
        guard keeping else { return film.name ?? "Full screen" }
        guard let name = film.name else { return "Filming screen" }
        // In the middle of a line the built-in screen starts small; other names are their owners'.
        return "Filming " + (name.hasPrefix("Built-in") ? "built-in" + name.dropFirst("Built-in".count) : name)
    }

    /// The menu bar panel's row, before a meeting and while it records.
    static func row(_ film: FilmState, keeping: Bool) -> (label: String, value: String) {
        (keeping && !isNothing(film) ? "Filming" : "Film", isNothing(film) ? "Not filming" : film.name ?? "Full screen")
    }

    static func icon(_ film: FilmState) -> String {
        isNothing(film) ? "video.slash" : film.target == .window ? "macwindow" : "display"
    }

    /// Why the film is black although something was chosen.
    static func why(_ black: FilmBlack) -> String {
        switch black {
        case .windowHidden: "The window is hidden"
        case .windowClosed: "The window was closed"
        case .screenUnplugged: "The screen was unplugged"
        case .chooseWindow: "Which window should be filmed?"
        // It may have been the user's own press on macOS' control.
        case .stoppedByMacOS: "Filming was stopped"
        case .refused: "macOS didn't allow it"
        case .failed: "That couldn't be filmed"
        }
    }
}
