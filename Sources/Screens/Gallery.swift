import AVFoundation
import AppKit
import Contracts
import Speech
import Storage
import SwiftUI
import Synchronization

/// Shows every screen state with made-up text. Opened with `--gallery`.
@MainActor public enum Gallery {
    private static var windows: [NSWindow] = []
    private static var livePill: PillPanel?
    private static var liveStatusItem: StatusItem?
    private static var liveWindow: MainWindow?

    public static func show() {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            open("pill", PillGallery(), name)
            open("panel", PanelGallery(), name)
            open("home", HomeGallery(), name)
            open("pages", PagesGallery(), name)
            open("files", FilesGallery(), name)
            open("meetings", MeetingsGallery(), name)
            open("meeting pill", MeetingPillGallery(), name)
            open("setup", SetupGallery(), name)
        }
        showLivePill()
        showLivePanel()
        showLiveWindow()
    }

    /// The real window, on Files, with a made-up queue behind it: drop, choose, copy, save, delete and try again work.
    private static func showLiveWindow() {
        let film = FileManager.default.temporaryDirectory.appending(path: "uxietranscribe-gallery/film")
        let queue = MadeUpQueue()
        let window = MainWindow(
            model: MadeUp.model(), store: nil,
            models: ModelStore(root: FileManager.default.temporaryDirectory.appending(path: "uxietranscribe-gallery")),
            settings: SettingsStore(defaults: MemoryDefaults()),
            microphones: { [(uid: "usb", name: "USB Microphone")] },
            pages: Set(Page.allCases), library: queue.library, files: queue.actions,
            meetings: MeetingActions(folder: { _ in film }), screenAccess: { .refused }, showsVideo: true)
        queue.library.meetings = MadeUpMeetings.list
        // The newest one has a picture. It is written once, into a folder of the gallery's own.
        queue.library.meetings[0].hasVideo = true
        Task {
            try? FileManager.default.createDirectory(at: film, withIntermediateDirectories: true)
            let file = film.appending(path: "screen.mov")
            if !FileManager.default.fileExists(atPath: file.path) { try? await MadeUpFilm.write(seconds: 6, to: file) }
        }
        liveWindow = window
        window.show(.files)
    }

    private static func open(_ title: String, _ view: some View, _ name: NSAppearance.Name) {
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = "Gallery: \(title), \(name == .aqua ? "light" : "dark")"
        window.appearance = NSAppearance(named: name)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        let corner = NSScreen.main?.visibleFrame ?? .zero
        let step = CGFloat(windows.count) * 40
        window.setFrameTopLeftPoint(CGPoint(x: corner.minX + 40 + step, y: corner.maxY - 20 - step))
        window.orderFrontRegardless()
        windows.append(window)
    }

    /// The real menu bar icon with its panel open.
    private static func showLivePanel() {
        let item = StatusItem(model: MadeUp.model(), open: { _ in }, fix: { _ in }, stop: {})
        liveStatusItem = item
        // The icon gets its place in the menu bar a moment after it is made.
        Task {
            try? await Task.sleep(for: .seconds(1))
            item.show()
        }
    }

    /// The real floating pill, with a made-up voice.
    private static func showLivePill() {
        let model = AppModel()
        model.pill = .recording
        model.isRecording = true
        let pill = PillPanel(model: model)
        livePill = pill
        Task {
            var step = 0.0
            while model.pill == .recording {
                step += 1
                model.elapsed = step / 30
                let level = Float(abs(sin(step * 0.2) * sin(step * 0.05)))
                model.levels = Array((model.levels + [level]).suffix(24))
                try? await Task.sleep(for: .milliseconds(33))
            }
            try? await Task.sleep(for: .seconds(1))
            model.pill = .hidden
        }
    }
}

