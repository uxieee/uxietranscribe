import AVFoundation
import AppKit
import Contracts
import Observation
import Speech
import Storage
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable final class MeetingsModel {
    static let notSaved = "That couldn't be saved. Please try again."

    let library: Library
    let actions: MeetingActions
    let copier: Copier
    let player = MeetingPlayer()
    let folders: FoldersModel
    private var choice = ListChoice.newest
    /// The meeting whose removal is being asked about.
    var deleting: UUID?
    var renaming: UUID?
    var newName = ""
    private(set) var message: String?
    /// The line under the pointer, which shows its time.
    var pointed: Int?
    /// Shows the "more" menu. Replaced in tests, which can't answer a menu on screen.
    @ObservationIgnored var popUp: (NSMenu, NSView) -> Void = { menu, button in PopMenu(menu).open(under: button) }

    private let showsVideo: Bool
    private let settings: SettingsStore?
    /// Where the choice is kept without a settings store.
    private var timesHere = true

    init(
        library: Library, actions: MeetingActions, copier: Copier = Copier(), showsVideo: Bool = false,
        settings: SettingsStore? = nil, folders: FoldersModel = FoldersModel(store: nil)
    ) {
        self.folders = folders
        self.settings = settings
        self.library = library
        self.actions = actions
        self.copier = copier
        self.showsVideo = showsVideo
        folders.willChange.append { [weak self] in self?.keepShown() }
        folders.closeNames.append { [weak self] in self?.renaming = nil }
    }

    /// The times of the lines, on the page and in what is copied and saved. Remembered for meetings.
    var showsTimes: Bool {
        get { settings?.value.meetingTimes ?? timesHere }
        set {
            pointed = nil
            if let settings { settings.value.meetingTimes = newValue } else { timesHere = newValue }
        }
    }

    /// A line on the page: a turn, or with the times on each stretch of a long one.
    struct Line: Equatable {
        let turn: Int
        let start: Double
        let text: String
        let isFirst, isLast: Bool
    }

    /// Made again only when the transcript or the setting changes: splitting a long meeting's words takes
    /// milliseconds, and these are asked for ten times a second while it plays.
    func lines(_ meeting: Meeting) -> [Line] {
        let times = showsTimes
        if let made, made.id == meeting.id, made.times == times, made.turns == meeting.turns { return made.lines }
        let lines = meeting.turns.enumerated().flatMap { index, turn in
            let parts = times ? Transcript.lines(turn).map { ($0.start, $0.text) } : [(turn.start, turn.text)]
            return parts.enumerated().map { part, line in
                Line(turn: index, start: line.0, text: line.1, isFirst: part == 0, isLast: part == parts.count - 1)
            }
        }
        made = (meeting.id, meeting.turns, times, lines)
        linesMade += 1
        return lines
    }

    @ObservationIgnored private var made: (id: UUID, turns: [Turn], times: Bool, lines: [Line])?
    /// How often the lines were worked out.
    @ObservationIgnored private(set) var linesMade = 0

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
    @ObservationIgnored private var madeSubtitles: (turns: [Turn], subtitles: [Subtitle]?)?

    /// What the film of a meeting is watched with, on the page and in full screen.
    func watching(_ meeting: Meeting) -> Watching {
        if madeSubtitles?.turns != meeting.turns {
            madeSubtitles = (
                meeting.turns, Transcript.hasSubtitles(meeting) ? Transcript.subtitles(meeting) : nil)
        }
        return Watching(
            player: player, subtitles: madeSubtitles?.subtitles, names: meeting.speakers, isFile: false,
            showsSubtitles: showsSubtitles, toggleSubtitles: { [weak self] in self?.showsSubtitles.toggle() },
            play: { [weak self] in self?.play() }, jump: { [weak self] in self?.jump(to: $0) },
            enter: { [weak self] in
                self?.keepShown()
                self?.enterFullScreen()
            }, me: meeting.peaksMe, them: meeting.peaksThem, spans: meeting.spans, seconds: meeting.seconds)
    }

    /// The film of that meeting while it is the one on show and the player holds it, for full screen.
    func film(of id: UUID) -> Watching? {
        guard let shown, shown.id == id, showsPicture(shown) else { return nil }
        return watching(shown)
    }

    /// The meeting was filmed, and video is on.
    func hasFilm(_ meeting: Meeting) -> Bool { showsVideo && meeting.hasVideo }

    /// Only once the film has opened with a picture in it, so a missing or broken one leaves no empty box.
    /// For the meeting that is open, which is the one the player holds.
    func showsPicture(_ meeting: Meeting) -> Bool { hasFilm(meeting) && player.hasPicture }

    /// The one chosen in the list, or the newest one seen.
    var shown: Meeting? { folders.pick(choice, from: library.meetings) }

    var isRecording: Bool { library.live?.isRecording == true }

    /// The one running now: while a meeting records, the only one without a reason for stopping that still waits.
    func isBeingRecorded(_ meeting: Meeting) -> Bool {
        isRecording && meeting.stopReason == nil && meeting.state == .waiting
    }

    /// What can be done with a meeting. The running one can only be renamed, moved or looked at.
    /// `button`: where the list of folders opens.
    func menu(for meeting: Meeting, speakers: SpeakersModel? = nil, under button: NSView? = nil) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(actionItem("Rename", "pencil") { [weak self] in self?.askToRename(meeting) })
        if folders.isAvailable {
            menu.addItem(
                actionItem("Move to folder", "folder") { [weak self] in
                    if let self, let button { popUp(folders.moveMenu(for: meeting.id), button) }
                })
        }
        // Speakers before the Finder, where they are offered.
        if !isBeingRecorded(meeting) {
            if let speakers, speakers.isShown, meeting.state == .done, meeting.spans.isEmpty {
                // It says why when it can't be done.
                let item = actionItem(
                    meeting.isRecordingGone ? "Find speakers: the recording is gone" : "Find speakers", "person.2"
                ) { speakers.findSpeakers(in: meeting.id) }
                item.isEnabled = !meeting.isRecordingGone
                menu.addItem(item)
            }
        }
        menu.addItem(actionItem("Show in Finder", "macwindow") { [actions] in actions.showInFinder(meeting.id) })
        if !isBeingRecorded(meeting) {
            // There is nothing to transcribe once the recording is gone.
            if !meeting.isRecordingGone {
                menu.addItem(
                    actionItem("Transcribe again", "arrow.triangle.2.circlepath") { [actions] in actions.again(meeting.id) })
            }
            menu.addItem(.separator())
            let delete = actionItem("Delete", "trash") { [weak self] in self?.askToDelete(meeting.id) }
            delete.identifier = .destructive
            menu.addItem(delete)
        }
        return menu
    }

    /// The page was opened.
    func open() {
        deleting = nil
        renaming = nil
        message = nil
        folders.deleting = nil
        folders.cancelName()
        folders.dragging = nil
    }

    func select(_ id: UUID) {
        // The one already open is left as it is, sound and all.
        let isOpen = shown?.id == id
        choice = .item(id)
        message = nil
        folders.leaveProblem()
        // Another one: the page opens its sound.
        if !isOpen { player.stop() }
    }

    func load() async {
        // The running one's files are still being written.
        guard let shown, !isBeingRecorded(shown) else { return player.stop() }
        await player.load(actions.folder(shown.id), seconds: shown.seconds, video: hasFilm(shown))
    }

    func jump(to seconds: Double) {
        guard let shown else { return }
        // Until the files are open, the meeting's own length stands in.
        if player.length == 0 { player.prepare(seconds: shown.seconds) }
        keepShown()
        player.seek(to: seconds)
    }

    func play() {
        keepShown()
        player.toggle()
    }

    /// What is being listened to stays open, also when a new meeting arrives above it.
    private func keepShown() { if let id = shown?.id { choice = .item(id) } }

    /// "Record meeting" on this page: the new one goes into the folder of the one on show.
    func record() {
        guard let startHere = actions.startHere else { return actions.start() }
        let beside = shown?.id
        startHere { [folders] id in folders.place([id], beside: beside) }
    }

    /// From a click on the drawing: 0 is its left end, 1 its right.
    func jump(toPart part: Double) { jump(to: part * (shown?.seconds ?? 0)) }

    /// The line being played, or nil before anything is.
    var playingLine: Int? {
        guard player.time > 0 || player.isPlaying, let shown else { return nil }
        return lines(shown).lastIndex { $0.start <= player.time }
    }

    func copy(_ meeting: Meeting) { copier.copy(Transcript.file(meeting, times: showsTimes), id: meeting.id) }

    static func suggestedName(_ meeting: Meeting) -> String {
        meeting.name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".") + ".txt"
    }

    func save(_ meeting: Meeting, to url: URL) {
        do {
            try Data(Transcript.file(meeting, times: showsTimes).utf8).write(to: url, options: .atomic)
            message = nil
        } catch {
            message = Self.notSaved
        }
    }

    func askWhereToSave(_ meeting: Meeting) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.suggestedName(meeting)
        panel.allowedContentTypes = [.plainText]
        SystemLook.present(panel) { [weak self] in
            if let url = panel.url { self?.save(meeting, to: url) }
        }
    }

    func askToDelete(_ id: UUID) { deleting = id }

    func delete() {
        guard let id = deleting else { return }
        deleting = nil
        // Paused only: once the meeting is gone the page opens the next one's sound.
        player.pause()
        // The one below takes its place, or the one above, in the same folder.
        if shown?.id == id { choice = folders.choice(afterDeleting: id, from: library.meetings.map(\.id)) }
        actions.delete(id)
    }

    func askToRename(_ meeting: Meeting) {
        folders.oneName()
        newName = meeting.name
        renaming = meeting.id
    }

    func cancelRename() { renaming = nil }

    func rename() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = renaming, !name.isEmpty { actions.rename(id, name) }
        renaming = nil
    }
}

