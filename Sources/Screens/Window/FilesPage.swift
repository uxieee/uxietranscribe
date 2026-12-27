import AppKit
import Contracts
import Observation
import Speech
import Storage
import SwiftUI
import UniformTypeIdentifiers

/// What the Files page asks the app to do.
public struct FileActions {
    public var add: @MainActor ([URL]) -> Void
    public var cancel, retry, delete: @MainActor (UUID) -> Void
    /// An empty name gives the file's own name back.
    public var rename: @MainActor (UUID, String) -> Void
    /// Says what can be said of the file's kept video without looking at the added file, which can make macOS ask.
    public var look: @MainActor (UUID) -> Void
    /// The same with a look at the added file, for a press that needs to know.
    public var lookAtOriginal: @MainActor (UUID) -> Void
    /// Keeps the file's video with its text, or takes the copy away.
    public var keep: @MainActor (UUID, Bool) -> Void
    /// Removes a kept video whose text is gone.
    public var removeLeftOver: @MainActor (UUID) -> Void
    public var showInFinder: @MainActor (URL) -> Void
    /// Transcribes a finished file again from its kept copy.
    public var again: @MainActor (UUID) -> Void

    public init(
        add: @escaping @MainActor ([URL]) -> Void = { _ in }, cancel: @escaping @MainActor (UUID) -> Void = { _ in },
        retry: @escaping @MainActor (UUID) -> Void = { _ in }, delete: @escaping @MainActor (UUID) -> Void = { _ in },
        rename: @escaping @MainActor (UUID, String) -> Void = { _, _ in },
        look: @escaping @MainActor (UUID) -> Void = { _ in },
        lookAtOriginal: @escaping @MainActor (UUID) -> Void = { _ in },
        keep: @escaping @MainActor (UUID, Bool) -> Void = { _, _ in },
        removeLeftOver: @escaping @MainActor (UUID) -> Void = { _ in },
        showInFinder: @escaping @MainActor (URL) -> Void = { _ in },
        again: @escaping @MainActor (UUID) -> Void = { _ in }
    ) {
        self.add = add
        self.cancel = cancel
        self.retry = retry
        self.delete = delete
        self.rename = rename
        self.look = look
        self.lookAtOriginal = lookAtOriginal
        self.keep = keep
        self.removeLeftOver = removeLeftOver
        self.showInFinder = showInFinder
        self.again = again
    }
}

/// What a file's row says and offers.
enum FileRow {
    enum Action: Hashable { case cancel, retry, copy, save, delete }

    /// `hasText`: a failed file can still hold the words of an earlier try.
    static func buttons(_ state: WorkState, hasText: Bool = false) -> [Action] {
        switch state {
        case .waiting, .working: [.cancel]
        case .done: [.copy, .save, .delete]
        case .failed: hasText ? [.retry, .copy, .save, .delete] : [.retry, .delete]
        }
    }

    /// The line under the file's name in the list. A failure is already a whole sentence.
    static func line(_ file: FileText, waitsForModel: Bool) -> String {
        switch file.state {
        case .waiting: waitsForModel ? "Waiting for a model" : "Waiting"
        case .working(let part): "Transcribing, \(Int((part * 100).rounded()))%"
        case .done: day(file.addedAt)
        case .failed(let sentence): sentence
        }
    }

    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}

@MainActor @Observable final class FilesModel {
    static let notAFile = "Choose a video or audio file."
    static let notSaved = "That couldn't be saved. Please try again."

    let library: Library
    let copier: Copier
    @ObservationIgnored private let actions: FileActions
    /// The file whose text the question on screen is about.
    var deleting: UUID?
    /// The file whose kept video the question on screen is about.
    var removing: UUID?
    /// The kept video without a text that the question on screen is about.
    var removingLeftOver: UUID?
    /// The one whose "Keep" was pressed last: what its look finds is said as the answer to that.
    private(set) var keepPressed: UUID?
    /// Plays the shown file's kept copy.
    let player = MeetingPlayer()
    let folders: FoldersModel
    /// The one picked in the list, or the newest seen.
    private var choice = ListChoice.newest
    /// Shows the "more" menu. Replaced in tests, which can't answer a menu on screen.
    @ObservationIgnored var popUp: (NSMenu, NSView) -> Void = { menu, button in PopMenu(menu).open(under: button) }
    private(set) var message: String?
    /// A drag is over the page.
    var isTargeted = false {
        didSet {
            guard isTargeted != oldValue else { return }
            let files = isTargeted ? dragged() : []
            draggedName = files.count > 1 ? "\(files.count) files" : files.first?.lastPathComponent
        }
    }
    /// What is being dragged over the page.
    private(set) var draggedName: String?
    @ObservationIgnored private let dragged: @MainActor () -> [URL]