private struct PillGallery: View {
    private let states: [(name: String, state: PillState)] = [
        ("Recording", .recording), ("Waiting for sound", .waitingForSound), ("Transcribing", .transcribing),
        ("Loading model", .loadingModel), ("Pasted", .pasted(words: 34)), ("Pasted one", .pasted(words: 1)),
        ("Always visible", .ready), ("No speech", .message("No speech heard")),
        ("Long message", .message("Stopped after 5 quiet minutes. Saved to History.")),
    ]
    private let model: AppModel = {
        let model = AppModel()
        model.elapsed = 13
        model.levels = Wave.still.map { Float(($0 - Wave.shortest) / (Wave.tallest - Wave.shortest)) }
        return model
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(states, id: \.name) { item in
                HStack {
                    Text(item.name).font(.callout).foregroundStyle(.secondary).frame(width: 120, alignment: .leading)
                    PillView(state: item.state, model: model)
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}

/// Settings that are never written to disk, so the gallery leaves no files behind.
final class MemoryDefaults: UserDefaults {
    private let values = Mutex<[String: Data]>([:])

    override func object(forKey key: String) -> Any? { data(forKey: key) }
    override func data(forKey key: String) -> Data? { values.withLock { $0[key] } }
    override func bool(forKey key: String) -> Bool { data(forKey: key) == Data([1]) }
    override func set(_ value: Any?, forKey key: String) {
        // Only data is ever stored this way; anything else would be lost without a word.
        precondition(value == nil || value is Data, "MemoryDefaults keeps only data and true or false")
        let data = value as? Data
        values.withLock { $0[key] = data }
    }
    override func set(_ value: Bool, forKey key: String) { values.withLock { $0[key] = Data([value ? 1 : 0]) } }
    override func removeObject(forKey key: String) { values.withLock { $0[key] = nil } }
}

/// Made-up numbers and texts, from the mockup.
@MainActor enum MadeUp {
    static let texts = [
        "Can you move the call to Thursday afternoon? I want to finish the draft first so we have something real to look at.",
        "Add a search box to the history page and keep it focused when the page opens.",
        "Thanks, that works for me. I will send the files tonight.",
        "Three things for tomorrow: finish the outline, reply to the open emails, and book the dentist.",
        "The second version reads better. Cut the first paragraph and start with the example.",
    ]

    static func dictations(_ texts: [String]) -> [Dictation] {
        texts.enumerated().map { offset, text in
            Dictation(
                id: UUID(), createdAt: Date(timeIntervalSinceNow: -3_000 * Double(offset)), seconds: 8,
                words: text.split(separator: " ").count, text: text)
        }
    }

    static func stats(_ dictations: [Int], _ words: [Int], total: Int, seconds: Double) -> StatsReport {
        let today = Calendar.current.startOfDay(for: Date())
        let days = zip(dictations, words).enumerated().map { offset, day in
            (
                day: Calendar.current.date(byAdding: .day, value: offset - 6, to: today) ?? today,
                dictations: day.0, words: day.1
            )
        }
        return StatsReport(
            wordsToday: words.last ?? 0, wordsThisWeek: words.reduce(0, +), wordsTotal: total,
            secondsTotal: seconds, lastSevenDays: days)
    }

    static func model(texts: [String] = texts, problem: AppModel.Problem? = nil) -> AppModel {
        let model = AppModel()
        model.recent = dictations(texts)
        model.problem = problem
        model.stats = stats(
            [6, 35, 39, 127, 96, 111, 214], [417, 2_832, 1_996, 8_999, 7_579, 8_842, 12_084], total: 439_250,
            seconds: 205_900)
        return model
    }

    static func emptyModel() -> AppModel {
        let model = AppModel()
        model.stats = stats(Array(repeating: 0, count: 7), Array(repeating: 0, count: 7), total: 0, seconds: 0)
        return model
    }
}

struct PanelGallery: View {
    private let models: [(name: String, model: AppModel)] = [
        ("Normal", MadeUp.model()),
        ("With every page", MadeUp.model()),
        ("Empty", MadeUp.emptyModel()),
        (
            "Long texts",
            MadeUp.model(
                texts: (1...4).map {
                    "Long made-up text \($0). " + String(repeating: "This sentence goes on for a while. ", count: 40)
                } + ["Fifth"])
        ),
        ("Shortcut problem", MadeUp.model(problem: .keyAccess)),
    ]
    private let problems: [AppModel.Problem] = [.microphone, .modelMissing, .secureInput]

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            ForEach(models, id: \.name) { item in
                VStack(alignment: .leading) {
                    Text(item.name).font(.callout).foregroundStyle(.secondary)
                    framed(PanelView(model: item.model, pages: item.name == "With every page" ? Set(Page.allCases) : Page.built))
                }
            }
            VStack(alignment: .leading) {
                Text("Other problems").font(.callout).foregroundStyle(.secondary)
                ForEach(problems, id: \.self) { problem in
                    framed(PanelView(model: MadeUp.model(texts: ["Made-up text."], problem: problem)))
                }
            }
        }
        .padding(20)
        .background(Color.gray.opacity(0.3))
    }

    private func framed(_ panel: PanelView) -> some View {
        panel.clipShape(.rect(cornerRadius: 12))
            .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.line) }
    }
}