/// The screen recording at the player's place.
final class PictureView: NSView {
    var layerPlayer: AVPlayer? { (layer as? AVPlayerLayer)?.player }

    init(player: AVPlayer) {
        super.init(frame: .zero)
        let picture = AVPlayerLayer(player: player)
        picture.videoGravity = .resizeAspect
        // Black beside the film, as in full screen.
        picture.backgroundColor = .black
        layer = picture
        wantsLayer = true
        setAccessibilityLabel("Screen recording")
    }

    required init?(coder: NSCoder) { fatalError("not from a file") }
}

/// Fed by the player that plays the sound, so play, pause and jump move both.
struct Picture: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PictureView { PictureView(player: player) }
    func updateNSView(_ view: PictureView, context: Context) {}
}

struct MeetingsPage: View {
    /// Nil, or without a list of people, names can't be clicked: the page is as it was.
    var speakers: SpeakersModel?
    typealias Split = SplitPage<AnyView, AnyView>

    @Bindable var model: MeetingsModel
    /// Behind the "more" button, for its menu to open at.
    @State private var moreButton = NSView()
    /// What the film and the text under it have between them.
    @State private var filmRoom = FilmRoom()
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        SplitPage { list } reader: {
            // A new one each time, so it starts at its top.
            detail.id(model.shown?.id)
        }
        .animation(Motion.when(reduceMotion, Motion.row), value: model.shown?.id)
        .onAppear { model.open() }
        // The sound follows the meeting that is open, also once its length or text arrives.
        .task(id: loadKey) { await model.load() }
        // The Mac's sound is being recorded from now on.
        .onChange(of: model.isRecording) { _, isRecording in
            if isRecording { model.player.pause() }
        }
        .onChange(of: model.shown?.state.isUnderway == true) { _, isUnderway in
            if isUnderway { model.player.pause() }
        }
        .onChange(of: model.shown?.id) { _, _ in model.pointed = nil }
        .onDisappear { model.player.pause() }
    }

    /// Changes when the sound has to be opened again: another meeting, a new length, or its recording ending.
    private var loadKey: String {
        guard let shown = model.shown else { return "" }
        return "\(shown.id) \(shown.seconds) \(model.isBeingRecorded(shown)) \(model.hasFilm(shown))"
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 12) {
            RecordButton(isRecording: model.isRecording, actions: model.actions, start: { model.record() })
                .padding(.horizontal, 2)
            FolderScroll(folders: model.folders) {
                LazyVStack(spacing: 1) {
                    let meetings = Dictionary(
                        model.library.meetings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    FolderList(
                        folders: model.folders, items: model.library.meetings.map(\.id),
                        others: model.library.files.map(\.id), word: "file"
                    ) { id in
                        if let meeting = meetings[id] { row(meeting) }
                    }
                }
            }
        }
    }

    private func row(_ meeting: Meeting) -> some View {
        var (progress, failed): (Double?, Bool) = (nil, false)
        if case .working(let part) = meeting.state { progress = part }
        // Red only where there is nothing to read: with an earlier text the row is like any other.
        if case .failed = meeting.state, meeting.turns.isEmpty { failed = true }
        return ListRow(
            title: meeting.name,
            detail: model.isBeingRecorded(meeting) ? "Recording now" : listing(meeting),
            isChosen: model.shown?.id == meeting.id, marker: marker, progress: progress, isError: failed
        ) { model.select(meeting.id) }
    }

    static func day(_ meeting: Meeting) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(meeting.startedAt) { return "Today" }
        if calendar.isDateInYesterday(meeting.startedAt) { return "Yesterday" }
        return meeting.startedAt.formatted(.dateTime.day().month(.abbreviated))
    }

    static func summary(_ meeting: Meeting) -> String { "\(day(meeting)), \(minutes(meeting.seconds))" }

    /// How far its transcript is, or when it was and how long.
    private func listing(_ meeting: Meeting) -> String {
        switch meeting.state {
        case .waiting: model.library.waitsForModel ? "Waiting for a model" : "Waiting"
        case .working(let part): "Transcribing, \(Int((part * 100).rounded()))%"
        case .failed: meeting.turns.isEmpty ? "No transcript" : Self.summary(meeting)
        case .done: Self.summary(meeting) + (model.hasFilm(meeting) ? ", with video" : "")
        }
    }

    static func minutes(_ seconds: Double) -> String {
        seconds < 60 ? "under a minute" : "\(Int((seconds / 60).rounded()).formatted()) min"
    }

    // MARK: One meeting

    @ViewBuilder private var detail: some View {
        if let meeting = model.shown {
            VStack(alignment: .leading, spacing: 0) {
                header(meeting)
                notes(meeting)
                content(meeting)
            }
        } else if model.library.meetings.isEmpty {
            middle {
                Text("No meetings yet").font(.system(size: 27, weight: .semibold))
                Text("Record one, and its transcript shows here.").foregroundStyle(Color.sub)
            }
        } else {
            middle { Text("Choose a meeting in the list.").foregroundStyle(Color.sub) }
        }
    }

    private func header(_ meeting: Meeting) -> some View {
        ReaderHeader(
            title: meeting.name, detail: subtitle(meeting),
            typed: model.renaming == meeting.id ? $model.newName : nil,
            keep: { model.rename() }, giveUp: { model.cancelRename() }
        ) {
            // Wherever there are words to read, also the ones an earlier try left.
            if Self.hasText(meeting) {
                TimesSwitch(isOn: Binding(get: { model.showsTimes }, set: { model.showsTimes = $0 }))
                Button { model.copy(meeting) } label: {
                    let words = model.copier.label(for: meeting.id)
                    ToolLabel(words: words, icon: words == "Copy" ? "square.on.square" : "checkmark", hugs: true)
                }
                .buttonStyle(.appQuiet)
                // The spare room is in front.
                .room(for: ToolLabel(words: "Copied", icon: "checkmark", hugs: true), alignment: .trailing)
                Button { model.askWhereToSave(meeting) } label: { ToolLabel(words: "Save", icon: "square.and.arrow.down") }
                    .buttonStyle(.appQuiet)
            }
            Button { model.popUp(model.menu(for: meeting, speakers: speakers, under: moreButton), moreButton) } label: {
                // As tall as a line of words, so the button matches its neighbours.
                Image(systemName: "ellipsis").frame(height: 16)
            }
            .buttonStyle(.appQuiet)
            .background(PopMenuAnchor(view: moreButton))
            .accessibilityLabel("More")
        }
    }

    static func hasText(_ meeting: Meeting) -> Bool {
        switch meeting.state {
        case .done: true
        case .failed: !meeting.turns.isEmpty
        case .waiting, .working: false
        }
    }

    private func subtitle(_ meeting: Meeting) -> String {
        let start = "\(Self.day(meeting)) at \(meeting.startedAt.formatted(.dateTime.hour().minute()))"
        return model.isBeingRecorded(meeting) ? start : "\(start), \(Self.minutes(meeting.seconds))"
    }

    /// What should be known about this one, one line each.
    @ViewBuilder private func notes(_ meeting: Meeting) -> some View {
        let missing = MeetingText.missingLine(meeting.missing)
        let why = model.isBeingRecorded(meeting) ? nil : MeetingText.why(meeting.stopReason)
        VStack(alignment: .leading, spacing: 8) {
            if let message = model.message { MessageLine(text: message, icon: "exclamationmark.circle") }
            if let missing {
                MessageLine(text: missing, more: why.map { "It s" + $0.dropFirst() }, icon: "mic.slash")
            }
            if missing == nil, let why { MessageLine(text: why, icon: "stop.circle") }
            if meeting.isRecordingGone { MessageLine(text: "The recording is gone.", icon: "waveform.slash") }
            if speakers?.gone == meeting.id, !meeting.isRecordingGone {
                MessageLine(text: "Find speakers needs the recording, and it is gone.", icon: "exclamationmark.circle")
            }
            if let note = speakers?.note(about: meeting.id) { MessageLine(text: note) }
        }
        .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
    }

    @ViewBuilder private func content(_ meeting: Meeting) -> some View {
        if model.isBeingRecorded(meeting) {
            middle {
                Text(MeetingText.time(model.library.live?.elapsed ?? 0)).font(.number(68)).tracking(-2.5)
                if let live = model.library.live { LiveVoices(me: live.me, them: live.them).padding(.vertical, 8) }
                Text("Being recorded. The transcript comes after you stop.").foregroundStyle(Color.sub)
            }
        } else {
            switch meeting.state {
            case .done:
                VStack(alignment: .leading, spacing: 0) {
                    if model.showsPicture(meeting) { picture(meeting) }
                    transcript(meeting)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { filmRoom.height = $0 }
                if !meeting.isRecordingGone { playerBar(meeting) }
            case .waiting:
                middle { Text(model.library.waitsForModel ? "Waiting for a model" : "Waiting").font(.system(size: 17)) }
            case .working(let part):
                let percent = Int((part * 100).rounded())
                middle {
                    Text("\(percent)%").font(.number(54)).tracking(-1.9)
                    ProgressBar(part: part).frame(width: 300)
                    Text("Transcribing")
                }
            // A second try that failed leaves the first one's words to read.
            case .failed(let sentence) where !meeting.turns.isEmpty:
                MessageLine(
                    text: sentence.replacingOccurrences(of: " Try again.", with: ""), icon: "exclamationmark.circle",
                    action: ("Try again", { model.actions.again(meeting.id) })
                )
                .padding(EdgeInsets(top: 14, leading: 34, bottom: 0, trailing: 34))
                transcript(meeting)
                if !meeting.isRecordingGone { playerBar(meeting) }
            case .failed(let sentence):
                middle {
                    // The button below says the rest.
                    Text(sentence.replacingOccurrences(of: ". Try again.", with: "")).font(.system(size: 17, weight: .semibold))
                    if !meeting.isRecordingGone {
                        Text("The recording is safe. You can still listen to it.").foregroundStyle(Color.sub)
                        Button("Try again") { model.actions.again(meeting.id) }.buttonStyle(.appMain).padding(.top, 6)
                    }
                }
                if !meeting.isRecordingGone { playerBar(meeting) }
            }
        }
    }

    private func middle(@ViewBuilder _ items: () -> some View) -> some View {
        VStack(spacing: 10) { items() }
            .multilineTextAlignment(.center)
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The screen recording, which stays while the text scrolls under it. Smaller in a small window.
    private func picture(_ meeting: Meeting) -> some View {
        FilmView(watching: model.watching(meeting))
            // Across the card. The film keeps its own shape inside.
            .frame(maxWidth: .infinity)
            .frame(minHeight: FilmHeight.lowest(room: filmRoom.height, besides: 16), maxHeight: FilmHeight.drawn)
            .clipShape(.rect(cornerRadius: 16))
            .padding(EdgeInsets(top: 16, leading: 30, bottom: 0, trailing: 30))
    }

    private func playerBar(_ meeting: Meeting) -> some View {
        PlayerBar(
            player: model.player, me: meeting.peaksMe, them: meeting.peaksThem, spans: meeting.spans,
            names: meeting.speakers, seconds: meeting.seconds,
            play: { model.play() }, jump: { model.jump(toPart: $0) })
    }

    private func transcript(_ meeting: Meeting) -> some View {
        // Once for all the rows.
        let playing = model.playingLine
        return ScrollViewReader { scroll in
            ScrollView {
                Group {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(model.lines(meeting).enumerated()), id: \.offset) { index, line in
                            row(line, at: index, of: meeting, playing: playing).id(index)
                        }
                    }
                    .padding(EdgeInsets(top: 0, leading: 22, bottom: 20, trailing: 22))
                }
                .thinScrollBars()
            }
            // Keeps the line being played in view.
            .onChange(of: playing) { _, now in
                if model.player.isPlaying, let now { scroll.scrollTo(now, anchor: .center) }
            }
        }
        .padding(.top, 18)
    }

    private func row(_ line: MeetingsModel.Line, at index: Int, of meeting: Meeting, playing: Int?) -> some View {
        let turn = meeting.turns[line.turn]
        let voice = SpeechLine.voice(turn.side, speaker: turn.speaker, names: meeting.speakers)
        let isPlaying = playing == index
        let hours = meeting.seconds >= 3_600
        // Only the others can be named, and only once they are told apart. A name stands at its turn's first line.
        let speaker = line.isFirst && speakers?.isShown == true && turn.side == .them ? turn.speaker : nil
        let known = speaker.flatMap { meeting.speakers[$0] }
        // A guess is asked about once, on its first line.
        let asks = known?.isGuess == true && meeting.turns.firstIndex { $0.speaker == speaker } == line.turn
        return VStack(alignment: .leading, spacing: 0) {
        Button { model.jump(to: line.start) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                // Its place is kept where a button stands over it.
                Text(voice.name).fontWeight(.semibold).foregroundStyle(voice.colour)
                    .frame(width: 78, alignment: .leading)
                    .opacity(speaker == nil && line.isFirst ? 1 : 0)
                Text(line.text).font(.system(size: 15)).lineSpacing(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                // Its place is kept, so the words don't move when it shows.
                Text(model.showsTimes || model.pointed == index ? MeetingText.time(line.start) : "")
                    .font(.number(13, .regular)).foregroundStyle(Color.sub).lineLimit(1)
                    // A click plays from here, so the time, which shows under the pointer, has the soft fill.
                    .background {
                        if model.pointed == index, !meeting.isRecordingGone {
                            Capsule().fill(Color.softFill(onMarked: isPlaying)).padding(.horizontal, -6).padding(.vertical, -3)
                        }
                    }
                    .frame(width: hours ? 60 : 40, alignment: .trailing)
            }
            // A turn's lines sit close: they are one person still talking.
            .padding(EdgeInsets(top: line.isFirst ? 13 : 3, leading: 12, bottom: line.isLast ? 13 : 3, trailing: 12))
            .background(isPlaying ? Color.voiceFill : .clear, in: .rect(cornerRadius: 12))
            .contentShape(.rect)
        }
        // No hand where a click plays nothing.
        .buttonStyle(BareButtonStyle(hand: !meeting.isRecordingGone))
        .accessibilityLabel("\(voice.name), \(MeetingText.time(line.start)): \(line.text)")
        .help(meeting.isRecordingGone ? "" : "Go to \(MeetingText.time(line.start))")
        .overlay(alignment: .topLeading) {
            if let speaker, let speakers {
                SpeakerNameButton(
                    name: voice.name, colour: voice.colour, known: known,
                    line: .init(recording: meeting.id, speaker: speaker, start: turn.start), speakers: speakers,
                    isMarked: isPlaying
                )
                .padding(EdgeInsets(top: 13, leading: 12, bottom: 0, trailing: 0))
            }
        }
        if asks, let speaker, let known, let speakers {
            ConfirmGuess(guess: known, line: .init(recording: meeting.id, speaker: speaker, start: turn.start), speakers: speakers)
                .padding(EdgeInsets(top: -6, leading: 104, bottom: 8, trailing: 0))
        }
        }
        // A thin line between people, but not along the line that is marked.
        .overlay(alignment: .top) {
            if index > 0, line.isFirst, !isPlaying, playing != index - 1 {
                Color.line.opacity(0.6).frame(height: 1).padding(.horizontal, 12)
            }
        }
        .onHover { inside in
            if inside { model.pointed = index } else if model.pointed == index { model.pointed = nil }
        }
    }
}

