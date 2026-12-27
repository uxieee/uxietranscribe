import AVFoundation
import AppKit
import Contracts
import Coordinator
import Observation
import Platform
import Screens
import ServiceManagement
import Speech
import Storage
import TextRules

/// Where the app keeps its things. `--data <folder>` uses another place, so checks never touch the real history or settings.
@MainActor struct Places {
    let data: URL
    /// Nearly always the real ones: they are large, and checks only read them.
    let models: URL
    let defaults: UserDefaults
    let isReal: Bool

    static let real: Places = {
        let folder = URL.applicationSupportDirectory.appending(path: "uxietranscribe")
        return Places(data: folder, models: folder.appending(path: "Models"), defaults: .standard, isReal: true)
    }()

    static func other(_ folder: URL, models: URL? = nil) -> Places {
        Places(
            data: folder, models: models ?? real.models, defaults: UserDefaults(suiteName: "com.xanderroque.uxietranscribe.check")!,
            isReal: false)
    }
}

/// The whole app, put together. The self-test uses the same parts with another recorder.
@MainActor final class AppParts {
    /// The pages that have something behind them.
    static let pages: Set<Page> = [.home, .meetings, .files, .models, .settings]
    /// Speakers are told apart.
    static let tellsSpeakersApart = true

    let model = AppModel()
    let settings: SettingsStore
    let store: Store?
    let tap = HotkeyTap()
    let controller: DictationController
    let statusItem: StatusItem
    let engine: Engine
    let library = Library()
    let files: FileQueue
    let meetings: MeetingController
    /// The videos kept with files' texts.
    let videos: KeptVideos
    private(set) var speakers: SpeakerParts?

    private let models: ModelStore
    private let loader: ModelLoader
    private let pill: PillPanel
    private let meetingPill: MeetingPillPanel
    /// A quit waits for this long at most, for what is being recorded to be closed.
    private lazy var quitting = QuitGate(savers: [
        { [controller] in controller.saveBeforeQuitting(then: $0) },
        { [meetings] in meetings.saveBeforeQuitting(then: $0) },
    ])
    private let window: MainWindow
    private let setup: SetupFlow
    private let setupWindow: SetupWindow
    private let follower: SettingsFollower
    private let microphoneChanged: (String?) -> Void
    private let history: SavedHistory
    private let links = Links()
    private var isListening = false
    /// Setup's step or System Settings can give the microphone while the app runs.
    private var access = ArrivingAccess()
    private var watchers: [Task<Void, Never>] = []

    /// For closures that are made before the parts they need.
    @MainActor private final class Links {
        var textsRead = 0
        weak var parts: AppParts?
    }