/// Keeps made-up texts in memory.
private final class MadeUpStore: HistoryStore {
    private let items: Mutex<[Dictation]>
    init(_ items: [Dictation]) { self.items = Mutex(items) }
    func save(_ d: Dictation) throws {}
    func recent(_ limit: Int) throws -> [Dictation] { items.withLock { Array($0.prefix(limit)) } }
    func delete(_ id: UUID) throws { items.withLock { $0.removeAll { $0.id == id } } }
    func deleteAllText() throws { items.withLock { $0 = [] } }
}

@MainActor private func framedPage(_ name: String, _ page: some View) -> some View {
    VStack(alignment: .leading) {
        Text(name).font(.callout).foregroundStyle(.secondary)
        page.frame(width: 700).fixedSize(horizontal: false, vertical: true)
            .background(Color.page).clipShape(.rect(cornerRadius: 10))
    }
}

struct HomeGallery: View {
    private let settings = SettingsStore(defaults: MemoryDefaults())
    private let pages: [(name: String, model: AppModel, history: HistoryModel, pages: Set<Page>)] = {
        let times: [Double] = [0.1, 0.4, 0.9, 30, 75]
        let five = zip(MadeUp.texts, times).map { text, hours in
            Dictation(id: UUID(), createdAt: Date(timeIntervalSinceNow: -3_600 * hours), seconds: 8, words: 9, text: text)
        }
        return [("No texts yet", 0, Page.built), ("5 texts", 5, Page.built), ("One open, every page", 5, Set(Page.allCases))]
            .map { name, count, pages in
                let model = MadeUp.model()
                if count == 0 { model.stats = MadeUp.emptyModel().stats }
                let history = HistoryModel(store: MadeUpStore(Array(five.prefix(count))), app: model)
                history.open()
                return (name, model, history, pages)
            }
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            ForEach(pages, id: \.name) { item in
                framedPage(
                    item.name,
                    HomePage(
                        model: item.model, history: item.history, settings: settings, store: nil, pages: item.pages)
                        // The page reads its history when it appears, which closes the open text again.
                        .onAppear {
                            if item.name.hasPrefix("One open"), let first = item.history.items.first {
                                Task { item.history.toggle(first.id) }
                            }
                        })
            }
        }
        .padding(20)
        .background(Color.gray.opacity(0.3))
    }
}

struct PagesGallery: View {
    private let settings = SettingsStore(defaults: MemoryDefaults())

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 20) {
                framedPage(
                    "Models: in use, downloading, not downloaded",
                    page([.ultra: .ready, .phonon2: .downloading(0.4), .v3: .absent], [.ultra: 151]))
                framedPage(
                    "Models: in use, preparing, ready",
                    page([.ultra: .ready, .phonon2: .preparing, .v3: .ready], [.ultra: 151, .v3: 148]))
                framedPage(
                    "Models: failed", page([.ultra: .ready, .phonon2: .failed("Download failed. Try again."), .v3: .absent], [:]))
            }
            framedPage(
                "Settings, clipboard blocked",
                SettingsPage(
                    settings: settings, microphones: [(uid: "usb", name: "USB Microphone")],
                    recorder: ShortcutRecorder(onCapturing: { _ in }), clipboardBlocked: true))
        }
        .padding(20)
        .background(Color.gray.opacity(0.3))
    }

    private func page(_ statuses: [ModelID: ModelStatus], _ speeds: [ModelID: Double]) -> ModelsPage {
        let models = ModelsModel(store: nil, settings: settings)
        models.statuses = statuses
        models.speeds = speeds
        return ModelsPage(models: models, settings: settings)
    }
}

/// Stands in for the app's file queue. Nothing is read: a file "transcribes" by counting up.
@MainActor final class MadeUpQueue {
    let library = Library()

    init() { library.files = Self.everyState() }

    static func everyState() -> [FileText] {
        func file(_ name: String, _ state: WorkState, _ text: String = "") -> FileText {
            FileText(id: UUID(), url: URL(filePath: "/Made Up/\(name)"), addedAt: Date(), state: state, text: text)
        }
        return [
            file("team-update.mov", .waiting),
            file("client-walkthrough.mp4", .working(0.38)),
            file("voice-note.mp3", .done, "So the first thing I would change is the order of the pages, because people look for the price first.\n\nThen the booking button."),
            file("interview.m4a", .done, "Thanks for making time today. Can you start with how you do this at the moment?"),
            file("old-recording.wav", .failed("The file is no longer there.")),
        ]
    }

