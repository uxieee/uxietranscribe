import AppKit
import Contracts
import Foundation
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// Draws the gallery pages to image files, which works while the screen is locked.
/// Run with `UXIE_PICTURES=<folder>`.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), .serialized, .keyWindow)
struct PictureTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_PICTURES"] ?? "/")

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawSetup(appearance: NSAppearance.Name) async throws {
        let view = NSHostingView(rootView: SetupGallery())
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.contentView = view
        try await draw(window, appearance, to: "setup-\(appearance == .aqua ? "light" : "dark").png")
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawTriedSentence(appearance: NSAppearance.Name) async throws {
        let mac = SetupTests.Mac()
        mac.microphone = .allowed
        (mac.canPost, mac.keyArrived, mac.model) = (true, true, .ready)
        let defaults = MemoryDefaults()
        let flow = SetupFlow(checks: mac.checks, defaults: defaults)
        let setup = SetupWindow(
            flow: flow, actions: SetupActions(), settings: SettingsStore(defaults: defaults), microphones: { [] })
        setup.show()
        await eventually { SetupTests.box(in: setup.window) != nil }
        let box = try #require(SetupTests.box(in: setup.window))
        box.insertText("This is a made-up sentence.", replacementRange: box.selectedRange())
        mac.spoke = true
        await eventually { flow.isFinished }
        try await draw(
            setup.window, appearance, to: "setup-tried-\(appearance == .aqua ? "light" : "dark").png")
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawPages(appearance: NSAppearance.Name) async throws {
        let suffix = appearance == .aqua ? "light" : "dark"
        for (name, view) in [("home", AnyView(HomeGallery())), ("panel", AnyView(PanelGallery())), ("files", AnyView(FilesGallery())), ("meetings", AnyView(MeetingsGallery())), ("meeting-pill", AnyView(MeetingPillGallery())), ("pages", AnyView(PagesGallery()))] {
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            try await draw(window, appearance, to: "\(name)-\(suffix).png")
        }

        // The real window, on each page, with made-up texts in a store of its own.
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-pictures-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let store = try Store(url: data.appending(path: "data.sqlite"), calendar: { .current })
        for (n, text) in MadeUp.texts.enumerated().reversed() {
            try store.save(PagesTests.text(text, at: Date(timeIntervalSinceNow: -600 * Double(n))))
        }
        let library = MadeUpQueue().library
        library.meetings = MadeUpMeetings.list
        let main = MainWindow(
            model: AppModel(), store: store, models: ModelStore(root: data), settings: settings,
            microphones: { [(uid: "usb", name: "USB Microphone")] },
            pages: Set(Page.allCases), library: library)
        for page in Page.allCases {
            main.show(page)
            try await draw(main.window, appearance, to: "window-\(main.window.title.lowercased())-\(suffix).png")
        }

        // Switches and choices take the app's colour only in the window that is in use.
        let view = NSHostingView(
            rootView: SettingsPage(
                settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in })
            ).background(Color.page).tint(Color.voice).frame(width: 792, height: 560, alignment: .top))
        let window = ActiveLooking(
            contentRect: CGRect(x: 0, y: 0, width: 792, height: 560), styleMask: .titled, backing: .buffered,
            defer: false)
        window.contentView = view
        try await draw(window, appearance, to: "settings-in-use-\(suffix).png")
    }

    /// A meeting with a screen recording, and the Settings page with its switch in each state. The window is
    /// photographed by macOS, because the picture is a video layer that drawing the views would leave empty.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawVideo(appearance: NSAppearance.Name) async throws {
        let suffix = appearance == .aqua ? "light" : "dark"
        let film = FileManager.default.temporaryDirectory.appending(path: "uxie-pictures-film-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: film) }
        try FileManager.default.createDirectory(at: film, withIntermediateDirectories: true)
        try MeetingsPageTests.tone(seconds: 6, to: film.appending(path: "me.mov"))
        try await MadeUpFilm.write(seconds: 6, to: film.appending(path: "screen.mov"))
        // The normal window, and the smallest one with both notices a meeting can have.
        for (size, width, height, notices) in [("", 792.0, 690.0, false), ("-smallest", 632.0, 560.0, true)] {
            var meetings = MadeUpMeetings.list
            meetings[0].hasVideo = true
            if notices { (meetings[0].missing, meetings[0].stopReason) = ([.them], .silence) }
            let library = Library()
            library.meetings = meetings
            let model = MeetingsModel(library: library, actions: MeetingActions(folder: { _ in film }), showsVideo: true)
            let page = NSHostingView(
                rootView: MeetingsPage(model: model).frame(width: width, height: height)
                    .background(Color.page).tint(Color.voice))
            let window = NSWindow(
                contentRect: CGRect(x: 40, y: 40, width: width, height: height), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: appearance)
            // On the screen, or macOS can't photograph it, but behind every other window.
            window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
            window.contentView = page
            window.orderFrontRegardless()
            defer { window.close() }
            await eventually { model.player.hasPicture }
            model.jump(to: 2.5)
            try await Task.sleep(for: .seconds(1))
            let shot = Process()
            shot.executableURL = URL(filePath: "/usr/sbin/screencapture")
            let file = folder.appending(path: "meeting-video\(size)-\(suffix).png")
            shot.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", file.path]
            try shot.run()
            shot.waitUntilExit()
            #expect(FileManager.default.fileExists(atPath: file.path))
        }

        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        for (name, access) in [("off", ScreenAccess.unknown), ("refused", .refused), ("restart", .needsRestart)] {
            // The messages show only while the switch is on.
            settings.value.recordScreen = name != "off"
            let view = NSHostingView(
                rootView: SettingsPage(
                    settings: settings, microphones: [], recorder: ShortcutRecorder(onCapturing: { _ in }),
                    showsScreenSwitch: true, screenAccess: { access }, section: .meetings
                ).background(Color.page).tint(Color.voice).frame(width: 792, height: 640, alignment: .top))
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 792, height: 640), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.contentView = view
            try await draw(window, appearance, to: "settings-screen-\(name)-\(suffix).png")
        }
    }

    /// The two real floating pills where they put themselves on this Mac's screen, drawn from their own views.
    /// Neither takes the keyboard.
    @Test(arguments: [PillPlacement.top, .bottom])
    func drawBothPills(placement: PillPlacement) async throws {
        let model = AppModel()
        let library = Library()
        let meeting = MeetingPillPanel(library: library, actions: MeetingActions())
        let pill = PillPanel(model: model)
        meeting.update(placement: placement)
        pill.update(placement: placement)
        library.live = MadeUpMeetings.live(nil)
        model.levels = (0..<24).map { Float(abs(sin(Double($0) * 0.4))) }
        (model.pill, model.isRecording) = (.recording, true)
        defer {
            library.live = nil
            model.pill = .hidden
            pill.window.orderOut(nil)
            meeting.window.orderOut(nil)
        }
        try await Task.sleep(for: .seconds(1))
        let windows = [pill.window, meeting.window]
        let visible = windows.allSatisfy { $0.isVisible }
        try #require(visible)
        let capsule = { (window: NSWindow) in window.frame.insetBy(dx: Floating.margin, dy: Floating.margin) }
        #expect(!capsule(pill.window).intersects(capsule(meeting.window)))
        let keyed = windows.contains { $0.isKeyWindow }
        #expect(!keyed)
        let union = pill.window.frame.union(meeting.window.frame).insetBy(dx: -20, dy: -20)
        let parts = try windows.map { window in
            let view = try #require(window.contentView)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            return (image, window.frame.offsetBy(dx: -union.minX, dy: -union.minY))
        }
        let canvas = NSImage(size: union.size, flipped: false) { all in
            NSColor.gray.setFill()
            all.fill()
            for (image, frame) in parts { image.draw(in: frame) }
            return true
        }
        let whole = try #require(canvas.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try #require(whole.representation(using: .png, properties: [:]))
            .write(to: folder.appending(path: "both-pills-\(placement == .top ? "top" : "bottom").png"))
    }

    /// The real menu bar panel, with no meeting and during one. Shown without taking the keyboard.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawMenuPanel(appearance: NSAppearance.Name) async throws {
        for (name, live) in [("idle", nil), ("meeting", MadeUpMeetings.live(nil))] {
            let library = Library()
            library.live = live
            let item = StatusItem(
                model: MadeUp.model(), open: { _ in }, fix: { _ in }, stop: {}, pages: Set(Page.allCases),
                library: library)
            defer { NSStatusBar.system.removeStatusItem(item.item) }
            let view = try #require(item.panel.contentView)
            item.panel.setContentSize(view.fittingSize)
            try await draw(
                item.panel, appearance, to: "menu-panel-\(name)-\(appearance == .aqua ? "light" : "dark").png")
        }
    }

    /// The Files page while a name is being typed, on a finished file and on one being transcribed.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawRenaming(appearance: NSAppearance.Name) async throws {
        for (name, index) in [("done", 2), ("working", 1)] {
            let library = MadeUpQueue().library
            let model = FilesModel(library: library, actions: FileActions())
            let view = NSHostingView(
                rootView: FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults()))
                    .frame(width: 792, height: 640, alignment: .top).background(Color.page).tint(Color.voice))
            let window = ActiveLooking(
                contentRect: CGRect(x: -6_000, y: 0, width: 792, height: 640), styleMask: .borderless, backing: .buffered,
                defer: false)
            window.contentView = view
            window.orderFrontRegardless()
            // After the page has appeared, which clears any renaming.
            try await Task.sleep(for: .milliseconds(300))
            model.startRenaming(library.files[index])
            model.newName = "Made-up interview"
            try await draw(window, appearance, to: "renaming-\(name)-\(appearance == .aqua ? "light" : "dark").png")
        }
    }

    /// The real window on Home, photographed by macOS behind every other window, so shadows and the sky are real.
    @Test func drawOpenHome() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-open-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let store = try Store(url: data.appending(path: "data.sqlite"), calendar: { .current })
        for (n, text) in MadeUp.texts.enumerated().reversed() {
            try store.save(PagesTests.text(text, at: Date(timeIntervalSinceNow: -600 * Double(n))))
        }
        // Words on the days before, for the chart. Older than the five texts, so none of them shows.
        for (days, words) in [(1, 2_710), (2, 1_890), (3, 2_280), (4, 560), (5, 310), (6, 1_420)] {
            let day = Date(timeIntervalSinceNow: -86_400 * Double(days))
            try store.save(Dictation(id: UUID(), createdAt: day, seconds: Double(words) / 2.4, words: words, text: "Earlier"))
        }
        let model = MadeUp.model()
        let main = MainWindow(
            model: model, store: store, models: ModelStore(root: data), settings: settings, microphones: { [] },
            pages: Set(Page.allCases))
        model.stats = MadeUp.model().stats
        main.window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        defer { main.window.close() }
        func photograph(_ name: String) async throws {
            // On the screen, or macOS can't photograph it, but behind every other window.
            main.window.setFrameOrigin(NSPoint(x: 40, y: 40))
            main.window.orderFrontRegardless()
            try await Task.sleep(for: .seconds(1))
            main.models.statuses[settings.value.model] = .ready
            try await Task.sleep(for: .seconds(1))
            let shot = Process()
            shot.executableURL = URL(filePath: "/usr/sbin/screencapture")
            let file = folder.appending(path: name)
            try? FileManager.default.removeItem(at: file)
            shot.arguments = ["-x", "-o", "-l", "\(main.window.windowNumber)", file.path]
            try shot.run()
            shot.waitUntilExit()
            // With the screen locked macOS photographs nothing: the views draw themselves, without the window's
            // own buttons.
            if !FileManager.default.fileExists(atPath: file.path) {
                let view = try #require(main.window.contentView)
                let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                try #require(image.representation(using: .png, properties: [:])).write(to: file)
            }
        }
        try await photograph("home.png")
        let drawn = Drawn(main.window)
        try await drawn.read()
        try drawn.click("See stats")
        try await photograph("home-stats.png")
        main.place.page = .models
        try await photograph("models.png")
        main.models.statuses[.phonon2] = .downloading(0.38)
        main.models.statuses[.v3] = .failed("Download failed. Try again.")
        try await Task.sleep(for: .milliseconds(300))
        try await photograph("models-busy.png")
        main.place.page = .settings
        try await photograph("settings-dictation.png")
        for (words, name) in [("Recording pill", "settings-pill.png"), ("Login and updates", "settings-app.png")] {
            let page = Drawn(main.window)
            try await page.read()
            try page.click(words)
            try await photograph(name)
        }
    }

    /// Every page and state of the new look at three window sizes, with macOS set to dark, which the app ignores.
    @Test(arguments: [(820.0, 560.0), (1_080.0, 700.0), (1_512.0, 945.0)])
    func drawOpenStates(width: Double, height: Double) async throws {
        let before = NSApp?.appearance
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer { NSApplication.shared.appearance = before }
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-states-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: data) }
        let long = String(repeating: "A made-up sentence that goes on for a while. ", count: 40)
        for (state, texts) in [("home", MadeUp.texts), ("empty", []), ("long", [long] + MadeUp.texts.prefix(4))] {
            let store = try Store(url: data.appending(path: "\(state).sqlite"), calendar: { .current })
            for (n, text) in texts.enumerated().reversed() {
                // The last one is from the day before, which says so where the time would be.
                let age = n == 4 ? 86_400 : 600 * Double(n)
                try store.save(PagesTests.text(text, at: Date(timeIntervalSinceNow: -age)))
            }
            let main = MainWindow(
                model: AppModel(), store: store, models: ModelStore(root: data), settings: settings,
                microphones: { [] }, pages: Set(Page.allCases))
            main.window.setContentSize(CGSize(width: width, height: height))
            defer { main.window.close() }
            func photograph(_ name: String) async throws {
                try await take(main, "\(name)-\(Int(width)).png")
            }
            try await photograph("state-\(state)")
            if state == "long" {
                main.history.toggle(try #require(main.history.items.first).id)
                try await photograph("state-open")
                main.history.asksToDeleteAll = true
                try await photograph("state-question")
                main.history.asksToDeleteAll = false
                main.history.open()
                settings.value.mode = .hold
                settings.value.shortcut = .combo(keyCode: 49, modifiers: 0x40000 | 0x80000)
                try await photograph("state-long-key")
                settings.value = AppSettings()
            }
            if state == "home" {
                for page in [Page.models, .settings] {
                    main.place.page = page
                    try await photograph("state-\(page.title.lowercased())")
                }
            }
        }
    }

    /// The window as macOS photographs it, behind every other one; drawn from its views when the screen is locked.
    private func take(_ main: MainWindow, _ name: String) async throws {
        main.window.level = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1)
        main.window.setFrameOrigin(NSPoint(x: 10, y: 10))
        main.window.orderFrontRegardless()
        try await Task.sleep(for: .seconds(2))
        let file = folder.appending(path: name)
        try? FileManager.default.removeItem(at: file)
        let shot = Process()
        shot.executableURL = URL(filePath: "/usr/sbin/screencapture")
        shot.arguments = ["-x", "-o", "-l", "\(main.window.windowNumber)", file.path]
        try shot.run()
        shot.waitUntilExit()
        if !FileManager.default.fileExists(atPath: file.path) {
            let view = try #require(main.window.contentView)
            let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: image)
            try #require(image.representation(using: .png, properties: [:])).write(to: file)
        }
    }

    /// Draws as the window in use does, also while the screen is locked.
    private final class ActiveLooking: NSWindow {
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        @objc func hasKeyAppearance() -> Bool { true }
        @objc func hasMainAppearance() -> Bool { true }
    }

    private func draw(_ window: NSWindow, _ appearance: NSAppearance.Name, to name: String) async throws {
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.orderFrontRegardless()
        try await Task.sleep(for: .milliseconds(400))
        let view = try #require(window.contentView)
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        #expect(image.pixelsWide >= 360)
        try #require(image.representation(using: .png, properties: [:])).write(to: folder.appending(path: name))
        window.close()
    }
}