    /// `sendPaste` is replaced in the self-test, which first makes sure of the window in front.
    init(
        places: Places, recorder: any Recording, prepareMicrophone: @escaping (String?) -> Void,
        sendPaste: @escaping () -> Void = OwnKeys.sendPaste, pasteboard: NSPasteboard = .general,
        meetingRecorder: (any MeetingRecording)? = nil, tellsSpeakersApart: Bool = AppParts.tellsSpeakersApart
    ) {
        let model = model, tap = tap, links = links
        settings = SettingsStore(defaults: places.defaults)
        let settings = settings
        // Checks never take `fn`: it may belong to another app.
        if !places.isReal, settings.value.shortcut == .modifier(keyCode: 63) { settings.value.shortcut = .modifier(keyCode: 61) }
        try? FileManager.default.createDirectory(at: places.data, withIntermediateDirectories: true)
        store = try? Store(url: places.data.appending(path: "data.sqlite"), calendar: { .current })
        let store = store
        history = SavedHistory(store: store) { Task { @MainActor in links.parts?.refresh() } }
        models = ModelStore(root: places.models)
        let models = models
        engine = Engine(store: models)
        let engine = engine
        loader = ModelLoader {
            try await engine.load($0)
            links.parts?.files.hasModel = true
        }

        let paster = Paster(
            pasteboard: pasteboard, sendPaste: sendPaste, field: FocusedField.current, canPost: Permissions.canPost,
            // While recording, a held key belongs to that recording and the earlier text needn't wait for it.
            isShortcutDown: { tap.isShortcutDown && !model.isRecording }, needsLeadingSpace: TextCleaner.needsLeadingSpace)
        let hooked = HookedPaster(
            // An open panel has the keyboard, so it would catch the paste.
            paster, before: { links.parts?.statusItem.closePanel() }, read: { links.textsRead += 1 })
        controller = DictationController(
            model: model, engine: engine, recorder: recorder, paster: hooked, store: history,
            settings: { settings.value }, clock: ContinuousClock())
        let controller = controller

        // A dictation goes before a file: the transcriber stops at once and goes on once the text is delivered.
        let transcriber = LongTranscriber(engine: engine)
        var told: Task<Void, Never>?
        controller.onDictating = { isDictating in
            // At once: what is dictated is left out of a meeting from its first word.
            links.parts?.meetings.dictating(isDictating)
            links.parts?.speakers?.dictating(isDictating)
            // One after the other, so a quick dictation can't leave the transcriber paused.
            let before = told
            told = Task {
                await before?.value
                await transcriber.setDictating(isDictating)
            }
        }
        // While files wait, macOS neither slows the app for having no window in front nor sleeps by itself.
        var awake: (any NSObjectProtocol)?
        files = FileQueue(
            library: library, store: store ?? NoLibrary(), transcriber: transcriber, text: Transcript.paragraphs,
            paragraphs: Transcript.timedParagraphs,
            keepAwake: { isWorking in
                if isWorking {
                    awake = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Transcribing a file")
                } else if let token = awake {
                    ProcessInfo.processInfo.endActivity(token)
                    awake = nil
                }
            })
        let files = files
        let freeSpace: () -> Int64 = {
            // Asked every second of a meeting. The plain number is cheap and never the larger one, so what
            // macOS could clear is worked out only when the plain number looks short.
            let plain = try? places.data.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
            if let plain, plain > 4_000_000_000 { return Int64(plain) }
            let free = try? places.data.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                .volumeAvailableCapacityForImportantUsage
            // A disk that won't say is not called full.
            return free ?? .max
        }
        let texts: any LibraryStore = store ?? NoLibrary()
        videos = KeptVideos(
            folder: places.data.appending(path: "Videos"), library: library, ids: texts.fileIDs,
            isOn: { settings.value.keepVideo }, setOn: { settings.value.keepVideo = $0 }, freeSpace: freeSpace)
        files.onAdded = videos.added
        files.onDeleted = videos.dropped
        files.lookAtCopy = videos.look

        let library = library
        var meetingAwake: (any NSObjectProtocol)?
        let tracks: any MeetingRecording
        var soundStart: (() -> Double)?
        if let meetingRecorder {
            tracks = meetingRecorder
        } else {
            let real = MeetingRecorder(microphoneName: { settings.value.microphoneName })
            tracks = real
            soundStart = { real.startedAt }
        }
        // A check's copy never asks for the screen and never films: what is on it is the user's.
        let screenAsking = ScreenAsking(
            canSee: Permissions.canSeeScreen, ask: places.isReal ? Permissions.askToSeeScreen : {},
            defaults: places.defaults)
        let screen = places.isReal
            ? soundStart.map { zero in
                MeetingController.Screen(
                    isOn: { settings.value.recordScreen }, isAllowed: Permissions.canSeeScreen,
                    look: { await FilmSight.now() }, remembered: { settings.value.filmApp },
                    remember: { settings.value.filmApp = $0 }, make: { ScreenVideo(zero: { zero() }) })
            } : nil
        let meetings = MeetingController(
            folder: places.data.appending(path: "Meetings"), library: library, store: store ?? NoLibrary(),
            recorder: tracks,
            transcriber: transcriber, turns: Transcript.turns, queue: files.goFirst, clock: ContinuousClock(),
            mac: MeetingController.MacFacts(
                freeSpace: freeSpace,
                // Only silence from a tap that was made is macOS blocking it.
                canHear: { await SystemSound.canHear() != .silent },
                microphoneAccess: {
                    switch Permissions.microphone() {
                    case .authorized: .allowed
                    case .notDetermined: .notAsked
                    default: .refused
                    }
                },
                askForMicrophone: { await AVCaptureDevice.requestAccess(for: .audio) },
                keepAwake: { isRecording in
                    if isRecording {
                        meetingAwake = ProcessInfo.processInfo.beginActivity(
                            options: .userInitiated, reason: "Recording a meeting")
                    } else if let token = meetingAwake {
                        ProcessInfo.processInfo.endActivity(token)
                        meetingAwake = nil
                    }
                }),
            microphoneUID: { settings.value.microphoneUID }, screen: screen)
        self.meetings = meetings
        let meetingActions = MeetingActions(
            start: { Task { await meetings.start() } }, stop: { Task { await meetings.stop(.user) } },
            dismissNotice: meetings.dismissNotice, openSoundSettings: SystemSound.openSettings,
            openMicrophoneSettings: Permissions.openMicrophoneSettings, rename: meetings.rename,
            again: meetings.transcribeAgain, delete: meetings.delete,
            showInFinder: { id in
                NSWorkspace.shared.activateFileViewerSelecting([places.data.appending(path: "Meetings/\(id.uuidString)")])
            },
            folder: { places.data.appending(path: "Meetings/\($0.uuidString)") },
            openScreenSettings: Permissions.openScreenSettings,
            startHere: { made in Task { await meetings.start(made: made) } })
        let screenAccess: () -> ScreenAccess = {
            switch screenAsking.access {
            case .unknown: .unknown
            case .allowed: .allowed
            case .refused: .refused
            }
        }
        if tellsSpeakersApart {
            speakers = SpeakerParts(
                places: places, store: store, library: library, meetings: meetings, files: files,
                transcriber: transcriber, settings: { settings.value })
        }
        let filmActions = FilmActions(list: { await meetings.filmable() }, choose: meetings.film)
        meetingPill = MeetingPillPanel(library: library, actions: meetingActions, film: filmActions)
        let meetingPill = meetingPill

        pill = PillPanel(model: model)
        let pill = pill
        let microphones = { Microphones.all().map { (uid: $0.uid, name: $0.name) } }
        window = MainWindow(
            model: model, store: store, models: models, settings: settings, microphones: microphones,
            choosingShortcut: tap.setPaused, pages: Self.pages, library: library,
            files: FileActions(
                add: files.add, cancel: files.cancel, retry: files.retry, delete: files.delete, rename: files.rename,
                look: videos.look, lookAtOriginal: videos.lookAtOriginal, keep: videos.keep,
                removeLeftOver: videos.removeLeftOver,
                showInFinder: { NSWorkspace.shared.activateFileViewerSelecting([$0]) }, again: files.transcribeAgain),
            meetings: meetingActions, screenAccess: screenAccess, showsVideo: true,
            speakers: speakers?.actions ?? SpeakerActions())
        setup = SetupFlow(
            checks: SetupChecks(
                microphone: {
                    switch Permissions.microphone() {
                    case .authorized: .allowed
                    case .notDetermined: .notAsked
                    default: .denied
                    }
                },
                keyAccess: { KeyAccess(canPost: Permissions.canPost(), keyArrived: tap.lastEventAt != nil) },
                model: { await models.status(settings.value.model) },
                tryIt: { links.textsRead > 0 }),
            defaults: places.defaults)
        setupWindow = SetupWindow(
            flow: setup,
            actions: SetupActions(
                askForMicrophone: { AVCaptureDevice.requestAccess(for: .audio) { _ in } },
                openMicrophoneSettings: { Permissions.openMicrophoneSettings() },
                openKeyAccessSettings: { Permissions.request() }, relaunch: Relaunch.now,
                downloadModel: { Task { try? await models.download(settings.value.model) } }),
            settings: settings, microphones: microphones)
        let window = window
        statusItem = StatusItem(
            model: model, open: window.show, fix: { links.parts?.fix($0) }, stop: controller.stopFromClick,
            pages: Self.pages, library: library, meetings: meetingActions, settings: settings, microphones: microphones,
            choosingShortcut: tap.setPaused, screenAccess: screenAccess, showsVideo: true, film: filmActions)
        // An open panel has the keyboard, and Esc closes it.
        statusItem.panelChanged = tap.setPanelOpen

        let loader = loader
        // Keeps the name of the chosen microphone, then gets the one to use next ready. The recorder leaves a
        // running recording alone.
        var chosen = settings.value.microphoneUID
        let microphoneChanged = { (uid: String?) in
            var new = settings.value
            new.keepMicrophoneName(among: Microphones.all(), chosenAnew: uid != chosen)
            chosen = uid
            if new != settings.value { settings.value = new }
            prepareMicrophone(uid)
        }
        self.microphoneChanged = microphoneChanged
        follower = SettingsFollower(
            shortcut: { tap.configure(shortcut: $0, mode: $1) },
            microphone: microphoneChanged,
            placement: {
                pill.update(placement: $0)
                meetingPill.update(placement: $0)
            },
            pill: controller.settingsChanged,
            openAtLogin: { if places.isReal { LoginItem.set($0) } },
            model: loader.choose,
            screen: { on in
                if on { screenAsking.switchedOn() }
                meetings.screenSwitched(on)
            })
        links.parts = self
    }

