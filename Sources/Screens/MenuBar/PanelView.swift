import AppKit
import Contracts
import Storage
import SwiftUI

extension AppModel.Problem {
    var message: String {
        switch self {
        case .microphone: "The app can't use your microphone"
        case .keyAccess: "The app can't notice your shortcut or paste"
        case .modelMissing: "The speech model isn't downloaded yet"
        case .secureInput: "A password field is blocking the shortcut"
        }
    }

    var icon: String {
        switch self {
        case .microphone: "mic.slash"
        case .keyAccess: "keyboard"
        case .modelMissing: "arrow.down.to.line"
        case .secureInput: "lock"
        }
    }

    /// Nil when there is nothing to press: it clears by itself.
    var button: String? {
        switch self {
        case .microphone, .keyAccess: "Turn on"
        case .modelMissing: "Download"
        case .secureInput: nil
        }
    }
}

/// What the menu bar window is showing. It starts over each time the window closes.
@MainActor @Observable final class PanelPlace {
    var showsSettings = false
    /// The list of what can be filmed: the panel shows it while it is open.
    let film: FilmChooser
    init(film: FilmActions = FilmActions()) { self.film = FilmChooser(actions: film) }

    /// Back to the main view, for the next time it is opened.
    func startOver() {
        showsSettings = false
        film.close()
    }
    /// False until it has been shown, so it can drop in.
    var isShown = false
}

/// What Settings inside the menu bar window needs: the same store as the Settings page.
struct PanelSettingsParts {
    let settings: SettingsStore
    let microphones: () -> [(uid: String, name: String)]
    let recorder: ShortcutRecorder
    var showsScreenSwitch = false
    var screenAccess: () -> ScreenAccess = { .unknown }
    var openScreenSettings: () -> Void = {}
}

/// What opens under the menu bar icon: a problem, two things to start, the last texts, and Settings inside.
struct PanelView: View {
    enum Section: Hashable { case problem(AppModel.Problem), actions, film, texts, empty, update, links }

    static let width: CGFloat = 348
    static let emptyText = "Press your shortcut and start talking."

    let model: AppModel
    var copier = Copier()
    var pages = Page.built
    /// Without a page: the window as it was left.
    var open: (Page?) -> Void = { _ in }
    var fix: (AppModel.Problem) -> Void = { _ in }
    var stop: () -> Void = {}
    var library = Library()
    var meetings = MeetingActions()
    /// Nil where there are no settings to show.
    var settings: PanelSettingsParts?
    var place = PanelPlace()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Top to bottom.
    var sections: [Section] {
        (model.problem.map { [.problem($0)] } ?? []) + (actions.isEmpty ? [] : [.actions])
            // What a meeting films, under the tile that records one.
            + (library.film != nil && actions.contains(.meetings) ? [.film] : [])
            + [model.recent.isEmpty ? .empty : .texts] + (model.newVersion == nil ? [] : [.update]) + [.links]
    }

    var actions: [Page] { HomePage.actions(pages) }
    var texts: [Dictation] { Array(model.recent.prefix(3)) }