    static func files(on pasteboard: NSPasteboard) -> [URL] {
        pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private let settings: SettingsStore?
    /// Where the choice is kept without a settings store.
    private var timesHere = false

    /// Opens the film over the screen. The window sets it.
    @ObservationIgnored var enterFullScreen: () -> Void = {}

    /// The subtitles on the picture, remembered, for both pages alike.
    var showsSubtitles: Bool {
        get { settings?.value.subtitles ?? subtitlesHere }
        set { if let settings { settings.value.subtitles = newValue } else { subtitlesHere = newValue } }
    }
    /// Where the choice is kept without a settings store.
    private var subtitlesHere = true

    /// Made once for each text, not for every tick of the player.
    @ObservationIgnored private var madeSubtitles: (paragraphs: [Paragraph], subtitles: [Subtitle]?)?

    /// What a file's kept video is watched with, on the page and in full screen.
    func watching(_ file: FileText) -> Watching {
        if madeSubtitles?.paragraphs != file.paragraphs {
            madeSubtitles = (file.paragraphs, Transcript.hasSubtitles(file) ? Transcript.subtitles(file) : nil)
        }
        return Watching(
            player: player, subtitles: madeSubtitles?.subtitles, names: file.speakers, isFile: true,
            showsSubtitles: showsSubtitles, toggleSubtitles: { [weak self] in self?.showsSubtitles.toggle() },
            play: { [weak self] in self?.play() }, jump: { [weak self] in self?.jump(to: $0) },
            enter: { [weak self] in
                self?.keepShown()
                self?.enterFullScreen()
            })
    }

    /// The film of that file while it is the one on show and the player holds it, for full screen.
    func film(of id: UUID) -> Watching? {
        guard let shown, shown.id == id, library.videos[id]?.copy != nil, player.hasPicture else { return nil }
        return watching(shown)
    }

    init(
        library: Library, actions: FileActions, copier: Copier = Copier(), settings: SettingsStore? = nil,
        dragged: @escaping @MainActor () -> [URL] = { FilesModel.files(on: NSPasteboard(name: .drag)) },
        folders: FoldersModel = FoldersModel(store: nil)
    ) {
        self.folders = folders
        self.settings = settings
        self.dragged = dragged
        self.library = library
        self.actions = actions
        self.copier = copier
        folders.willChange.append { [weak self] in self?.keepShown() }
        folders.closeNames.append { [weak self] in self?.renaming = nil }
    }

    /// The times of the lines, on the page and in what is copied and saved. Remembered for files.
    var showsTimes: Bool {
        get { settings?.value.fileTimes ?? timesHere }
        set { if let settings { settings.value.fileTimes = newValue } else { timesHere = newValue } }
    }

    /// The question's answer: the file it was asked about, whatever has arrived or finished meanwhile.
    func delete() {
        guard let id = deleting else { return }
        deleting = nil
        remove(id)
    }

    private func remove(_ id: UUID) {
        // Its copy goes with it, so nothing may still be playing it.
        if shown?.id == id { player.stop() }
        // The one below takes its place, or the one above, in the same folder.
        if shown?.id == id { choice = folders.choice(afterDeleting: id, from: library.files.map(\.id)) }
        actions.delete(id)
    }

    /// What Copy and Save write: what is on the page.
    func words(of file: FileText) -> String { Transcript.file(file, times: showsTimes) }

    /// The page shows times only for a file that has them.
    func timed(_ file: FileText) -> Bool { showsTimes && Transcript.hasTimes(file) }

    /// Each paragraph as it stands on the page: one piece, or with the times on each stretch of a long one.
    /// Made again only when the text or the setting changes.
    func parts(_ file: FileText, timed: Bool) -> [[(start: Double, text: String)]] {
        if let made, made.timed == timed, made.paragraphs == file.paragraphs { return made.parts }
        let parts = file.paragraphs.map { paragraph in
            timed
                ? Transcript.lines(paragraph).map { (start: $0.start, text: $0.text) }
                : [(start: paragraph.start, text: paragraph.text)]
        }
        made = (file.paragraphs, timed, parts)
        partsMade += 1
        return parts
    }

    @ObservationIgnored private var made: (paragraphs: [Paragraph], timed: Bool, parts: [[(start: Double, text: String)]])?
    /// How often they were worked out.
    @ObservationIgnored private(set) var partsMade = 0

    /// The page was opened.
    func open() {
        deleting = nil
        removing = nil
        removingLeftOver = nil
        keepPressed = nil
        renaming = nil
        message = nil
        folders.deleting = nil
        folders.cancelName()
        folders.dragging = nil
    }

    /// The one chosen in the list, or the newest one seen.
    var shown: FileText? { folders.pick(choice, from: library.files) }

    func select(_ id: UUID) {
        // Another one's name is no longer being typed.
        if id != shown?.id { renaming = nil }
        choice = .item(id)
        message = nil
        folders.leaveProblem()
    }

    /// Keeps what is being read, when others arrive above it.
    func keepShown() { if let id = shown?.id { choice = .item(id) } }

    /// What the three dots offer. `findSpeakers`: where that is offered. `button`: where the list of folders opens.
    func menu(for file: FileText, findSpeakers: (@MainActor () -> Void)? = nil, under button: NSView? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(actionItem("Rename", "pencil") { [weak self] in self?.startRenaming(file) })
        if folders.isAvailable {
            menu.addItem(
                actionItem("Move to folder", "folder") { [weak self] in
                    if let self, let button { popUp(folders.moveMenu(for: file.id), button) }
                })
        }
        if let findSpeakers { menu.addItem(actionItem("Find speakers", "person.2", findSpeakers)) }
        // From the kept copy only: without one there is nothing to read again.
        if file.state == .done, library.videos[file.id]?.copy != nil {
            menu.addItem(
                actionItem("Transcribe again", "arrow.triangle.2.circlepath") { [actions] in actions.again(file.id) })
        }
        // While it waits or is worked on, Cancel is what removes it.
        if FileRow.buttons(file.state, hasText: !file.text.isEmpty).contains(.delete) {
            menu.addItem(.separator())
            let delete = actionItem("Delete", "trash") { [weak self] in self?.press(.delete, on: file) }
            delete.identifier = .destructive
            menu.addItem(delete)
        }
        return menu
    }

    func transcribeAgain(_ id: UUID) { actions.again(id) }

    /// The file whose name is being typed.
    private(set) var renaming: UUID?
    var newName = ""

    func startRenaming(_ file: FileText) {
        folders.oneName()
        newName = file.title
        renaming = file.id
    }

    /// Return. Nothing typed, or the file's own name, leaves the file with no name of its own.
    func keepName() {
        guard let file = library.files.first(where: { $0.id == renaming }) else { return cancelRename() }
        let typed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        actions.rename(file.id, typed == file.url.lastPathComponent ? "" : typed)
        renaming = nil
    }

    func cancelRename() { renaming = nil }

    /// The name typed here when there is one; a slash or a colon can't be in a file's name.
    static func suggestedName(_ file: FileText) -> String {
        guard let name = file.name else { return suggestedName(file.url) }
        return name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".") + ".txt"
    }

