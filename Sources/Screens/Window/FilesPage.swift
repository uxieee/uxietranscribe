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

    public init(
        add: @escaping @MainActor ([URL]) -> Void = { _ in }, cancel: @escaping @MainActor (UUID) -> Void = { _ in },
        retry: @escaping @MainActor (UUID) -> Void = { _ in }, delete: @escaping @MainActor (UUID) -> Void = { _ in },
        rename: @escaping @MainActor (UUID, String) -> Void = { _, _ in }
    ) {
        self.add = add
        self.cancel = cancel
        self.retry = retry
        self.delete = delete
        self.rename = rename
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
    /// The one picked in the list, or nil to follow the newest.
    /// The file whose text the question on screen is about.
    var deleting: UUID?
    private(set) var chosen: UUID?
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

    init(
        library: Library, actions: FileActions, copier: Copier = Copier(), settings: SettingsStore? = nil,
        dragged: @escaping @MainActor () -> [URL] = { FilesModel.files(on: NSPasteboard(name: .drag)) }
    ) {
        self.settings = settings
        self.dragged = dragged
        self.library = library
        self.actions = actions
        self.copier = copier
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
        // The one below takes its place, or the one above.
        if shown?.id == id, let i = library.files.firstIndex(where: { $0.id == id }) {
            let others = library.files
            chosen = i + 1 < others.count ? others[i + 1].id : i > 0 ? others[i - 1].id : nil
        }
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
        renaming = nil
        message = nil
    }

    /// The one chosen in the list, or the newest.
    var shown: FileText? { library.files.first { $0.id == chosen } ?? library.files.first }

    func select(_ id: UUID) {
        // Another one's name is no longer being typed.
        if id != shown?.id { renaming = nil }
        chosen = id
        message = nil
    }

    /// Keeps what is being read, when others arrive above it.
    func keepShown() { chosen = shown?.id }

    /// The file whose name is being typed.
    private(set) var renaming: UUID?
    var newName = ""

    func startRenaming(_ file: FileText) {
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
        // The new one is what will be wanted.
        chosen = nil
        actions.add(files)
        return true
    }

    func press(_ action: FileRow.Action, on file: FileText) {
        message = nil
        switch action {
        case .cancel: actions.cancel(file.id)
        case .retry: actions.retry(file.id)
        // A text is asked about first: the button lies where the next file's one comes to lie.
        case .delete: if file.text.isEmpty { remove(file.id) } else { deleting = file.id }
        case .copy: copier.copy(words(of: file), id: file.id)
        case .save: askWhereToSave(file)
        }
    }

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
        present(panel) { [weak self] in self?.add(panel.urls) }
    }

    private func askWhereToSave(_ file: FileText) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.suggestedName(file)
        panel.allowedContentTypes = [.plainText]
        present(panel) { [weak self] in
            if let self, let url = panel.url { save(words(of: file), to: url) }
        }
    }

    /// As a sheet on the app's window.
    private func present(_ panel: NSSavePanel, chosen: @escaping @MainActor () -> Void) {
        let done: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK { MainActor.assumeIsolated { chosen() } }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: done)
        } else {
            panel.begin(completionHandler: done)
        }
    }
}

