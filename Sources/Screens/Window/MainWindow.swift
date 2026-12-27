import AppKit
import Contracts
import Observation
import Speech
import Storage
import SwiftUI

/// The app's window: a sidebar, and the page chosen in it.
@MainActor public final class MainWindow {
    let window: NSWindow
    let place = Place()
    private let pages: Set<Page>
    let history: HistoryModel
    let models: ModelsModel
    let files: FilesModel
    let meetings: MeetingsModel
    let speakers: SpeakersModel
    /// Tests put one here that asks nothing of macOS.
    var fullScreen = FullScreen()

    var page: Page { place.page }

    /// - Parameters:
    ///   - store: Nil when the database could not be opened. Home then says so.
    ///   - microphones: Asked each time Settings opens.
    ///   - choosingShortcut: True while Settings waits for a new shortcut. Pause the real one meanwhile,
    ///     or pressing it starts a dictation.
    ///   - pages: The ones that are built. No button leads anywhere else.
    public init(
        model: AppModel, store: Store?, models: ModelStore, settings: SettingsStore,
        microphones: @escaping () -> [(uid: String, name: String)],
        choosingShortcut: @escaping (Bool) -> Void = { _ in }, pages: Set<Page> = Page.built,
        library: Library = Library(), files: FileActions = FileActions(),
        meetings: MeetingActions = MeetingActions(), screenAccess: @escaping () -> ScreenAccess = { .unknown },
        showsVideo: Bool = false, speakers: SpeakerActions = SpeakerActions()
    ) {
        let pageWindow = PageWindow()
        window = pageWindow
        self.pages = pages
        history = HistoryModel(store: store, app: model)
        self.models = ModelsModel(store: models, settings: settings)
        // One set for both pages.
        let folders = FoldersModel(store: store)
        self.files = FilesModel(library: library, actions: files, settings: settings, folders: folders)
        self.speakers = SpeakersModel(speakers)
        self.meetings = MeetingsModel(
            library: library, actions: meetings, showsVideo: showsVideo, settings: settings, folders: folders)
        // The fields for speakers' names are of the one set too.
        folders.closeNames.append { [names = self.speakers] in
            names.stopNaming()
            names.stopRenaming()
        }
        self.speakers.willName = { [weak folders] in folders?.oneName() }
        let root = Root(
            place: place, pages: pages, files: self.files, meetings: self.meetings, speakers: self.speakers, model: model, history: history, store: store, models: self.models,
            settings: settings, microphones: microphones,
            recorder: ShortcutRecorder(onCapturing: choosingShortcut), showsVideo: showsVideo,
            screenAccess: screenAccess)
        let hosting = NSHostingView(rootView: Ringed(ring: pageWindow.ring, content: root))
        hosting.sizingOptions = []
        window.contentView = hosting
        // The Open look is light only, whatever macOS is set to.
        window.appearance = NSAppearance(named: .aqua)
        window.setContentSize(PageWindow.size)
        window.title = place.page.title
        place.onPage = { [weak window, weak self] in
            window?.title = $0.title
            self?.fullScreen.close()
        }
        pageWindow.open = { [place] in if pages.contains($0) { place.page = $0 } }
        // A new press means no drag is under way, whatever an earlier one left.
        pageWindow.pressed = { [weak folders] in folders?.dragging = nil }
        // A closed window keeps its view, so it wouldn't stop the sound by itself.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) {
            [meetings = self.meetings.player, files = self.files.player] _ in
            MainActor.assumeIsolated {
                meetings.pause()
                files.pause()
            }
        }
        for (name, isFull) in [(NSWindow.willEnterFullScreenNotification, true), (NSWindow.didExitFullScreenNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: nil) { [place] _ in
                MainActor.assumeIsolated { place.isFullScreen = isFull }
            }
        }
        window.center()
        pageWindow.placeButtons()
        self.meetings.enterFullScreen = { [weak self] in
            guard let meetings = self?.meetings, let id = meetings.shown?.id else { return }
            self?.watchFull { [weak meetings] in meetings?.film(of: id) }
        }
        self.files.enterFullScreen = { [weak self] in
            guard let files = self?.files, let id = files.shown?.id else { return }
            self?.watchFull { [weak files] in files?.film(of: id) }
        }
    }

    /// That film over the whole screen, until a way out is taken or the film is gone.
    private func watchFull(_ film: @escaping () -> Watching?) {
        guard !fullScreen.isUp, let player = film()?.player else { return }
        let stillness = FilmStillness()
        player.isInFullScreen = true
        fullScreen.closed = { player.isInFullScreen = false }
        let view = FullScreenFilm(film: film, exit: { [weak self] in self?.fullScreen.close() }, stillness: stillness)
        fullScreen.open(view, over: window) { code in
            guard let watching = film(), FullScreenFilm.press(code, watching, keyboard: stillness.keyboard) else {
                return false
            }
            stillness.stir()
            return true
        }
        // Without a screen nothing opened.
        if !fullScreen.isUp { player.isInFullScreen = false }
    }

    /// Without a page, the one that was last shown.
    public func show(_ page: Page? = nil) {
        // Asked for, the app's window isn't left under the film.
        fullScreen.close()
        if let page, pages.contains(page) { place.page = page }
        place.visit += 1
        NSApp?.activate()
        (window as? RingWindow)?.ring.reset()
        window.makeKeyAndOrderFront(nil)
        (window as? PageWindow)?.placeButtons()
    }
}