    /// What the gallery calls to show a text.
    func toggle(_ id: UUID) { select(id) }

    /// Takes what was dropped or chosen. Folders are refused. False when nothing was added.
    @discardableResult func add(_ urls: [URL]) -> Bool {
        let files = urls.filter { url in
            var isFolder: ObjCBool = false
            let path = url.path(percentEncoded: false)
            // A file that is gone by now is added all the same, so its row can say so.
            return url.isFileURL && !(FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue)
        }
        message = files.count == urls.count ? nil : Self.notAFile
        guard !files.isEmpty else { return false }
        let beside = shown?.id, before = Set(library.files.map(\.id))
        // The new one is what will be wanted.
        choice = .newest
        actions.add(files)
        // It goes into the folder of the one that was on show.
        folders.place(library.files.map(\.id).filter { !before.contains($0) }, beside: beside)
        return true
    }

    func press(_ action: FileRow.Action, on file: FileText) {
        message = nil
        switch action {
        case .cancel: actions.cancel(file.id)
        case .retry: actions.retry(file.id)
        // A text is asked about first: the button lies where the next file's one comes to lie.
        // So is a kept video, and the question says when the original is gone: that takes a look.
        case .delete:
            if library.videos[file.id]?.copy != nil {
                actions.lookAtOriginal(file.id)
                deleting = file.id
            } else if file.text.isEmpty {
                remove(file.id)
            } else {
                deleting = file.id
            }
        case .copy: copier.copy(words(of: file), id: file.id)
        case .save: askWhereToSave(file)
        }
    }

    // MARK: The kept video

    /// The shown file's page is there: what can be said of its video, without a look at the added file.
    func look() { if let id = shown?.id { actions.look(id) } }

    /// The switch. Turned off, a whole copy goes without a question only while the original is there.
    func keep(_ file: FileText, _ on: Bool) {
        message = nil
        if on {
            keepPressed = file.id
            actions.keep(file.id, true)
        } else if library.videos[file.id]?.copy != nil {
            actions.lookAtOriginal(file.id)
            if library.videos[file.id]?.originalGone == true { removing = file.id } else { actions.keep(file.id, false) }
        } else {
            actions.keep(file.id, false)
        }
    }

    /// "Remove the video": the original is looked at first, so the question can say when it is gone.
    func askToRemove(_ id: UUID) {
        message = nil
        actions.lookAtOriginal(id)
        removing = id
    }

    /// The question's answer.
    func removeVideo() {
        guard let id = removing else { return }
        removing = nil
        if shown?.id == id { player.stop() }
        actions.keep(id, false)
    }

    func askToRemoveLeftOver(_ id: UUID) { removingLeftOver = id }

    func removeLeftOver() {
        guard let id = removingLeftOver else { return }
        removingLeftOver = nil
        actions.removeLeftOver(id)
    }

    func showInFinder(_ url: URL) { actions.showInFinder(url) }

    /// Changes when the player has to be opened again: another file, or its copy coming or going.
    var loadKey: String {
        guard let shown else { return "" }
        return "\(shown.id) \(library.videos[shown.id]?.copy?.path(percentEncoded: false) ?? "")"
    }

    func load() async {
        guard let shown, let video = library.videos[shown.id], let copy = video.copy else { return player.stop() }
        await player.load(copy, picture: video.hasPicture)
    }