    var actions: FileActions {
        FileActions(
            add: { urls in
                for url in urls {
                    let file = FileText(id: UUID(), url: url, addedAt: Date(), state: .waiting, text: "")
                    self.library.files.insert(file, at: 0)
                    self.run(file.id)
                }
            },
            cancel: { id in self.library.files.removeAll { $0.id == id } },
            retry: { self.run($0) },
            delete: { id in self.library.files.removeAll { $0.id == id } },
            rename: { id, name in
                guard let i = self.library.files.firstIndex(where: { $0.id == id }) else { return }
                self.library.files[i].name = name.isEmpty ? nil : name
            })
    }

    private func run(_ id: UUID) {
        Task {
            for step in 0...10 {
                guard let i = library.files.firstIndex(where: { $0.id == id }) else { return }
                library.files[i].state = step < 10 ? .working(Double(step) / 10) : .done
                if step == 10 { library.files[i].text = "A made-up text for \(library.files[i].url.lastPathComponent)." }
                try? await Task.sleep(for: .milliseconds(400))
            }
        }
    }
}

struct FilesGallery: View {
    private let settings = SettingsStore(defaults: MemoryDefaults())
    private let pages: [(name: String, model: FilesModel)] = {
        let cases: [(String, [FileText], Bool)] = [
            ("No files", [], false), ("Every state", MadeUpQueue.everyState(), false),
            ("Waiting for a model, one text open, a folder refused", MadeUpQueue.everyState(), true),
        ]
        return cases.map { name, files, waits in
            let library = Library()
            library.files = files
            library.waitsForModel = waits
            return (name, FilesModel(library: library, actions: FileActions()))
        }
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            ForEach(pages, id: \.name) { item in
                framedPage(
                    item.name,
                    FilesPage(model: item.model, settings: settings)
                        // The page forgets what was open when it appears.
                        .onAppear {
                            guard item.model.library.waitsForModel else { return }
                            Task {
                                if let done = item.model.library.files.first(where: { $0.state == .done }) {
                                    item.model.toggle(done.id)
                                }
                                item.model.add([FileManager.default.temporaryDirectory])
                            }
                        })
            }
        }
        .padding(20)
        .background(Color.gray.opacity(0.3))
    }
}

/// Made-up meetings, from the mockup.
enum MadeUpMeetings {
    static func meeting(
        _ name: String, state: WorkState = .done, seconds: Double = 1_920, missing: Set<Side> = [],
        stopped: StopReason? = .user, turns count: Int = 7
    ) -> Meeting {
        let said = [
            "Thanks for joining. I want to agree on the pages today, so we can start on the design this week.",
            "Sounds good. We only need four pages. The most important one is the price page, because that's what people ask about first.",
            "Then let's put the price in the main menu, and not at the bottom of the home page.",
            "Yes. And can people book a call from there? At the moment they send an email and wait for a day.",
            "They can. I'll add a booking button on every page, and the call goes straight into your calendar.",
            "Perfect. I'll send you the texts and the photos by Friday.",
            "Great. You'll have a first version to look at on Wednesday.",
        ]
        let turns = (0..<count).map { n in
            Turn(side: n % 2 == 0 ? .me : .them, start: Double(n) * seconds / Double(max(1, count)), text: said[n % said.count])
        }
        // Each side speaks while the other is quiet.
        let peaks = { (mine: Bool) in
            (0..<600).map { i -> Float in
                let turn = i * max(count, 7) / 600
                return (turn % 2 == 0) == mine ? Float(0.25 + 0.75 * abs(sin(Double(i) * 1.7))) : 0
            }
        }
        return Meeting(
            id: UUID(), name: name, startedAt: Date(), seconds: seconds, hasVideo: false, missing: missing,
            stopReason: stopped, state: state, turns: turns, peaksMe: missing.contains(.me) ? [] : peaks(true),
            peaksThem: missing.contains(.them) ? [] : peaks(false), leftOut: [], triedByItself: false)
    }

    static var list: [Meeting] {
        [meeting("Website plan"), meeting("Weekly check-in", seconds: 1_440), meeting("First call", seconds: 3_060)]
    }