/// The menu bar window from its views, so no window on the screen and no keyboard. `UXIE_PICTURES=<folder>`.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), .serialized)
struct PanelPictureTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_PICTURES"] ?? "/")

    /// The menu bar icon at its own size on both kinds of display, then blown up, on a light and a dark bar.
    @Test func drawOpenIcon() throws {
        let sheet = NSImage(size: CGSize(width: 360, height: 180), flipped: false) { _ in
            for (row, bar) in [NSColor(white: 0.93, alpha: 1), NSColor(white: 0.16, alpha: 1)].enumerated() {
                bar.setFill()
                CGRect(x: 0, y: row * 90, width: 360, height: 90).fill()
                NSGraphicsContext.current?.imageInterpolation = .none
                for (column, recording) in [false, true].enumerated() {
                    let left = CGFloat(column) * 180 + 20
                    let y = CGFloat(row) * 90 + 9
                    MenuBarIcon.image(isRecording: recording).draw(in: CGRect(x: left, y: y + 27, width: 18, height: 18))
                    MenuBarIcon.image(isRecording: recording).draw(in: CGRect(x: left + 40, y: y, width: 72, height: 72))
                }
            }
            return true
        }
        let data = try #require(sheet.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        try #require(data.representation(using: .png, properties: [:])).write(to: folder.appending(path: "icon.png"))
    }

    /// The setup's steps, as their views draw them.
    @Test func drawOpenSetup() async throws {
        let states: [(String, MicrophoneAccess, Bool, ModelStatus, Bool)] = [
            ("setup-1", .notAsked, false, .absent, false), ("setup-2", .allowed, false, .absent, false),
            ("setup-3", .allowed, true, .downloading(0.38), false), ("setup-4", .allowed, true, .ready, false),
            ("setup-done", .allowed, true, .ready, true),
        ]
        for (name, microphone, keys, model, spoke) in states {
            let defaults = MemoryDefaults()
            let flow = SetupFlow(
                checks: SetupChecks(
                    microphone: { microphone }, keyAccess: { KeyAccess(canPost: keys, keyArrived: keys) },
                    model: { model }, tryIt: { spoke }),
                defaults: defaults)
            await flow.refresh()
            let settings = SettingsStore(defaults: defaults)
            let view = SetupView(
                flow: flow, actions: SetupActions(), settings: settings, microphones: { [] }, clipboardBlocked: false)
            try await write(view, width: SetupView.width, to: "\(name).png")
        }
    }

    /// Every state of both pills, on the sky.
    @Test func drawOpenPills() async throws {
        let model = AppModel()
        model.elapsed = 7
        model.levels = (0..<24).map { Float(abs(sin(Double($0) * 0.7))) }
        let dictation: [PillState] = [
            .ready, .waitingForSound, .recording, .loadingModel, .transcribing, .pasted(words: 24),
            .message("Using MacBook Pro Microphone"), .message("Couldn't open the microphone."), .message("No speech heard"),
            .message("Couldn't transcribe that. Please try again."),
            .message("Stopped after 5 quiet minutes. Saved to History."),
            .message("Nowhere to paste. Copied, so press ⌘V."), .message("Password field. Copied instead."),
            .message("Can't paste. Text is on the clipboard."), .message("Couldn't save to History."),
        ]
        let notices: [MeetingNotice] = [
            .noSoundYet, .blocked, .lost(.me), .lost(.them), .cannotSave(.them), .voiceLeftOut, .stopped(.sleep), .noMicrophone,
            .nothingToRecord, .lowDisk,
        ]
        let levels = model.levels
        let meetings = [LiveMeeting(isRecording: true, elapsed: 768, me: levels, them: levels, notice: nil)]
            + notices.map { notice in
                let over = [MeetingNotice.stopped(.sleep), .nothingToRecord, .lowDisk, .noMicrophone].contains(notice)
                return LiveMeeting(
                    isRecording: !over, elapsed: 768, me: levels, them: levels, notice: notice)
            }
        let sheet = VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(dictation.enumerated()), id: \.offset) { PillView(state: $0.element, model: model) }
            ForEach(Array(meetings.enumerated()), id: \.offset) {
                MeetingPillView(live: $0.element, actions: MeetingActions())
            }
        }
        .padding(20)
        .frame(width: 620, alignment: .leading)
        .background(Color.sky2)
        try await write(sheet, width: 620, to: "pills.png")
    }

    /// The view at its own height, drawn off the screen.
    private func write(_ view: some View, width: CGFloat, to name: String) async throws {
        let height = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 4_000)).height
        let drawn = Drawn(view, width: width, height: height.rounded(.up))
        defer { drawn.close() }
        try await Task.sleep(for: .milliseconds(600))
        let content = try #require(drawn.window.contentView)
        content.layoutSubtreeIfNeeded()
        let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:])).write(to: folder.appending(path: name))
    }

    @Test func drawOpenPanel() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let recording = Library()
        recording.live = LiveMeeting(isRecording: true, elapsed: 768, me: [], them: [], notice: nil)
        let parts = PanelSettingsParts(
            settings: settings, microphones: { [("made-up", "USB Microphone")] },
            recorder: ShortcutRecorder(onCapturing: { _ in }), showsScreenSwitch: true)
        settings.value.microphoneUID = "made-up"
        for (name, problem, texts, library, showsSettings) in [
            ("panel", AppModel.Problem?.none, MadeUp.texts, Library(), false),
            ("panel-problem", .microphone, MadeUp.texts, Library(), false),
            ("panel-recording", nil, MadeUp.texts, recording, false),
            ("panel-empty", nil, [], Library(), false),
            ("panel-settings", nil, MadeUp.texts, Library(), true),
        ] {
            let model = MadeUp.model(texts: texts, problem: problem)
            let place = PanelPlace()
            place.showsSettings = showsSettings
            let view = PanelView(
                model: model, pages: Set(Page.allCases), library: library, settings: parts, place: place)
            let height = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: PanelView.width, height: 2_000)).height
            let drawn = Drawn(view, width: PanelView.width, height: height.rounded(.up))
            defer { drawn.close() }
            try await Task.sleep(for: .milliseconds(600))
            let content = try #require(drawn.window.contentView)
            content.layoutSubtreeIfNeeded()
            let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
            content.cacheDisplay(in: content.bounds, to: image)
            try #require(image.representation(using: .png, properties: [:])).write(to: folder.appending(path: "\(name).png"))
        }
    }
}