public enum Page: CaseIterable, Sendable {
    case home, meetings, files, models, settings

    /// Meetings and Files join when they exist.
    public static let built: Set<Page> = [.home, .models, .settings]

    var title: String {
        switch self {
        case .home: "Home"
        case .meetings: "Meetings"
        case .files: "Files"
        case .models: "Models"
        case .settings: "Settings"
        }
    }
}

@MainActor @Observable final class Place {
    var page = Page.home { didSet { onPage(page) } }
    var isFullScreen = false
    @ObservationIgnored var onPage: (Page) -> Void = { _ in }
    /// Goes up every time the window is shown, even on the same page.
    var visit = 0
}

private struct Root: View {
    let place: Place
    let pages: Set<Page>
    let files: FilesModel
    let meetings: MeetingsModel
    let speakers: SpeakersModel
    let model: AppModel
    let history: HistoryModel
    let store: Store?
    let models: ModelsModel
    let settings: SettingsStore
    let microphones: () -> [(uid: String, name: String)]
    let recorder: ShortcutRecorder
    let showsVideo: Bool
    let screenAccess: () -> ScreenAccess
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .top) {
            content
                .padding(.top, TopBar.height)
                // A new page each time, so it starts at its top and reads everything again.
                .id([place.visit, Page.allCases.firstIndex(of: place.page) ?? 0])
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 14)))
            TopBar(place: place, pages: pages, models: models, settings: settings)
            // Above the bar, so its veil covers the whole window.
            if place.page == .home, history.asksToDeleteAll {
                Question(title: "Delete all texts?", detail: "Your statistics stay.", answer: "Delete all") {
                    history.asksToDeleteAll = false
                    history.deleteAll()
                } no: {
                    history.asksToDeleteAll = false
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .settings, let asking = speakers.asking {
                Question(title: asking.title, detail: asking.detail(withSetAside: speakers.hasSetAside), answer: asking.answer) {
                    speakers.forget()
                } no: {
                    speakers.asking = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .meetings || place.page == .files, let asked = speakers.sameName {
                Question(
                    title: "The same \(asked.person.name)?",
                    detail: "Someone called \(asked.person.name) is already remembered.",
                    answer: "Yes, the same \(asked.person.name)",
                    other: ("No, another \(asked.person.name)", { speakers.answer(same: false) }), destructive: false
                ) {
                    speakers.answer(same: true)
                } no: {
                    speakers.sameName = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .meetings || place.page == .files, speakers.replacing != nil {
                Question(
                    title: "Replace the text?",
                    detail: speakers.replaceDetail,
                    answer: "Replace and find speakers"
                ) {
                    speakers.replaceAndFind()
                } no: {
                    speakers.replacing = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .meetings, meetings.deleting != nil {
                Question(title: "Delete this meeting?", detail: "The recording and its text are removed.", answer: "Delete") {
                    meetings.delete()
                } no: {
                    meetings.deleting = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .meetings || place.page == .files, let folder = askedFolder {
                let asked = folders.question(
                    about: folder, meetings: meetings.library.meetings.map(\.id), files: meetings.library.files.map(\.id))
                Question(title: asked.title, detail: asked.detail, answer: "Delete folder") {
                    folders.delete()
                } no: {
                    folders.deleting = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .files, files.deleting != nil {
                Question(title: "Delete this text?", detail: files.deleteDetail(), answer: "Delete") {
                    files.delete()
                } no: {
                    files.deleting = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .files, let id = files.removing {
                let asked = files.removeQuestion(id)
                Question(title: asked.title, detail: asked.detail, answer: "Remove") {
                    files.removeVideo()
                } no: {
                    files.removing = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
            if place.page == .files, let video = askedLeftOver {
                Question(
                    title: "Remove this \(video.hasPicture ? "video" : "recording")?",
                    detail: "“\(video.url.lastPathComponent)” can't be brought back.", answer: "Remove"
                ) {
                    files.removeLeftOver()
                } no: {
                    files.removingLeftOver = nil
                }
                .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.92)))
                .zIndex(1)
            }
        }
        .background(Sky())
        .tint(Color.voice)
        .environment(\.colorScheme, .light)
        .animation(Motion.when(reduceMotion, Motion.page), value: place.page)
        .animation(Motion.when(reduceMotion, Motion.row), value: history.asksToDeleteAll)
        .animation(Motion.when(reduceMotion, Motion.row), value: meetings.deleting)
        .animation(Motion.when(reduceMotion, Motion.row), value: files.deleting)
        .animation(Motion.when(reduceMotion, Motion.row), value: files.removing)
        .animation(Motion.when(reduceMotion, Motion.row), value: files.removingLeftOver)
        // What plays must not get into what is dictated.
        .onChange(of: model.isRecording) { _, isDictating in
            if isDictating {
                meetings.player.pause()
                files.player.pause()
            }
        }
        .animation(Motion.when(reduceMotion, Motion.row), value: folders.deleting)
        .animation(Motion.when(reduceMotion, Motion.row), value: speakers.asking)
        .animation(Motion.when(reduceMotion, Motion.row), value: speakers.sameName)
        .animation(Motion.when(reduceMotion, Motion.row), value: speakers.replacing)
        // The whole window takes a drop on the Files page, not only the box that asks for one.
        .dropDestination(for: URL.self) { urls, _ in
            place.page == .files && files.add(urls)
        } isTargeted: {
            files.isTargeted = $0 && place.page == .files
        }
        // The sky runs up under the window's buttons.
        .ignoresSafeArea()
    }

    private var folders: FoldersModel { meetings.folders }

    private var askedLeftOver: LeftOverVideo? {
        files.library.leftOverVideos.first { $0.id == files.removingLeftOver }
    }

    /// The folder whose removal is being asked about.
    private var askedFolder: Folder? { folders.folders.first { $0.id == folders.deleting } }

    @ViewBuilder private var content: some View {
        switch place.page {
        case .home:
            HomePage(
                model: model, history: history, settings: settings, store: store, pages: pages,
                open: { place.page = $0 }, library: meetings.library, meetings: meetings.actions)
        // Each draws its own list on the sky and its own card, and scrolls them itself.
        case .meetings: MeetingsPage(speakers: speakers, model: meetings)
        case .files: FilesPage(speakers: speakers, model: files, settings: settings)
        case .models: ScrollView { Group { ModelsPage(models: models, settings: settings, pages: pages) }.thinScrollBars() }
        case .settings:
            SettingsPage(
                settings: settings, microphones: microphones(), recorder: recorder, showsScreenSwitch: showsVideo,
                screenAccess: screenAccess, openScreenSettings: meetings.actions.openScreenSettings,
                speakers: speakers, app: model)
        }
    }
}

extension NSWindow {
    /// Where the three buttons' bar lies, from the window's top left: as far in as the bar on the right.
    static var buttonsBar: CGRect { CGRect(x: 14, y: 12, width: 78, height: 39) }
    /// The buttons' middle, from the top of the window, and how far in the first of them starts: they are 54
    /// wide together, in the middle of their bar.
    static var buttonCentre: CGFloat { 32 }
    static var buttonInset: CGFloat { buttonsBar.midX - 27 }

    /// macOS keeps its three buttons higher than the bar. In full screen it places them itself. Call it again when
    /// the window is resized, leaves full screen, becomes key or gets a new title: macOS puts them back up then.
    func placeButtons() {
        guard !styleMask.contains(.fullScreen),
            let close = standardWindowButton(.closeButton), let bar = close.superview, let container = bar.superview
        else { return }
        // The strip they live in grows down to the bar's middle, or it would cut them off.
        let height = Self.buttonCentre * 2
        container.frame = CGRect(x: 0, y: frame.height - height, width: frame.width, height: height)
        bar.frame = container.bounds
        for (i, kind) in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].enumerated() {
            guard let button = standardWindowButton(kind) else { continue }
            button.setFrameOrigin(
                NSPoint(
                    x: Self.buttonInset + CGFloat(i) * 20,
                    y: bar.bounds.height - Self.buttonCentre - button.frame.height / 2))
        }
    }
}

private final class PageWindow: RingWindow {
    /// Shows a page, when it is one that is built.
    var open: (Page) -> Void = { _ in }
    var pressed: () -> Void = {}

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown { pressed() }
        super.sendEvent(event)
    }

    static let size = CGSize(width: 1080, height: 700)

    init() {
        super.init(
            contentRect: CGRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered,
            defer: true)
        isReleasedWhenClosed = false
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        contentMinSize = CGSize(width: 820, height: 560)
        collectionBehavior = .moveToActiveSpace
        for name in [NSWindow.didResizeNotification, NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: self, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.placeButtons() }
            }
        }
    }

    /// A new title makes macOS lay the title bar out again, with its buttons back up.
    override var title: String {
        didSet { placeButtons() }
    }

    /// The app has no menu, so ⌘W is handled here.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock)
        if modifiers == .command, event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        if modifiers == .command, let key = event.charactersIgnoringModifiers,
            let page = ["1": Page.home, "2": .meetings, "3": .files, ",": .settings][key]
        {
            open(page)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// The margins, type and colours every page shares.
struct PageLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(Color.ink)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 26, leading: 30, bottom: 30, trailing: 30))
    }
}

extension View {
    func pageLayout() -> some View { modifier(PageLayout()) }
    func pageTitle() -> some View { font(.system(size: 27, weight: .semibold)).tracking(-0.6) }
    func sectionTitle() -> some View { font(.system(size: 15, weight: .semibold)) }
    func topLine() -> some View { overlay(alignment: .top) { Color.line.frame(height: 1) } }
    /// The grey box for something the user should read.
    func notice() -> some View {
        frame(maxWidth: .infinity, alignment: .leading).padding(10).background(Color.side, in: .rect(cornerRadius: 14))
    }
}