    /// For the self-test.
    func show(_ page: Page) { window.show(page) }
    var setupIsFinished: Bool { setup.isFinished }
    var setupIsOpen: Bool { setupWindow.isOpen }
    var setupStepsDone: Int { setup.done.count }
    var menuBarButton: NSStatusBarButton? {
        func find(_ view: NSView?) -> NSStatusBarButton? {
            (view as? NSStatusBarButton) ?? view?.subviews.lazy.compactMap(find).first
        }
        return NSApp.windows.lazy.compactMap { find($0.contentView) }.first
    }

    /// `listens` is false in the self-test, which presses no real shortcut.
    func start(listens: Bool) {
        follower.apply(settings.value)
        Microphones.watch { [settings, microphoneChanged] in microphoneChanged(settings.value.microphoneUID) }
        watch { [settings, follower] in
            for await value in Observations({ settings.value }) { follower.apply(value) }
        }
        watch { [models, loader] in
            for await (id, status) in await models.updates() { loader.changed(id, status) }
        }
        watch { [model, tap] in
            for await isRecording in Observations({ model.isRecording }) { tap.setRecording(isRecording) }
        }
        refresh()
        files.start()
        videos.start()
        // After the files' queue, which the meetings' transcripts go to the front of.
        meetings.recover()
        meetings.refreshFilm()
        followTheDay()
        // Settings gives up when its window loses the keyboard. If it is ever closed without having had it, this does.
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [tap] _ in
            tap.setPaused(false)
        }