struct FilesPage: View {
    /// Nil, or without a list of people, names can't be clicked: the page is as it was.
    var speakers: SpeakersModel?
    let model: FilesModel
    let settings: SettingsStore
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // It stays under the drop picture, so a drag that is given up leaves the text where it was.
            if !model.library.files.isEmpty {
                SplitPage { list } reader: { reader.id(model.shown?.id) }
                    .animation(Motion.when(reduceMotion, Motion.row), value: model.shown?.id)
                    .opacity(model.isTargeted ? 0 : 1)
                    .accessibilityHidden(model.isTargeted)
            }
            // Without files, and while one is dragged over, the whole page asks for it.
            if model.library.files.isEmpty || model.isTargeted { drop }
        }
        .foregroundStyle(Color.ink)
        .font(.system(size: 14))
        .onAppear {
            model.open()
            model.keepShown()
        }
        .onChange(of: model.shown?.id) { _, _ in model.keepShown() }
    }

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
            ScrollView {
                Group {
                    LazyVStack(spacing: 1) {
                        ForEach(model.library.files) { row($0) }
                    }
                }
                .thinScrollBars()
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
        .contextMenu { Button("Rename") { rename(file) } }
        .accessibilityAction(named: "Rename") { rename(file) }
    }

    private func rename(_ file: FileText) {
        model.select(file.id)
        model.startRenaming(file)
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
                content(file)
            }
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
            // Only while it helps: there is text, nobody was found yet, and speakers are wanted.
            if let speakers, speakers.isShown, settings.value.findSpeakers, file.state == .done, !file.text.isEmpty,
                file.spans.isEmpty, !file.paragraphs.contains(where: { $0.speaker != nil })
            {
                Button { speakers.findSpeakers(in: file.id) } label: {
                    ToolLabel(words: "Find speakers", icon: "person.2", keepsItsWord: true)
                }
                .buttonStyle(.appQuiet)
                .help("Find speakers")
            }
            ForEach(FileRow.buttons(file.state, hasText: !file.text.isEmpty).filter { $0 != .retry }, id: \.self) { action in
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
                    case .delete: ToolLabel(words: "Delete", icon: "trash", isLesser: true)
                    case .cancel: Text("Cancel")
                    case .retry: EmptyView()
                    }
                }
                // Cancel is all there is then, so it looks like a button.
                .buttonStyle(action == .cancel ? .app : .appQuiet)
                .modifier(CopiedRoom(isOn: action == .copy))
                // Between Save and Delete, where the mockup has it.
                if action == .save {
                    Button { model.startRenaming(file) } label: { ToolLabel(words: "Rename", icon: "pencil", isLesser: true) }
                        .buttonStyle(.appQuiet)
                }
            }
        }
    }

    @ViewBuilder private func content(_ file: FileText) -> some View {
        switch file.state {
        case .done:
            ScrollView { Group { text(file).padding(EdgeInsets(top: 31, leading: 34, bottom: 24, trailing: 34)) }.thinScrollBars() }
        case .waiting:
            middle {
                Text(model.library.waitsForModel ? "Waiting for a model" : "Waiting").font(.system(size: 17))
            }
        case .working(let part):
            let name = ModelCatalog.all.first { $0.id == settings.value.model }?.name ?? ""
            middle {
                Text("\(Int((part * 100).rounded()))%").font(.number(54)).tracking(-1.9)
                ProgressBar(part: part).frame(width: 300)
                Text("Transcribing with \(name)")
            }
        // A second try that failed leaves the first one's words to read.
        case .failed(let sentence) where !file.text.isEmpty:
            MessageLine(
                text: sentence, more: Self.help(sentence), icon: "exclamationmark.circle",
                action: ("Try again", { model.press(.retry, on: file) })
            )
            .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
            ScrollView { Group { text(file).padding(EdgeInsets(top: 18, leading: 34, bottom: 24, trailing: 34)) }.thinScrollBars() }
        case .failed(let sentence):
            middle {
                Text(sentence.hasSuffix(".") ? String(sentence.dropLast()) : sentence)
                    .font(.system(size: 17, weight: .semibold))
                if let help = Self.help(sentence) { Text(help).foregroundStyle(Color.sub) }
                Button("Try again") { model.press(.retry, on: file) }.buttonStyle(.appMain).padding(.top, 6)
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
    @ViewBuilder private func text(_ file: FileText) -> some View {
        let timed = model.timed(file)
        if timed || file.paragraphs.contains(where: { $0.speaker != nil }) {
            // Times off and on again makes the pieces anew, as another file does: with nothing selected.
            OwnSelection { pieces(file, timed: timed, selection: $0) }.id(timed)
        } else {
            SelectableText(text: file.text, onDelete: { model.press(.delete, on: file) })
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func pieces(_ file: FileText, timed: Bool, selection: SelectableText.Selection) -> some View {
        let isNamed = file.paragraphs.contains { $0.speaker != nil }
        // Select All in one piece takes them all, and Copy then writes the whole text.
        let all = timed ? SelectableText.All(selection: selection) { model.press(.copy, on: file) } : nil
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
                            SelectableText(
                                text: words.text, onDelete: { model.press(.delete, on: file) }, all: all,
                                isAllSelected: timed && selection.isAll
                            )
                            .alignmentGuide(.firstTextBaseline) { _ in SelectableText.firstBaseline }
                            if timed {
                                Text(MeetingText.time(words.start)).font(.number(13, .regular)).foregroundStyle(Color.sub)
                                    .lineLimit(1)
                                    .frame(width: (parts.last?.start ?? 0) >= 3_600 ? 60 : 40, alignment: .trailing)
                            }
                        }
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

    private func middle(@ViewBuilder _ items: () -> some View) -> some View {
        VStack(spacing: 10) { items() }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