    @MainActor static func page(_ meetings: [Meeting], recording: Bool = false) -> MeetingsModel {
        let library = Library()
        library.meetings = meetings
        if recording { library.live = live(nil) }
        return MeetingsModel(library: library, actions: MeetingActions())
    }

    static func live(_ notice: MeetingNotice?, recording: Bool = true) -> LiveMeeting {
        let level = { (mine: Bool) in
            (0..<24).map { i -> Float in (i % 11 < 5) == mine ? Float(0.3 + 0.7 * abs(sin(Double(i) * 1.3))) : 0 }
        }
        return LiveMeeting(isRecording: recording, elapsed: 1_448, me: level(true), them: level(false), notice: notice)
    }
}

/// A screen recording made up for the gallery and the tests: a plain page on a grey that gets lighter each second.
enum MadeUpFilm {
    static func grey(_ second: Int) -> Int { 30 + 35 * second }

    static func write(seconds: Int, to url: URL) async throws {
        let (width, height) = (640, 360)
        let writer = try AVAssetWriter(url: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<(seconds * 10) {
            // A writer that fails, or an encoder that stalls, would otherwise keep this waiting for ever.
            let limit = ContinuousClock.now + .seconds(10)
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing, ContinuousClock.now < limit else { throw CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(5))
            }
            // Made one by one: taking them from the writer's pool has crashed inside CoreVideo.
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let pixels = buffer else { throw CocoaError(.fileWriteUnknown) }
            draw(into: pixels, grey: grey(frame / 10))
            guard adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
            else { throw CocoaError(.fileWriteUnknown) }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(seconds), timescale: 1))
        await writer.finishWriting()
        guard writer.status == .completed else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The top left stays flat grey, which is where the tests read it.
    private static func draw(into pixels: CVPixelBuffer, grey: Int) {
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        let row = CVPixelBufferGetBytesPerRow(pixels)
        guard let start = CVPixelBufferGetBaseAddress(pixels) else { return }
        memset(start, Int32(grey), row * CVPixelBufferGetHeight(pixels))
        // A made-up web page: a white sheet, a heading bar and three lines.
        let blocks: [(x: Int, y: Int, width: Int, height: Int, grey: Int32)] = [
            (120, 40, 400, 280, 245), (150, 70, 220, 26, 60), (150, 130, 340, 14, 170), (150, 166, 340, 14, 170),
            (150, 202, 260, 14, 170), (150, 250, 110, 36, 90),
        ]
        for block in blocks {
            for y in block.y..<(block.y + block.height) {
                memset(start + y * row + block.x * 4, block.grey, block.width * 4)
            }
        }
    }
}