        guard listens else { return }
        lookForUpdates()
        tap.onAction = { [weak self] action in self?.shortcut(action) }
        watch { [weak self] in
            while !Task.isCancelled {
                self?.check()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        if !setup.isFinished { setupWindow.show() }
        if store == nil { sayHistoryIsClosed() }
    }

    func shortcut(_ action: HotkeyAction) {
        switch answer(to: action) {
        case .act: controller.handle(action)
        case .openSetup: setupWindow.show()
        case .ignore: break
        }
        // At once, so a quick second press or Esc is understood.
        tap.setRecording(model.isRecording)
    }

    func answer(to action: HotkeyAction) -> ShortcutGate.Answer {
        ShortcutGate.answer(
            action, model: loader.status, hasLoadedModel: loader.hasLoaded,
            microphoneAllowed: Permissions.microphone() == .authorized, isSetupOpen: setupWindow.isOpen)
    }

    /// What macOS doesn't announce: permissions, and password fields hiding the keyboard.
    private func check() {
        if !isListening { isListening = tap.start() }
        // Only now is there a microphone to make ready.
        if access.arrived(Permissions.microphone() == .authorized) { microphoneChanged(settings.value.microphoneUID) }
        let found = ProblemRules.problem(
            canPost: Permissions.canPost(), microphoneAllowed: Permissions.microphone() == .authorized,
            model: loader.status, secureInput: Permissions.secureInputActive(), shortcut: settings.value.shortcut,
            isRecording: model.isRecording, now: model.problem)
        if found != model.problem { model.problem = found }
    }

    private func fix(_ problem: AppModel.Problem) {
        switch problem {
        case .microphone:
            // Allowed but not working: another one can be chosen in Settings.
            if Permissions.microphone() == .authorized { window.show(.settings) } else { setupWindow.show() }
        // Setup explains the setting and offers the relaunch that macOS needs afterwards.
        case .keyAccess: setupWindow.show()
        case .modelMissing: window.show(.models)
        case .secureInput: break
        }
    }

    /// Reads the numbers and the latest texts again, away from the main thread.
    func refresh() {
        guard let store else { return }
        Task { [model] in
            let (stats, recent) = await Task.detached { (try? store.report(now: Date()), try? store.recent(4)) }.value
            if let stats { model.stats = stats }
            if let recent { model.recent = recent }
        }
    }

    /// Asked shortly after opening, then once a day, an hour after a try that failed. The version is the one in Resources/Info.plist.
    private func lookForUpdates() {
        let updates = UpdateController(
            model: model, current: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            newest: { try await LatestRelease.fetch() },
            isOn: { [settings] in settings.value.checkForUpdates },
            isRecording: { [model, meetings] in model.isRecording || meetings.isRecording },
            open: { NSWorkspace.shared.open(LatestRelease.page) })
        watch {
            while !Task.isCancelled {
                await updates.tick()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        // The switch takes the line away, or brings it, at once.
        watch { [settings] in
            for await _ in Observations({ settings.value.checkForUpdates }) { await updates.tick() }
        }
    }

    /// "Today" changes at midnight, in another time zone, and after a night's sleep.
    private func followTheDay() {
        let center = NotificationCenter.default, workspace = NSWorkspace.shared.notificationCenter
        for (from, name) in [
            (center, Notification.Name.NSCalendarDayChanged), (center, .NSSystemTimeZoneDidChange),
            (center, .NSSystemClockDidChange), (workspace, NSWorkspace.didWakeNotification),
        ] {
            from.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.controller.systemWillSleep()
                if let meetings = self?.meetings { Task { await meetings.stop(.sleep) } }
            }
        }
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.meetings.woke() }
        }
    }