/// A menu item that runs a closure.
@MainActor func actionItem(
    _ title: String, _ icon: String, _ run: @escaping @MainActor () -> Void
) -> NSMenuItem {
    let target = MenuAction(run)
    let item = NSMenuItem(title: title, action: #selector(MenuAction.chosen), keyEquivalent: "")
    item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
    item.target = target
    // A menu item keeps its target only weakly.
    item.representedObject = target
    return item
}

@MainActor private final class MenuAction: NSObject {
    private let run: @MainActor () -> Void

    init(_ run: @escaping @MainActor () -> Void) { self.run = run }

    @objc func chosen() { run() }
}

/// "Record meeting", or "Stop meeting" while one records.
struct RecordButton: View {
    let isRecording: Bool
    let actions: MeetingActions
    /// Where the page does more than start.
    var start: (() -> Void)?

    var body: some View {
        Button { isRecording ? actions.stop() : (start ?? actions.start)() } label: {
            HStack(spacing: 8) {
                Circle().fill(isRecording ? Color.onVoice : .recording).frame(width: 9, height: 9)
                    .accessibilityHidden(true)
                Text(isRecording ? "Stop meeting" : "Record meeting")
            }
            // The same height red and white, so the list under it stays where it is.
            .frame(maxWidth: .infinity, minHeight: 38)
        }
        .buttonStyle(AppButtonStyle(kind: isRecording ? .stop : .onSky))
    }
}