struct MeetingsGallery: View {
    private let states: [(name: String, model: MeetingsModel)] = [
        ("Done", MadeUpMeetings.page(MadeUpMeetings.list)),
        (
            "Recording",
            MadeUpMeetings.page(
                [MadeUpMeetings.meeting("Meeting, today at 10:04", state: .waiting, seconds: 0, stopped: nil, turns: 0)]
                    + MadeUpMeetings.list, recording: true)
        ),
        ("Transcribing", MadeUpMeetings.page([MadeUpMeetings.meeting("Website plan", state: .working(0.42), turns: 0)])),
        ("Failed", MadeUpMeetings.page([MadeUpMeetings.meeting("Website plan", state: .failed("The transcript didn't finish. Try again."), turns: 0)])),
        ("One side missing", MadeUpMeetings.page([MadeUpMeetings.meeting("Website plan", missing: [.them], stopped: .silence)])),
        ("Long", MadeUpMeetings.page([MadeUpMeetings.meeting("Quarterly planning with the whole team and everyone's notes", seconds: 7_300, turns: 60)])),
        ("Empty", MadeUpMeetings.page([])),
    ]

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 16) {
            ForEach(0..<4) { line in
                GridRow {
                    ForEach(states.dropFirst(line * 2).prefix(2), id: \.name) { item in
                        VStack(alignment: .leading) {
                            Text(item.name).font(.callout).foregroundStyle(.secondary)
                            MeetingsPage(model: item.model).frame(width: 792, height: 640).background(Color.page)
                                .clipShape(.rect(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color.gray.opacity(0.3))
    }
}

struct MeetingPillGallery: View {
    private let notices: [(name: String, live: LiveMeeting)] = [
        ("Recording", MadeUpMeetings.live(nil)), ("No sound yet", MadeUpMeetings.live(.noSoundYet)),
        ("Blocked", MadeUpMeetings.live(.blocked)), ("No microphone", MadeUpMeetings.live(.noMicrophone)),
        ("Microphone stopped", MadeUpMeetings.live(.lost(.me))), ("Mac's sound stopped", MadeUpMeetings.live(.lost(.them))),
        ("While dictating", MadeUpMeetings.live(.voiceLeftOut)),
        ("Stopped by itself", MadeUpMeetings.live(.stopped(.silence), recording: false)),
        ("Nothing to record", MadeUpMeetings.live(.nothingToRecord, recording: false)),
        ("Disk nearly full", MadeUpMeetings.live(.lowDisk, recording: false)),
    ]
    private let dictation: AppModel = {
        let model = AppModel()
        model.elapsed = 13
        model.levels = Wave.still.map { Float(($0 - Wave.shortest) / (Wave.tallest - Wave.shortest)) }
        return model
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(notices, id: \.name) { item in
                HStack {
                    Text(item.name).font(.callout).foregroundStyle(.secondary).frame(width: 140, alignment: .leading)
                    MeetingPillView(live: item.live, actions: MeetingActions())
                    Spacer(minLength: 0)
                }
            }
            HStack {
                Text("Both pills").font(.callout).foregroundStyle(.secondary).frame(width: 140, alignment: .leading)
                VStack(spacing: 8) {
                    MeetingPillView(live: MadeUpMeetings.live(.voiceLeftOut), actions: MeetingActions())
                    PillView(state: .recording, model: dictation)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(24)
        .frame(width: 760)
    }
}

/// Every step of the first run, with a made-up Mac behind it.
struct SetupGallery: View {
    private struct Stage {
        let name: String
        var microphone = MicrophoneAccess.allowed
        var keys = KeyAccess(canPost: true, keyArrived: true)
        var model = ModelStatus.ready
        var spoke = false
        var hasOpenedSettings = false
    }

    private let stages: [(name: String, view: SetupView)] = {
        let noKeys = KeyAccess(canPost: false, keyArrived: false)
        let stages = [
            Stage(name: "1. Microphone", microphone: .notAsked, keys: noKeys, model: .absent),
            Stage(name: "1. Microphone turned off", microphone: .denied, keys: noKeys, model: .absent),
            Stage(name: "2. Key access", keys: noKeys, model: .absent),
            Stage(name: "2. After opening Settings", keys: noKeys, model: .absent, hasOpenedSettings: true),
            Stage(name: "2. After the relaunch", keys: KeyAccess(canPost: true, keyArrived: false), model: .absent),
            Stage(name: "3. Model", model: .absent),
            Stage(name: "3. Downloading", model: .downloading(0.4)),
            Stage(name: "3. Preparing", model: .preparing),
            Stage(name: "3. Download failed", model: .failed("Download failed. Check your connection.")),
            Stage(name: "4. Try a sentence"),
            Stage(name: "4. Clipboard blocked"),
            Stage(name: "Finished", spoke: true),
        ]
        return stages.enumerated().map { number, stage in
            let defaults = MemoryDefaults()
            let flow = SetupFlow(
                checks: SetupChecks(
                    microphone: { stage.microphone }, keyAccess: { stage.keys }, model: { stage.model },
                    tryIt: { stage.spoke }),
                defaults: defaults)
            if stage.hasOpenedSettings { flow.openedKeyAccessSettings() }
            let microphones = [(uid: "usb", name: "USB Microphone")]
            let settings = SettingsStore(defaults: defaults)
            flow.microphonesNow(microphones)
            return (
                stage.name,
                SetupView(
                    flow: flow, actions: SetupActions(), settings: settings, microphones: { microphones },
                    clipboardBlocked: stage.name == "4. Clipboard blocked")
            )
        }
    }()

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 16) {
            ForEach(0..<3) { line in
                GridRow {
                    ForEach(0..<4) { column in
                        let stage = stages[line * 4 + column]
                        VStack(alignment: .leading) {
                            Text(stage.name).font(.callout).foregroundStyle(.secondary)
                            stage.view.scaleEffect(0.75).frame(width: 390, height: 435).clipShape(.rect(cornerRadius: 10))
                        }
                    }
                }
            }
        }
        .padding(16)
        .background(Color.gray.opacity(0.3))
    }
}