    func play() {
        keepShown()
        player.toggle()
    }

    /// From a click on a line.
    func jump(to seconds: Double) {
        keepShown()
        player.seek(to: seconds)
    }

    /// What deleting this text takes with it, by name.
    func deleteDetail() -> String {
        let stays = "Your file stays where it is."
        guard let file = library.files.first(where: { $0.id == deleting }), let video = library.videos[file.id] else {
            return stays
        }
        let thing = Self.thing(video)
        if video.copy != nil {
            return video.originalGone
                ? "The original is gone, so the kept \(thing) of “\(file.title)” is the only copy, and it is removed too."
                : "The kept \(thing) of “\(file.title)” is removed too. \(stays)"
        }
        // One changed outside the app is the person's own now, and isn't touched.
        if video.state == .copyChanged { return "\(stays) So does the \(thing) that was changed outside the app." }
        return stays
    }

    /// The question before a kept video is removed.
    func removeQuestion(_ id: UUID) -> (title: String, detail: String) {
        let file = library.files.first { $0.id == id }, video = library.videos[id]
        let name = file?.title ?? ""
        return (
            "Remove the \(video.map(Self.thing) ?? "video")?",
            video?.originalGone == true
                ? "The original is gone, so this is the only copy of “\(name)”. The text stays."
                : "The app's copy of “\(name)” is removed. Your own file and the text stay.")
    }

    static func thing(_ video: KeptVideo) -> String { video.hasPicture ? "video" : "recording" }

    static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

    static func suggestedName(_ source: URL) -> String {
        source.deletingPathExtension().lastPathComponent + ".txt"
    }

    func save(_ text: String, to url: URL) {
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            message = nil
        } catch {
            message = Self.notSaved
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audiovisualContent]
        SystemLook.present(panel) { [weak self] in self?.add(panel.urls) }
    }

    private func askWhereToSave(_ file: FileText) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.suggestedName(file)
        panel.allowedContentTypes = [.plainText]
        SystemLook.present(panel) { [weak self] in
            if let self, let url = panel.url { save(words(of: file), to: url) }
        }
    }
}