    var body: some View {
        ZStack(alignment: .top) {
            if place.film.isOpen, library.film != nil {
                filmList.transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 26)))
            } else if place.showsSettings, let settings {
                PanelSettings(parts: settings, back: { place.showsSettings = false })
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 26)))
            } else {
                main.transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: -26)))
            }
        }
        .padding(12)
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
        .background(Color.page)
        .tint(Color.voice)
        .environment(\.colorScheme, .light)
        // Nothing slides while the window is away: it starts at the main view the next time.
        .animation(place.isShown ? Motion.when(reduceMotion, Motion.panel) : nil, value: place.showsSettings)
        .animation(place.isShown ? Motion.when(reduceMotion, Motion.panel) : nil, value: place.film.isOpen)
        // Switched off, or no longer allowed: the list has nothing to choose.
        .onChange(of: library.film == nil) { _, isGone in if isGone { place.film.close() } }
    }

    private var filmList: some View {
        VStack(alignment: .leading, spacing: 4) {
            PanelHeader(title: "What to film") { place.film.close() }
                .padding(.bottom, 2)
            if let filmable = place.film.filmable {
                FilmList(
                    filmable: filmable, canStop: library.live?.isRecording == true,
                    choose: { place.film.choose($0) })
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var filmRow: some View {
        if let film = library.film {
            let words = FilmWords.row(film, keeping: library.live?.filming == true)
            Button { place.film.open() } label: {
                HStack(spacing: 9) {
                    Image(systemName: FilmWords.icon(film)).foregroundStyle(Color.sub).frame(width: 20)
                        .accessibilityHidden(true)
                    Text(words.label).fontWeight(.medium)
                    Spacer(minLength: 8)
                    Text(words.value).foregroundStyle(Color.sub).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Color.sub).accessibilityHidden(true)
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .contentShape(.rect)
                .contentShape(.focusEffect, .rect(cornerRadius: 13))
                .hoverFill(.softActive, resting: .softFill, in: RoundedRectangle(cornerRadius: 13))
            }
            .buttonStyle(.bare)
            .padding(.top, 10)
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections, id: \.self) { section in
                switch section {
                case .problem(let problem): problemRow(problem)
                case .actions: actionRow
                case .film: filmRow
                case .texts:
                    heading
                    ForEach(texts, id: \.id) { row($0, first: $0.id == texts.first?.id) }
                case .empty: empty
                case .update: update
                case .links: links
                }
            }
        }
    }

    /// A password field hides the shortcut, so while recording the warning is the way to stop.
    func button(for problem: AppModel.Problem) -> (title: String, action: () -> Void)? {
        if problem == .secureInput { return model.isRecording ? ("Stop dictation", stop) : nil }
        return problem.button.map { ($0, { fix(problem) }) }
    }

    private func problemRow(_ problem: AppModel.Problem) -> some View {
        HStack(spacing: 11) {
            Image(systemName: problem.icon).font(.system(size: 16)).foregroundStyle(Color.sub).frame(width: 20)
                .accessibilityHidden(true)
            Text(problem.message).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let button = button(for: problem) {
                Button(button.title, action: button.action).buttonStyle(.appAction).fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minHeight: 42)
        .background(Color.softFill, in: .rect(cornerRadius: 13))
        .padding(.bottom, 10)
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            ForEach(actions, id: \.self) { page in
                if page == .meetings {
                    if library.live?.isRecording == true {
                        tile(Self.stopWords(library.live?.elapsed ?? 0), "person.2", stops: true) { meetings.stop() }
                    } else {
                        tile("Record meeting", "person.2") { meetings.start() }
                    }
                } else {
                    tile("Transcribe a file", "doc") { open(page) }
                }
            }
        }
    }

    /// The tile that stops a meeting says how long it has run, in figures of one width so it doesn't shake.
    static func stopWords(_ elapsed: TimeInterval) -> String { "Stop, \(MeetingText.time(elapsed))" }

    private func tile(_ title: String, _ icon: String, stops: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: icon).font(.system(size: 19)).frame(height: 23)
                Text(title).fontWeight(.medium).monospacedDigit().lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .contentShape(.rect)
            // The keyboard's ring goes round the tile's own corners.
            .contentShape(.focusEffect, .rect(cornerRadius: 17))
        }
        .buttonStyle(TileStyle(stops: stops))
    }

    private var heading: some View {
        Text("Last texts")
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Color.sub)
            .padding(EdgeInsets(top: 16, leading: 6, bottom: 4, trailing: 6))
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ dictation: Dictation, first: Bool) -> some View {
        let word = copier.label(for: dictation.id)
        return HStack(spacing: 10) {
            Text(dictation.text).lineLimit(1)
            Spacer(minLength: 0)
            Button { copier.copy(dictation) } label: {
                Image(systemName: word == "Copied" ? "checkmark" : "square.on.square")
                    .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                    .frame(width: 16)
            }
            .buttonStyle(.appQuiet)
            .accessibilityLabel(word)
        }
        .padding(.leading, 6)
        .frame(minHeight: 44)
        .overlay(alignment: .top) { if !first { Color.line.frame(height: 1) } }
        .animation(Motion.when(reduceMotion, Motion.copy), value: word)
    }

    private var empty: some View {
        Text(Self.emptyText)
            .foregroundStyle(Color.sub)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
            .padding(.top, 8)
    }

    @ViewBuilder private var update: some View {
        if let version = model.newVersion {
            UpdateLine(version: version, download: model.openNewVersion)
                .padding(.leading, 6)
                .padding(.top, 8)
                .overlay(alignment: .top) { Color.line.frame(height: 1).padding(.top, 8) }
        }
    }

    private var links: some View {
        HStack(spacing: 2) {
            link("Open window", "macwindow") { open(nil) }
            if settings != nil {
                link("Settings", Self.settingsMark) { place.showsSettings = true }
            }
            Spacer(minLength: 0)
            link("Quit", nil) { NSApp.terminate(nil) }
        }
        .padding(.top, 8)
        .overlay(alignment: .top) { Color.line.frame(height: 1) }
        .padding(.top, 8)
    }

    /// Stands for the drawn mark, which is no symbol of macOS's.
    private static let settingsMark = "settings"

    private func link(_ title: String, _ icon: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if icon == Self.settingsMark {
                    SettingsMark()
                } else if let icon {
                    Image(systemName: icon).accessibilityHidden(true)
                }
                Text(title)
            }
            .fontWeight(.medium)
            .foregroundStyle(Color.sub)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .contentShape(.rect)
            .hoverFill(in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.bare)
    }
}

private struct TileStyle: ButtonStyle {
    let stops: Bool

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, stops: stops) }

    private struct Face: View {
        let configuration: Configuration
        let stops: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .foregroundStyle(stops ? Color.white : .ink)
                .background(
                    stops ? (hovering && isEnabled ? Color.stopActive : .stop)
                        : (hovering && isEnabled ? .softActive : .softFill),
                    in: .rect(cornerRadius: 17))
                .clickable()
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(Motion.press, value: configuration.isPressed)
                .animation(Motion.hover(reduced: reduceMotion), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}