    /// A dictation is saved and a meeting stopped before the app goes. False when there is nothing to wait for.
    func saveBeforeQuitting(then quit: @escaping () -> Void) -> Bool { quitting.ask(then: quit) }

    private func sayHistoryIsClosed() {
        let alert = NSAlert()
        alert.messageText = "Your history can't be opened."
        alert.informativeText = "You can still dictate, but nothing is saved. Quitting and opening the app again may help."
        NSApp.activate()
        alert.runModal()
    }

    private func watch(_ work: @escaping @MainActor () async -> Void) { watchers.append(Task { await work() }) }
}

/// Without a database, texts from files are shown until the app quits.
private struct NoLibrary: LibraryStore {
    func files() throws -> [FileText] { [] }
    /// Unreadable, not empty: an empty list would make every kept video look ownerless.
    func fileIDs() throws -> Set<UUID> { throw CocoaError(.fileReadUnknown) }
    func save(_ f: FileText) throws {}
    func deleteFile(_ id: UUID) throws {}
    func meetings() throws -> [Meeting] { [] }
    func save(_ m: Meeting) throws {}
    func deleteMeeting(_ id: UUID) throws {}
}

/// Saves dictations and tells the app when the numbers have changed. Without a database, saving fails.
private final class SavedHistory: DictationStore {
    private struct Closed: Error {}
    private let store: Store?
    private let changed: @Sendable () -> Void

    init(store: Store?, changed: @escaping @Sendable () -> Void) {
        self.store = store
        self.changed = changed
    }

    func save(_ d: Dictation) throws {
        guard let store else { throw Closed() }
        try store.save(d)
        changed()
    }

    func recent(_ limit: Int) throws -> [Dictation] { try store?.recent(limit) ?? [] }
}

@MainActor private enum LoginItem {
    /// Only the installed app opens at login, never a test build.
    static func set(_ on: Bool) {
        guard Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        let service = SMAppService.mainApp
        if on, service.status == .notRegistered {
            try? service.register()
        } else if !on, service.status != .notRegistered {
            try? service.unregister()
        }
    }
}

@MainActor enum Relaunch {
    /// Opens this app again, with the same arguments, once it has quit.
    static func now() {
        let next = Process()
        next.executableURL = URL(filePath: "/bin/sh")
        next.arguments = [
            "-c", "while kill -0 \"$0\" 2>/dev/null; do sleep 0.1; done; app=\"$1\"; shift; exec /usr/bin/open \"$app\" --args \"$@\"",
            String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ] + CommandLine.arguments.dropFirst()
        guard (try? next.run()) != nil else { return }
        NSApp.terminate(nil)
    }
}