struct FilesPage: View {
    /// Nil, or without a list of people, names can't be clicked: the page is as it was.
    var speakers: SpeakersModel?
    let model: FilesModel
    let settings: SettingsStore
    /// Behind the "more" button, for its menu to open at.
    @State private var moreButton = NSView()
    /// What the film and the text under it have between them.
    @State private var filmRoom = FilmRoom()
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // It stays under the drop picture, so a drag that is given up leaves the text where it was.
            if hasList {
                SplitPage { list } reader: { reader.id(model.shown?.id) }
                    .animation(Motion.when(reduceMotion, Motion.row), value: model.shown?.id)
                    .opacity(model.isTargeted ? 0 : 1)
                    .accessibilityHidden(model.isTargeted)
            }
            // Without anything to list, and while a file is dragged over, the whole page asks for one.
            if !hasList || model.isTargeted { drop }
        }
        .foregroundStyle(Color.ink)
        .font(.system(size: 14))
        .onAppear {
            model.open()
            model.keepShown()
            model.look()
        }
        .onChange(of: model.shown?.id) { _, _ in
            model.keepShown()
            model.look()
        }
        // The player follows the file that is shown, and its copy.
        .task(id: model.loadKey) { await model.load() }
        // The Mac's sound is being recorded from now on.
        .onChange(of: model.library.live?.isRecording == true) { _, isRecording in
            if isRecording { model.player.pause() }
        }
        .onChange(of: model.shown?.state.isUnderway == true) { _, isUnderway in
            if isUnderway { model.player.pause() }
        }
        .onDisappear { model.player.pause() }
    }

    /// Files, or videos left without their texts.
    private var hasList: Bool { !model.library.files.isEmpty || !model.library.leftOverVideos.isEmpty }

    // MARK: Nothing yet

    private static let kinds = "mp4, mov, mp3, m4a or wav"
    private static let dashes = Color(.sRGB, red: 0x6F / 255, green: 0x97 / 255, blue: 0xCF / 255)

    private var drop: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc").font(.system(size: 32, weight: .regular))
                .frame(width: 78, height: 78)
                .background {
                    RoundedRectangle(cornerRadius: 22).fill(Color.page).shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                }
                .rotationEffect(.degrees(model.isTargeted && !reduceMotion ? -4 : 0))
                .scaleEffect(model.isTargeted && !reduceMotion ? 1.12 : 1)
                .padding(.bottom, 14)
                .accessibilityHidden(true)
            Text(model.isTargeted ? "Drop it to transcribe" : "Drop a video or audio file here")
                .font(.system(size: 27, weight: .semibold)).tracking(-0.6)
                .multilineTextAlignment(.center)
            // While one is over the page, which one it is.
            Text(model.isTargeted ? model.draggedName ?? Self.kinds : Self.kinds).foregroundStyle(Color.onSky)
                .lineLimit(1).truncationMode(.middle).padding(.horizontal, 40)
            // Kept in place while dragging, so nothing jumps.
            Button("Choose a file") { model.choose() }
                .buttonStyle(.appMain)
                .padding(.top, 8)
                .opacity(model.isTargeted ? 0 : 1)
                .disabled(model.isTargeted)
            if let message = model.message {
                MessageLine(text: message, icon: "exclamationmark.circle").fixedSize().padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            RoundedRectangle(cornerRadius: 24)
                .strokeBorder(
                    model.isTargeted ? Color.ink : Self.dashes,
                    style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
        }
        .animation(Motion.when(reduceMotion, Motion.row), value: model.isTargeted)
        .padding([.horizontal, .bottom], 14)
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { model.choose() } label: {
                Label("Add files", systemImage: "doc").frame(maxWidth: .infinity)
            }
            .buttonStyle(.appOnSky)
            .padding(.horizontal, 2)
            FolderScroll(folders: model.folders) {
                LazyVStack(spacing: 1) {
                    let files = Dictionary(
                        model.library.files.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    FolderList(
                        folders: model.folders, items: model.library.files.map(\.id),
                        others: model.library.meetings.map(\.id), word: "meeting"
                    ) { id in
                        if let file = files[id] { row(file) }
                    }
                    if !model.library.leftOverVideos.isEmpty {
                        LeftOverRows(
                            videos: model.library.leftOverVideos, show: { model.showInFinder($0) },
                            remove: { model.askToRemoveLeftOver($0) })
                    }
                }
            }
        }
    }

    private func row(_ file: FileText) -> some View {
        var (progress, failed): (Double?, Bool) = (nil, false)
        if case .working(let part) = file.state { progress = part }
        if case .failed = file.state, file.text.isEmpty { failed = true }
        return ListRow(
            title: file.title,
            // A failed file with an earlier text is listed by its day, like a finished one.
            detail: !failed && file.isFailed ? FileRow.day(file.addedAt)
                : FileRow.line(file, waitsForModel: model.library.waitsForModel),
            isChosen: model.shown?.id == file.id, marker: marker, progress: progress, isError: failed
        ) { model.select(file.id) }
        // A long name keeps its end, where the kind of file is.
        .truncationMode(.middle)
        // Beside the button, not instead of it.
        .simultaneousGesture(TapGesture(count: 2).onEnded { rename(file) })
        .contextMenu {
            Button("Rename") { rename(file) }
            if let video = model.library.videos[file.id], video.copy != nil {
                Button("Remove the \(FilesModel.thing(video))") { removeVideo(of: file) }
            }
        }
        .accessibilityAction(named: "Rename") { rename(file) }
    }

    private func rename(_ file: FileText) {
        model.select(file.id)
        model.startRenaming(file)
    }

    private func removeVideo(of file: FileText) {
        model.select(file.id)
        model.askToRemove(file.id)
    }

    // MARK: One file

    @ViewBuilder private var reader: some View {
        if let file = model.shown {
            VStack(alignment: .leading, spacing: 0) {
                header(file)
                if let message = model.message {
                    MessageLine(text: message, icon: "exclamationmark.circle")
                        .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
                }
                if speakers?.gone == file.id {
                    MessageLine(text: "Find speakers needs the file, and it is gone.", icon: "exclamationmark.circle")
                        .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
                }
                if let note = speakers?.note(about: file.id) {
                    MessageLine(text: note).padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
                }
                againProblem(file)
                content(file)
            }
        } else if model.library.files.isEmpty {
            middle {
                Text("Drop a video or audio file here").font(.system(size: 27, weight: .semibold)).tracking(-0.6)
                Button("Choose a file") { model.choose() }.buttonStyle(.appMain).padding(.top, 8)
                if let message = model.message {
                    MessageLine(text: message, icon: "exclamationmark.circle").fixedSize().padding(.top, 10)
                }
            }
        } else {
            middle { Text("Choose a file in the list.").foregroundStyle(Color.sub) }
        }
    }

    /// Why the last run over the kept copy left the text as it was.
    @ViewBuilder private func againProblem(_ file: FileText) -> some View {
        if let problem = model.library.againProblems[file.id] {
            let again: (String, @MainActor () -> Void) = ("Try again", { model.transcribeAgain(file.id) })
            MessageLine(
                text: problem, icon: "exclamationmark.circle",
                action: model.library.videos[file.id]?.copy == nil ? nil : again
            )
            .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
        }
    }

    /// Where the text came from, and when it was added.
    static func about(_ file: FileText) -> String {
        let when = "\(FileRow.day(file.addedAt).lowercasedDay) at \(file.addedAt.formatted(.dateTime.hour().minute()))"
        guard file.name != nil else { return "Added \(when)" }
        return "From \(file.url.lastPathComponent), added \(when)"
    }

    private func header(_ file: FileText) -> some View {
        ReaderHeader(
            title: file.title, detail: Self.about(file),
            typed: model.renaming == file.id ? Bindable(model).newName : nil,
            keep: { model.keepName() }, giveUp: { model.cancelRename() }
        ) {
            // Delete is behind the dots; "Try again" is on the page.
            ForEach(FileRow.buttons(file.state, hasText: !file.text.isEmpty).filter { $0 != .retry && $0 != .delete }, id: \.self) { action in
                // No control that would do nothing: a file from before times were kept has none.
                if action == .copy, Transcript.hasTimes(file) {
                    TimesSwitch(isOn: Binding(get: { model.showsTimes }, set: { model.showsTimes = $0 }))
                }
                Button { model.press(action, on: file) } label: {
                    switch action {
                    case .copy:
                        let words = model.copier.label(for: file.id)
                        ToolLabel(words: words, icon: words == "Copy" ? "square.on.square" : "checkmark", hugs: true)
                    case .save: ToolLabel(words: "Save", icon: "square.and.arrow.down")
                    case .cancel: Text("Cancel")
                    case .delete, .retry: EmptyView()
                    }
                }
                // Cancel is all there is then, so it looks like a button.
                .buttonStyle(action == .cancel ? .app : .appQuiet)
                .modifier(CopiedRoom(isOn: action == .copy))
            }
            Button { model.popUp(model.menu(for: file, findSpeakers: findSpeakers(file), under: moreButton), moreButton) } label: {
                // As tall as a line of words, so the button matches its neighbours.
                Image(systemName: "ellipsis").frame(height: 16)
            }
            .buttonStyle(.appQuiet)
            .background(PopMenuAnchor(view: moreButton))
            .accessibilityLabel("More")
        }
    }

    /// Only while it helps: there is text, nobody was found yet, and speakers are wanted.
    private func findSpeakers(_ file: FileText) -> (@MainActor () -> Void)? {
        guard let speakers, speakers.isShown, settings.value.findSpeakers, file.state == .done, !file.text.isEmpty,
            file.spans.isEmpty, !file.paragraphs.contains(where: { $0.speaker != nil })
        else { return nil }
        return { speakers.findSpeakers(in: file.id) }
    }

    @ViewBuilder private func content(_ file: FileText) -> some View {
        switch file.state {
        case .done:
            filmAndText(file, top: textTop(file, without: 31))
            playerBar(file)
        case .waiting:
            middle {
                Text(model.library.waitsForModel ? "Waiting for a model" : "Waiting").font(.system(size: 17))
                keepSwitch(file)
            }
        case .working(let part):
            let name = ModelCatalog.all.first { $0.id == settings.value.model }?.name ?? ""
            middle {
                Text("\(Int((part * 100).rounded()))%").font(.number(54)).tracking(-1.9)
                ProgressBar(part: part).frame(width: 300)
                Text("Transcribing with \(name)")
                keepSwitch(file)
            }
        // A second try that failed leaves the first one's words to read.
        case .failed(let sentence) where !file.text.isEmpty:
            MessageLine(
                text: sentence, more: Self.help(sentence), icon: "exclamationmark.circle",
                action: ("Try again", { model.press(.retry, on: file) })
            )
            .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
            filmAndText(file, top: textTop(file, without: 18))
            playerBar(file)
        case .failed(let sentence):
            keptVideo(file)
            middle {
                Text(sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence)
                    .font(.system(size: 17, weight: .semibold))
                if let help = Self.help(sentence) { Text(help).foregroundStyle(Color.sub) }
                Button("Try again") { model.press(.retry, on: file) }.buttonStyle(.appMain).padding(.top, 6)
            }
            playerBar(file)
        }
    }

    // MARK: The kept video

    /// The film, what is known about it, and the words under them.
    private func filmAndText(_ file: FileText, top: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            keptVideo(file)
            reading(file, top: top)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { filmRoom.height = $0 }
    }

    @ViewBuilder private func keepSwitch(_ file: FileText) -> some View {
        // While it is read again the copy stays, so there is no switch to take it away.
        if let video = model.library.videos[file.id], !model.library.transcribingAgain.contains(file.id) {
            if video.state == .copyChanged {
                changed(video).padding(.top, 16)
            } else {
                KeepRow(video: video, wasPressed: model.keepPressed == file.id) { model.keep(file, $0) }
                    .padding(.top, 16)
            }
        }
    }

    /// A kept video that someone changed is theirs: said, and shown where it lies, never played or removed.
    private func changed(_ video: KeptVideo) -> some View {
        MessageLine(
            text: "The kept \(FilesModel.thing(video)) was changed outside the app.",
            action: video.changedCopy.map { url in ("Show in Finder", { model.showInFinder(url) }) })
    }

    /// Above the text of a file that is through: the video while a copy is kept, and otherwise what can be done.
    @ViewBuilder private func keptVideo(_ file: FileText) -> some View {
        if let video = model.library.videos[file.id] {
            if video.copy != nil {
                if model.player.hasPicture { film(file) }
                HStack(spacing: 8) {
                    Text(
                        video.state == .notRemoved
                            ? "The \(FilesModel.thing(video)) couldn't be removed."
                            : "Kept in the app, \(FilesModel.size(video.bytes))")
                        .font(.system(size: 13)).monospacedDigit().foregroundStyle(Color.sub)
                    Spacer()
                    Button("Remove the \(FilesModel.thing(video))") { model.askToRemove(file.id) }
                        .buttonStyle(.appQuiet)
                }
                .padding(EdgeInsets(top: 8, leading: 34, bottom: 0, trailing: 24))
            } else if video.state == .copyChanged {
                changed(video).padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
            } else {
                KeepRow(video: video, wasPressed: model.keepPressed == file.id) { model.keep(file, $0) }
                    .padding(EdgeInsets(top: 16, leading: 34, bottom: 0, trailing: 34))
            }
        }
    }

    /// How far the words start under what stands over them. `without` a video they stand as they did.
    private func textTop(_ file: FileText, without: CGFloat) -> CGFloat {
        guard let video = model.library.videos[file.id] else { return without }
        if video.copy != nil { return 14 }
        // Under the switch they stand as far off as under "Kept in the app", where each piece brings 10 of it itself.
        return model.timed(file) || file.paragraphs.contains { $0.speaker != nil } ? 26 : 36
    }

    /// The kept video, which stays while the text scrolls under it. Smaller in a small window.
    private func film(_ file: FileText) -> some View {
        FilmView(watching: model.watching(file))
            // A new one for another file, so it never shows the one before.
            .id(model.loadKey)
            .frame(maxWidth: .infinity)
            // Under the film stands "Kept in the app".
            .frame(minHeight: FilmHeight.lowest(room: filmRoom.height, besides: 60), maxHeight: FilmHeight.drawn)
            .clipShape(.rect(cornerRadius: 16))
            .contextMenu {
                if let file = model.shown { Button("Remove the video") { model.askToRemove(file.id) } }
            }
            .padding(EdgeInsets(top: 16, leading: 30, bottom: 0, trailing: 30))
    }

    @ViewBuilder private func playerBar(_ file: FileText) -> some View {
        if model.library.videos[file.id]?.copy != nil {
            PlayerBar(
                player: model.player, me: [], them: [], seconds: model.player.length, play: { model.play() },
                jump: { model.jump(to: $0 * model.player.length) }, showsSpeech: false)
        }
    }

    // MARK: The words

    /// Where the player is, in a copy that can be played: the start of the stretch being heard.
    private func playing(_ file: FileText, timed: Bool) -> Double? {
        guard model.player.time > 0 || model.player.isPlaying else { return nil }
        return model.parts(file, timed: timed).joined().map(\.start).last { $0 <= model.player.time }
    }

    private func reading(_ file: FileText, top: CGFloat) -> some View {
        // A click on a line goes there, in a copy that is kept, for a text that has times.
        let jumps = model.library.videos[file.id]?.copy != nil && Transcript.hasTimes(file)
        let now = jumps ? playing(file, timed: model.timed(file)) : nil
        return ScrollViewReader { scroll in
            ScrollView {
                Group {
                    text(file, jumps: jumps, playing: now)
                        .padding(EdgeInsets(top: top, leading: 34, bottom: 24, trailing: 34))
                }
                .thinScrollBars()
            }
            // Keeps what is heard in view, but never moves the text under a hand that is selecting it.
            .onChange(of: now) { _, now in
                if model.player.isPlaying, NSEvent.pressedMouseButtons == 0, !SelectableText.hasSelection(), let now {
                    scroll.scrollTo(now)
                }
            }
        }
    }

    /// What to do about each way a file can fail.
    static func help(_ sentence: String) -> String? {
        switch sentence {
        case "The file is no longer there.": "Put it back in the same folder, then try again."
        case "This file can't be opened.": "It may be damaged, or of a kind the app can't read."
        case "There is no sound in this file.": "Add the file that has the sound."
        case "Couldn't transcribe this file.": "If it keeps failing, try another model."
        default: nil
        }
    }

    /// The words, with who says them once that is known. Selectable, and copied as plain text.
    @ViewBuilder private func text(_ file: FileText, jumps: Bool, playing: Double?) -> some View {
        let timed = model.timed(file)
        if timed || jumps || file.paragraphs.contains(where: { $0.speaker != nil }) {
            // Times off and on again makes the pieces anew, as another file does: with nothing selected.
            OwnSelection { pieces(file, timed: timed, jumps: jumps, playing: playing, selection: $0) }.id(timed)
        } else {
            SelectableText(text: file.text, onDelete: { model.press(.delete, on: file) })
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pieces(
        _ file: FileText, timed: Bool, jumps: Bool, playing: Double?, selection: SelectableText.Selection
    ) -> some View {
        let isNamed = file.paragraphs.contains { $0.speaker != nil }
        // Select All in one piece takes them all, and Copy then writes the whole text.
        let all = timed || jumps ? SelectableText.All(selection: selection) { model.press(.copy, on: file) } : nil
        let lines = model.parts(file, timed: timed)
        return LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(file.paragraphs.enumerated()), id: \.offset) { index, paragraph in
                let voice = paragraph.speaker.map {
                    SpeechLine.voice(.them, speaker: $0, names: file.speakers)
                }
                let speaker = speakers?.isShown == true ? paragraph.speaker : nil
                let known = speaker.flatMap { file.speakers[$0] }
                let line = speaker.map { SpeakersModel.Naming(recording: file.id, speaker: $0, start: paragraph.start) }
                let parts = lines[index]
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { part, words in
                        HStack(alignment: .firstTextBaseline, spacing: 14) {
                            if part == 0, let line, let voice, let speakers {
                                SpeakerNameButton(
                                    name: voice.name, colour: voice.colour, known: known, line: line, speakers: speakers)
                            } else if isNamed {
                                Text(part == 0 ? voice?.name ?? "" : "").fontWeight(.semibold)
                                    .foregroundStyle(voice?.colour ?? .ink)
                                    .frame(width: 78, alignment: .leading)
                            }
                            self.words(
                                words, of: file, all: all, isAllSelected: all != nil && selection.isAll, jumps: jumps)
                                // The words are what is marked, as drawn: the time beside them stays outside.
                                .modifier(PlayableLine(isPlayable: jumps, isPlaying: playing == words.start))
                            if timed { time(words.start, wide: (parts.last?.start ?? 0) >= 3_600, jumps: jumps) }
                        }
                        .id(words.start)
                    }
                    // A guess is asked about once, on its first paragraph.
                    if let line, let speakers, let known, known.isGuess,
                        file.paragraphs.firstIndex(where: { $0.speaker == line.speaker }) == index
                    {
                        ConfirmGuess(guess: known, line: line, speakers: speakers).padding(.leading, 92)
                    }
                }
                .padding(.vertical, 10)
                .overlay(alignment: .top) { if index > 0, isNamed { Color.line.opacity(0.6).frame(height: 1) } }
            }
        }
    }

    /// One piece's words. A click goes there where the copy can be played.
    private func words(
        _ piece: (start: Double, text: String), of file: FileText, all: SelectableText.All?, isAllSelected: Bool,
        jumps: Bool
    ) -> some View {
        let jump: (@MainActor () -> Void)? = jumps ? { @MainActor in model.jump(to: piece.start) } : nil
        return SelectableText(
            text: piece.text, onDelete: { model.press(.delete, on: file) }, all: all, isAllSelected: isAllSelected,
            onClick: jump
        )
        .alignmentGuide(.firstTextBaseline) { _ in SelectableText.firstBaseline }
        .modifier(PlayFromHere(start: piece.start, jump: jump))
    }

    private func time(_ start: Double, wide: Bool, jumps: Bool) -> some View {
        // The same soft fill as the time on Meetings, on itself: the line's own is behind its words.
        Pointed(isOn: jumps) { isPointed in
            Text(MeetingText.time(start)).font(.number(13, .regular)).foregroundStyle(Color.sub)
                .lineLimit(1)
                .background {
                    if isPointed {
                        Capsule().fill(Color.softFill).padding(.horizontal, -6).padding(.vertical, -3)
                    }
                }
                .frame(width: wide ? 60 : 40, alignment: .trailing)
                .contentShape(.rect)
        }
        .onTapGesture { if jumps { model.jump(to: start) } }
        .clickable(jumps)
    }

    private func middle(@ViewBuilder _ items: () -> some View) -> some View {
        VStack(spacing: 10) { items() }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A line of a text whose copy can be played: it answers the pointer, and is marked while it is heard.
struct PlayableLine: ViewModifier {
    let isPlayable, isPlaying: Bool

    func body(content: Content) -> some View {
        if isPlayable {
            content
                .hoverFill(
                    // The usual soft fill hardly shows on the tint of the line being played.
                    .softFill(onMarked: isPlaying), resting: isPlaying ? .voiceFill : .clear,
                    in: RoundedRectangle(cornerRadius: 10),
                    spill: CGSize(width: 12, height: 7))
        } else {
            content
        }
    }
}

/// What a click on the line does, for the keyboard's and VoiceOver's sake.
private struct PlayFromHere: ViewModifier {
    let start: Double
    let jump: (@MainActor () -> Void)?

    func body(content: Content) -> some View {
        if let jump {
            content.accessibilityAction(named: "Play from \(MeetingText.time(start))") { jump() }
        } else {
            content
        }
    }
}

/// A Select All lives as long as the pieces it was made in.
private struct OwnSelection<Content: View>: View {
    @State private var selection = SelectableText.Selection()
    @ViewBuilder let content: (SelectableText.Selection) -> Content

    var body: some View { content(selection) }
}

private extension FileText {
    var isFailed: Bool {
        if case .failed = state { true } else { false }
    }
}

private extension String {
    /// "Today" in the middle of a sentence is "today"; a date stays as it is.
    var lowercasedDay: String { self == "Today" || self == "Yesterday" ? lowercased() : self }
}

/// Copy keeps the room "Copied" takes, in front of it.
private struct CopiedRoom: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        if isOn {
            content.room(for: ToolLabel(words: "Copied", icon: "checkmark", hugs: true), alignment: .trailing)
        } else {
            content
        }
    }
}
