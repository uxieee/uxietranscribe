import AVFoundation
import AppKit
import Contracts
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

/// The kept video on the Files page. What the app does with a copy is stood in for: the page is asked what it asks
/// the app, and what it shows for each thing the app can say.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct FilesVideoTests {
    /// The app's side of the page: what it was asked, and what the library says after.
    @MainActor final class App {
        let library = Library()
        var asked: [String] = []
        var shown: [URL] = []
        /// The added file isn't there any more.
        var originalIsGone = false

        var actions: FileActions {
            FileActions(
                cancel: { [self] _ in asked.append("cancel") },
                delete: { [self] id in
                    asked.append("delete")
                    library.files.removeAll { $0.id == id }
                },
                look: { [self] _ in asked.append("look") },
                lookAtOriginal: { [self] id in
                    asked.append("lookAtOriginal")
                    library.videos[id]?.originalGone = originalIsGone
                },
                keep: { [self] id, on in
                    asked.append(on ? "keep on" : "keep off")
                    if on {
                        library.videos[id]?.state = originalIsGone ? .gone : .copying
                    } else {
                        library.videos[id]?.state = .offered
                        library.videos[id]?.copy = nil
                    }
                },
                removeLeftOver: { [self] id in
                    asked.append("remove left over")
                    library.leftOverVideos.removeAll { $0.id == id }
                },
                showInFinder: { [self] in shown.append($0) },
                again: { [self] _ in asked.append("again") })
        }
    }

    static let words = [
        Paragraph(start: 0, speaker: nil, text: "The first made up line."),
        Paragraph(start: 2, speaker: nil, text: "The second made up line."),
    ]

    static func file(_ name: String = "Team call.mp4", _ state: WorkState = .done, timed: Bool = true) -> FileText {
        let done = state == .done
        return FileText(
            id: UUID(), url: URL(filePath: "/Made Up/\(name)"), addedAt: Date(), state: state,
            text: done ? words.map(\.text).joined(separator: " ") : "", paragraphs: done && timed ? words : [],
            original: FileFacts(size: 1_200_000_000, changed: Date(timeIntervalSinceReferenceDate: 0)))
    }

    static func video(
        _ state: KeptVideo.State = .offered, copy: URL? = nil, picture: Bool = true, changed: URL? = nil
    ) -> KeptVideo {
        KeptVideo(state: state, bytes: 1_200_000_000, copy: copy, hasPicture: picture, changedCopy: changed)
    }

    /// A copy that need not be there: nothing that uses it opens it.
    static let nowhere = URL(filePath: "/Made Up/Videos/Team call.mp4")

    private func model(_ file: FileText, _ video: KeptVideo?) -> (FilesModel, App) {
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = video
        return (FilesModel(library: app.library, actions: app.actions), app)
    }

    /// The app's window on Files, far off the screen.
    @MainActor private final class Shown {
        let app: App
        let main: MainWindow
        let dictation = AppModel()
        let drawn: Drawn
        private let clean: () -> Void

        /// - Parameter store: With one, the window has folders.
        init(_ app: App, store: Store? = nil, size: CGSize = CGSize(width: 1_080, height: 700)) throws {
            self.app = app
            let (settings, clean) = try PagesTests.settings()
            self.clean = clean
            main = MainWindow(
                model: dictation, store: store, models: .init(root: FileManager.default.temporaryDirectory),
                settings: settings, microphones: { [] }, pages: Set(Page.allCases), library: app.library,
                files: app.actions)
            main.files.player.player.isMuted = true
            main.place.page = .files
            main.window.setContentSize(size)
            // A titled window put far off the screen is moved back onto one as it comes to the front.
            main.window.styleMask = .borderless
            drawn = Drawn(main.window)
        }

        var files: FilesModel { main.files }
        var said: String { drawn.lines.map(\.text).joined(separator: " ") }

        /// Waits until those words are drawn, or gone: a question fades in and out, late on a busy Mac.
        func comes(_ words: String, _ wanted: Bool = true) async throws -> Bool {
            let limit = ContinuousClock.now + .seconds(20)
            var looks = 0
            while true {
                try await drawn.read()
                looks += 1
                if said.localizedCaseInsensitiveContains(words) == wanted { return true }
                if looks >= 10, ContinuousClock.now > limit { return false }
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        func close() {
            drawn.close()
            clean()
        }
    }

    // MARK: Transcribe again

    /// Only a finished file with a kept copy can be read again: the added file is never read for it.
    @Test func theDotsOfAFinishedFileWithAKeptCopyTranscribeItAgain() throws {
        let cases: [(WorkState, KeptVideo?, Bool)] = [
            (.done, Self.video(.kept, copy: Self.nowhere), true), (.done, Self.video(), false), (.done, nil, false),
            (.failed("Made up."), Self.video(.kept, copy: Self.nowhere), false),
            (.waiting, Self.video(.kept, copy: Self.nowhere), false),
        ]
        for (state, video, offered) in cases {
            let file = Self.file("Team call.mp4", state)
            let (model, app) = model(file, video)
            let menu = model.menu(for: file)
            let index = menu.items.firstIndex { $0.title == "Transcribe again" }
            #expect((index != nil) == offered, "\(state) \(menu.items.map(\.title))")
            if let index {
                let item = menu.items[index]
                _ = item.target?.perform(item.action, with: item)
                #expect(app.asked == ["again"])
            }
        }
    }

    /// While it runs again the copy is being read, so there is no switch to take it away. Cancel gives the text back.
    @Test(arguments: [false, true]) func thereIsNoKeepSwitchWhileItRunsAgain(waits: Bool) async throws {
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video(.kept, copy: Self.nowhere)
        app.library.transcribingAgain = [file.id]
        app.library.files[0].state = waits ? .waiting : .working(0.4)
        let shown = try Shown(app)
        defer { shown.close() }
        #expect(try await shown.comes(waits ? "Waiting" : "Transcribing with"))
        #expect(shown.said.contains("Cancel"), "\(shown.said)")
        #expect(!shown.said.contains("Keep the video"), "\(shown.said)")
        shown.files.press(.cancel, on: app.library.files[0])
        #expect(app.asked.last == "cancel")
    }

    /// A run that failed leaves the old text, with why over it.
    @Test(arguments: [true, false]) func aRunThatFailedIsSaidOverTheOldText(copyIsThere: Bool) async throws {
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = copyIsThere ? Self.video(.kept, copy: Self.nowhere) : Self.video(.gone)
        app.library.againProblems[file.id] = "Made up: that didn't work."
        let shown = try Shown(app)
        defer { shown.close() }
        #expect(try await shown.comes("Made up: that didn't work."))
        #expect(shown.said.contains("The first made up line"), "\(shown.said)")
        // Without a copy there is nothing to read again.
        #expect(shown.said.contains("Try again") == copyIsThere, "\(shown.said)")
    }

    // MARK: The added file

    /// Merely looking at the added file can make macOS ask for another disk.
    @Test func theAddedFileIsLookedAtOnlyOnAPress() async throws {
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video()
        let shown = try Shown(app)
        defer { shown.close() }
        #expect(try await shown.comes("Keep the video with the transcript"))
        #expect(try await shown.comes("left out of Time Machine"))
        #expect(shown.said.contains("1.2 GB"), "the size is said before anything is copied")
        #expect(!app.asked.isEmpty && app.asked.allSatisfy { $0 == "look" }, "\(app.asked)")

        app.originalIsGone = true
        #expect(!shown.said.contains("isn't there"))
        shown.files.keep(file, true)
        #expect(app.asked.last == "keep on")
        #expect(try await shown.comes("The original isn't there any more."))
    }

    @Test func whatStandsInTheWayIsSaid() {
        func note(_ state: KeptVideo.State, pressed: Bool = false) -> String? {
            KeepRow.note(Self.video(state), wasPressed: pressed)
        }
        #expect(note(.offered) == nil)
        #expect(note(.copying) == nil)
        #expect(note(.waitsForMeeting) == "Waits for the meeting to end")
        #expect(note(.noSpace) == "Not enough space to keep the video.")
        #expect(note(.failed) == "The video couldn't be kept.")
        #expect(note(.gone) == "The video wasn't kept: the original is gone.")
        #expect(note(.gone, pressed: true) == "The original isn't there any more.")
        #expect(note(.changed, pressed: true) == "The original isn't there any more.")
        #expect(KeepRow.note(Self.video(.noSpace, picture: false), wasPressed: false) == "Not enough space to keep the recording.")
        for state: KeptVideo.State in [.waiting, .waitsForMeeting, .copying, .kept] { #expect(KeepRow.isOn(state)) }
        for state: KeptVideo.State in [.offered, .noSpace, .failed, .gone, .changed] { #expect(!KeepRow.isOn(state)) }
    }

    // MARK: Asking

    @Test(arguments: [false, true]) func removingAsksFirstAndSaysWhenTheOriginalIsGone(gone: Bool) {
        let file = Self.file()
        let (model, app) = model(file, Self.video(.kept, copy: Self.nowhere))
        app.originalIsGone = gone
        model.askToRemove(file.id)
        #expect(app.asked == ["lookAtOriginal"], "looked at, and nothing removed")
        let asked = model.removeQuestion(file.id)
        #expect(asked.title == "Remove the video?")
        #expect(asked.detail.contains("“Team call.mp4”"))
        #expect(asked.detail.contains("only copy") == gone)
        model.removeVideo()
        #expect(app.asked == ["lookAtOriginal", "keep off"])
        #expect(model.removing == nil)
        model.removeVideo()
        #expect(app.asked.count == 2, "one answer removes once")
    }

    @Test(arguments: [false, true]) func deletingAFileWithAKeptVideoAsksAndNamesIt(gone: Bool) {
        // Without words to lose, too: the copy may be the only one there is.
        let file = Self.file("Team call.mp4", .failed("Made up."))
        let (model, app) = model(file, Self.video(.kept, copy: Self.nowhere))
        app.originalIsGone = gone
        model.press(.delete, on: file)
        #expect(app.asked == ["lookAtOriginal"])
        #expect(model.deleting == file.id)
        #expect(model.deleteDetail().contains("kept video of “Team call.mp4”"))
        #expect(model.deleteDetail().contains("only copy") == gone)
        #expect(model.deleteDetail().contains("Your file stays where it is.") != gone)
        model.delete()
        #expect(app.asked == ["lookAtOriginal", "delete"])
    }

    @Test(arguments: [false, true]) func theSwitchOffAsksOnlyWhenTheCopyIsTheLastOne(gone: Bool) {
        let file = Self.file("Team call.mp4", .working(0.4))
        let (model, app) = model(file, Self.video(.kept, copy: Self.nowhere))
        app.originalIsGone = gone
        model.keep(file, false)
        #expect(app.asked == (gone ? ["lookAtOriginal"] : ["lookAtOriginal", "keep off"]))
        #expect(model.removing == (gone ? file.id : nil))
    }

    /// Half a copy is nothing to lose.
    @Test func theSwitchOffBeforeTheCopyIsWholeAsksNothing() {
        let file = Self.file("Team call.mp4", .working(0.4))
        let (model, app) = model(file, Self.video(.copying))
        model.keep(file, false)
        #expect(app.asked == ["keep off"])
        #expect(model.removing == nil)
    }

    @Test func theQuestionIsOnThePageAndItsAnswerRemoves() async throws {
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video(.kept, copy: Self.nowhere)
        app.originalIsGone = true
        let shown = try Shown(app)
        defer { shown.close() }
        #expect(try await shown.comes("Kept in the app, 1.2 GB"))
        try shown.drawn.click("Remove the video")
        #expect(try await shown.comes("this is the only copy"))
        #expect(!app.asked.contains("keep off"))
        // The second click of a double click lands beside the card, and is no answer.
        #expect(shown.files.removing == file.id)
        try await shown.drawn.settle()
        try shown.drawn.click(at: try #require(shown.drawn.lines.first { $0.text == "Remove" }?.at))
        #expect(app.asked.last == "keep off")
        #expect(try await shown.comes("this is the only copy", false))
    }

    /// A right-click on the row offers what there is to remove, and asks first.
    @Test(arguments: [true, false]) func aRightClickOnTheRowOffersRemove(kept: Bool) async throws {
        let file = Self.file("talk.mp4")
        let (model, app) = model(file, Self.video(kept ? .kept : .offered, copy: kept ? Self.nowhere : nil))
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 640)
        defer { drawn.close() }
        try await drawn.read()
        let name = try #require(drawn.lines.filter { $0.text.contains("talk.mp4") }.min { $0.at.x < $1.at.x })
        let click = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: name.at, modifierFlags: [], timestamp: 0,
                windowNumber: drawn.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        // Asked the way a click asks: the view under the pointer, then the ones it lies in.
        var under: NSView? = drawn.window.contentView?.hitTest(name.at)
        while let view = under, view.menu(for: click) == nil { under = view.superview }
        let menu = try #require(under?.menu(for: click), "no menu")
        #expect(menu.items.map(\.title) == (kept ? ["Rename", "Remove the video"] : ["Rename"]))
        guard let item = menu.items.firstIndex(where: { $0.title == "Remove the video" }) else { return }
        menu.performActionForItem(at: item)
        await eventually { model.removing != nil }
        #expect(model.removing == file.id)
        // "look" is the page's own, asked as it appears.
        #expect(app.asked.filter { $0 != "look" } == ["lookAtOriginal"], "nothing is removed before the answer")
    }

    // MARK: A copy changed outside the app

    /// The changed video is a real one, so it would play if the page opened it. Said while the file is transcribed or
    /// waits, too, where the switch would otherwise stand.
    @Test(arguments: [WorkState.done, .working(0.4), .waiting])
    func aChangedCopyIsSaidAndShownAndNothingElse(_ state: WorkState) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let theirs = try await Self.film(in: folder)
        let file = Self.file("Team call.mp4", state)
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video(.copyChanged, changed: theirs)
        let shown = try Shown(app)
        defer { shown.close() }
        #expect(try await shown.comes("The kept video was changed outside the app."))
        #expect(!shown.said.contains("Remove the video"))
        #expect(!shown.said.contains("Keep the video"))
        try shown.drawn.click("Show in Finder")
        #expect(app.shown == [theirs])
        await eventually { shown.files.player.hasSound }
        #expect(!shown.files.player.hasSound, "it was opened")
        shown.files.play()
        #expect(!shown.files.player.isPlaying)
        #expect(shown.drawn.find(PictureView.self).isEmpty)
    }

    /// Deleting the text leaves a changed video where it is, and says so.
    @Test func deletingSaysThatTheChangedVideoStays() {
        let file = Self.file()
        let (model, app) = model(file, Self.video(.copyChanged, changed: Self.nowhere))
        model.press(.delete, on: file)
        #expect(model.deleting == file.id)
        #expect(model.deleteDetail().contains("Your file stays where it is."))
        #expect(model.deleteDetail().contains("So does the video that was changed outside the app."))
        model.delete()
        #expect(app.asked == ["delete"], "nothing is asked of the video")
    }

    // MARK: The page's states, as the approved pictures show them

    @Test(arguments: ["transcribing", "finished, no copy", "video above the text", "a sound file"])
    func thePageShowsTheKeptVideo(_ what: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let isSound = what == "a sound file"
        let file = Self.file(
            isSound ? "Voice note.m4a" : "Team call.mp4", what == "transcribing" ? .working(0.4) : .done)
        let app = App()
        app.library.files = [file]
        switch what {
        case "transcribing": app.library.videos[file.id] = Self.video(.copying)
        case "finished, no copy": app.library.videos[file.id] = Self.video()
        case "a sound file":
            let sound = folder.appending(path: "sound.m4a")
            try MeetingsPageTests.tone(seconds: 6, to: sound)
            app.library.videos[file.id] = Self.video(.kept, copy: sound, picture: false)
        default: app.library.videos[file.id] = Self.video(.kept, copy: try await Self.film(in: folder))
        }
        let shown = try Shown(app)
        defer { shown.close() }
        shown.files.showsTimes = what == "video above the text"
        let words =
            switch what {
            case "transcribing": "Copying 1.2 GB"
            case "finished, no copy": "Keep the video with the transcript"
            case "a sound file": "Kept in the app"
            default: "Remove the video"
            }
        #expect(try await shown.comes(words))
        if what == "video above the text" || isSound {
            await eventually { shown.files.player.hasSound }
            // On the second line, so that it is the one marked.
            shown.files.jump(to: 2)
            #expect(try await shown.comes("0:02"))
        }
        #expect(shown.drawn.find(PictureView.self).isEmpty == (what != "video above the text"))
        try shown.drawn.keep(what.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: " ", with: "-"))
    }

    /// The list is narrowest there, and both words are still read whole.
    @Test func theWordsUnderAVideoAreWholeInTheSmallestWindow() async throws {
        let file = Self.file("notes.m4a")
        let app = App()
        app.library.files = [file]
        app.library.leftOverVideos = [
            LeftOverVideo(id: UUID(), url: URL(filePath: "/Made Up/Videos/Old demo.mp4"), bytes: 340_000_000),
        ]
        let shown = try Shown(app, size: CGSize(width: 820, height: 560))
        defer { shown.close() }
        #expect(try await shown.comes("Show in Finder"), "\(shown.said)")
        #expect(shown.said.contains("Remove"))
        try shown.drawn.keep("videos-without-a-transcript-820")
    }

    // MARK: One name at a time

    /// The fields for speakers' names are of the one set too.
    @Test func aSpeakersFieldAndATitleCloseEachOther() throws {
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        let shown = try Shown(app)
        defer { shown.close() }
        let line = SpeakersModel.Naming(recording: file.id, speaker: 1, start: 0)
        shown.files.startRenaming(file)
        shown.main.speakers.startNaming(line, as: nil)
        #expect(shown.files.renaming == nil)
        #expect(shown.main.speakers.naming == line)
        shown.files.startRenaming(file)
        #expect(shown.main.speakers.naming == nil)
        #expect(shown.files.renaming == file.id)
    }

    // MARK: The pointer

    /// The fill under the pointer, on everything of the kept video that can be clicked. The hand can't be asked of
    /// a SwiftUI view off the screen: the next test reads it where the controls are made.
    @Test func everyNewControlOfTheKeptVideoAnswersThePointer() async throws {
        func shows(_ view: some View, at place: (HoverTests.Pointing) async throws -> CGPoint) async throws -> Bool {
            let shown = try await HoverTests.Pointing(
                view.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.sky)
                    .foregroundStyle(Color.ink), width: 480, height: 200)
            defer { shown.close() }
            let point = try await place(shown)
            try await shown.away()
            let before = try shown.pixels()
            try await shown.settle(at: point) { try shown.pixels() != before }
            return try shown.pixels() != before
        }
        func words(_ words: String) -> (HoverTests.Pointing) async throws -> CGPoint {
            { shown in
                let box = try await shown.find(words)
                return CGPoint(x: box.midX, y: box.midY)
            }
        }
        let left = LeftOverRows(
            videos: [LeftOverVideo(id: UUID(), url: URL(filePath: "/Made Up/Old demo.mp4"), bytes: 340_000_000)],
            show: { _ in }, remove: { _ in }
        ).frame(width: 240)
        #expect(try await shows(left, at: words("Show in Finder")))
        #expect(try await shows(left, at: words("Remove")))
        // The switch stands after the longer of the two lines, half way down them.
        let keep = KeepRow(video: Self.video(), wasPressed: false) { _ in }
        #expect(
            try await shows(keep) { shown in
                let title = try await shown.find("Keep the video")
                let about = try await shown.find("Time Machine")
                return CGPoint(x: max(title.maxX, about.maxX) + 18 + 21, y: (title.minY + about.maxY) / 2)
            }, "the switch")
        // A film keeps its colours under the pointer: its hand and its two buttons answer there (`WatchingTests`).
        let film = FilmButton(isPlaying: false) {}.frame(width: 320, height: 160).background(Color.black)
        #expect(try await !shows(film) { _ in CGPoint(x: 240, y: 100) }, "the video")
        let line = Text("A made up line.").padding(20)
        #expect(
            try await shows(
                line.modifier(PlayableLine(isPlayable: true, isPlaying: false)), at: words("A made up line.")))
        #expect(
            try await !shows(
                line.modifier(PlayableLine(isPlayable: false, isPlaying: false)), at: words("A made up line.")),
            "nothing to click there")

        // The time beside a line, on the page itself: the line's fill is behind its words, so the time has its own.
        let swatch = try await HoverTests.Pointing(Color.softFill, width: 20, height: 20)
        defer { swatch.close() }
        let soft = try swatch.colour(10, 10)
        for kept in [true, false] {
            let file = Self.file()
            let (model, _) = model(file, Self.video(kept ? .kept : .offered, copy: kept ? Self.nowhere : nil))
            model.showsTimes = true
            let settings = SettingsStore(defaults: MemoryDefaults())
            settings.value.fileTimes = true
            let shown = try await HoverTests.Pointing(
                FilesPage(model: model, settings: settings), width: 820, height: 640)
            defer { shown.close() }
            let time = try await shown.find("0:02")
            // The box read is a little wider than the figures: the fill's colour is looked for around its left edge,
            // where the fill reaches and the text doesn't.
            let filled = {
                try stride(from: -4.0, through: 4, by: 1).contains { try shown.colour(time.minX + $0, time.midY) == soft }
            }
            try await shown.away()
            #expect(try !filled())
            try await shown.settle(at: CGPoint(x: time.midX, y: time.midY)) { try filled() }
            let isFilled = try filled()
            #expect(isFilled == kept, "the time, \(kept ? "with" : "without") a copy")
        }
    }

    /// The hand: each button of the kept video takes the style that sets it, and a line with something to click
    /// shows it over its words.
    @Test func everyNewControlOfTheKeptVideoHasTheHand() throws {
        let source = try NoticeTests.source("Sources/Screens/Window/KeptVideoViews.swift")
        let buttons = source.components(separatedBy: "Button {").count - 1
        #expect(buttons == 2, "the film and the words on the sky; a new button needs its hand and a line here")
        #expect(source.components(separatedBy: ".buttonStyle(.bare)").count - 1 == buttons)
        // The time beside a line is no button: it takes the hand by itself, where a click plays from it.
        let page = try NoticeTests.source("Sources/Screens/Window/FilesPage.swift")
        let time = try #require(page.components(separatedBy: "private func time(").dropFirst().first)
        #expect(try #require(time.components(separatedBy: "\n    }\n").first).contains(".clickable(jumps)"))

        defer { NSCursor.arrow.set() }
        let move = try #require(
            NSEvent.mouseEvent(
                with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0))
        let text = MenuTextView(usingTextLayoutManager: false)
        NSCursor.arrow.set()
        text.mouseMoved(with: move)
        #expect(NSCursor.current !== NSCursor.pointingHand, "nothing to click there")
        text.onClick = {}
        text.mouseMoved(with: move)
        #expect(NSCursor.current === NSCursor.pointingHand)
    }

    // MARK: Videos without a text

    @Test func videosWithoutATextStandAtTheFootOfTheList() async throws {
        let file = Self.file("notes.m4a")
        let app = App()
        app.library.files = [file]
        let video = LeftOverVideo(id: UUID(), url: URL(filePath: "/Made Up/Videos/Old demo.mp4"), bytes: 340_000_000)
        let sound = LeftOverVideo(
            id: UUID(), url: URL(filePath: "/Made Up/Videos/Old call.m4a"), bytes: 12_000_000, hasPicture: false)
        app.library.leftOverVideos = [video, sound]
        // With a folder and a file in none, so the line above these can be told from the one under the folders.
        let data = FoldersModelTests.Scratch()
        try FileManager.default.createDirectory(at: data.folder, withIntermediateDirectories: true)
        let store = try data.store()
        let shown = try Shown(app, store: store)
        defer { shown.close() }
        let inside = Self.file("Kickoff.m4a")
        try store.save(file)
        try store.save(inside)
        app.library.files = [file, inside]
        let folders = shown.files.folders
        folders.startNew()
        folders.typed = "Client A"
        folders.keepName()
        folders.put(inside.id, in: try #require(folders.folders.first).id)
        shown.files.select(file.id)
        #expect(try await shown.comes("Video without a transcript"))
        #expect(shown.said.contains("New folder") && shown.said.contains("Client A"))
        for words in ["Old demo.mp4", "Recording without a transcript", "340 MB", "Show in Finder"] {
            #expect(shown.said.contains(words), "\(words): \(shown.said)")
        }
        // For the picture: with `UXIE_PICTURES=<folder>` the window is saved as it stands here.
        try shown.drawn.keep("videos-without-a-transcript")
        try shown.drawn.click("Show in Finder")
        #expect(app.shown == [video.url])
        // The first copy's "Remove", right of its "Show in Finder".
        let level = try #require(shown.drawn.lines.first { $0.text.contains("Remove") }).at.y
        try shown.drawn.click(
            at: try await shown.drawn.find("Remove", within: CGRect(x: 135, y: level - 14, width: 110, height: 28)))
        #expect(try await shown.comes("brought back"))
        #expect(shown.said.contains("Old demo.mp4"))
        #expect(!app.asked.contains("remove left over"))
        #expect(shown.files.removingLeftOver == video.id)
        shown.files.removeLeftOver()
        #expect(app.asked.last == "remove left over")
        #expect(try await shown.comes("Old demo.mp4", false))

        // With no file at all they are still there.
        app.library.files = []
        #expect(try await shown.comes("Choose a file"))
        #expect(shown.said.contains("Recording without a transcript"))
        app.library.leftOverVideos = []
        #expect(try await shown.comes("without a transcript", false))
    }

    // MARK: Playing

    /// A made film with sound in one file, as a kept copy is.
    static func film(in folder: URL, seconds: Int = 6) async throws -> URL {
        let picture = folder.appending(path: "picture.mov"), sound = folder.appending(path: "sound.mov")
        try await MadeUpFilm.write(seconds: seconds, to: picture)
        try MeetingsPageTests.tone(seconds: Double(seconds), to: sound)
        let together = AVMutableComposition()
        for (url, kind) in [(picture, AVMediaType.video), (sound, .audio)] {
            let asset = AVURLAsset(url: url)
            let track = try #require(try await asset.loadTracks(withMediaType: kind).first)
            let into = try #require(together.addMutableTrack(withMediaType: kind, preferredTrackID: kCMPersistentTrackID_Invalid))
            try into.insertTimeRange(try await track.load(.timeRange), of: track, at: .zero)
        }
        let whole = folder.appending(path: "Team call.mov")
        let export = try #require(AVAssetExportSession(asset: together, presetName: AVAssetExportPresetPassthrough))
        try await export.export(to: whole, as: .mov)
        return whole
    }

    private func playable() async throws -> (Shown, FileText, URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video(.kept, copy: try await Self.film(in: folder))
        let shown = try Shown(app)
        await eventually { shown.files.player.hasPicture }
        #expect(shown.files.player.hasSound && shown.files.player.hasPicture)
        #expect(try await shown.comes("The second made up line."))
        return (shown, file, folder)
    }

    /// What stops it: a recording, a dictation, leaving the page or closing the window, and removing or deleting what
    /// it plays, which stops it before it is gone.
    @Test(arguments: ["recording", "dictation", "page", "closed", "removed", "deleted"])
    func thePlayerStops(at what: String) async throws {
        let (shown, file, folder) = try await playable()
        defer {
            shown.close()
            try? FileManager.default.removeItem(at: folder)
        }
        shown.files.play()
        #expect(shown.files.player.isPlaying)
        switch what {
        case "recording":
            shown.app.library.live = LiveMeeting(isRecording: true, elapsed: 0, me: [], them: [], notice: nil)
        case "dictation": shown.dictation.isRecording = true
        case "page": shown.main.place.page = .home
        case "closed": shown.main.window.close()
        case "removed":
            shown.files.askToRemove(file.id)
            shown.files.removeVideo()
            #expect(!shown.files.player.isPlaying, "before the copy goes")
        default:
            shown.files.press(.delete, on: file)
            shown.files.delete()
            #expect(!shown.files.player.isPlaying, "before the copy goes")
        }
        await eventually { !shown.files.player.isPlaying }
        #expect(!shown.files.player.isPlaying)
        #expect(Self.isNotRunOut(shown.files.player), "stopped, not run out")
    }

    /// The film is short: what has merely run to its end says nothing about what stops it.
    private static func isNotRunOut(_ player: MeetingPlayer) -> Bool {
        player.length == 0 || player.time < player.length - 1
    }

    /// This process's open files under a folder, also ones that are deleted.
    private static func held(under folder: URL) -> [String] {
        (0..<Int32(4_096)).compactMap { file in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard fcntl(file, F_GETPATH, &path) == 0 else { return nil }
            let found = String(decoding: path.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            return found.contains(folder.lastPathComponent) ? URL(filePath: found).lastPathComponent : nil
        }
    }

    /// A copy that is deleted while something holds it open keeps its room on the disk.
    @Test(arguments: ["removed", "deleted"]) func aVideoThatIsGoneIsLetGo(_ how: String) async throws {
        let (shown, file, folder) = try await playable()
        defer {
            shown.close()
            try? FileManager.default.removeItem(at: folder)
        }
        shown.files.play()
        await eventually { shown.files.player.time > 0.3 }
        #expect(!Self.held(under: folder).isEmpty, "it is open while it plays")
        if how == "removed" {
            shown.files.askToRemove(file.id)
            shown.files.removeVideo()
        } else {
            shown.files.press(.delete, on: file)
            shown.files.delete()
        }
        await eventually { Self.held(under: folder).isEmpty }
        #expect(Self.held(under: folder) == [])
        #expect(shown.files.player.player.currentItem == nil)
    }

    /// "Try again" takes the film and the bar away, so nothing on the page could stop what still sounds.
    @Test(arguments: [false, true]) func transcribingAgainStopsWhatPlays(waits: Bool) async throws {
        let (shown, _, folder) = try await playable()
        defer {
            shown.close()
            try? FileManager.default.removeItem(at: folder)
        }
        shown.files.play()
        #expect(shown.files.player.isPlaying)
        shown.app.library.files[0].state = waits ? .waiting : .working(0.1)
        await eventually { !shown.files.player.isPlaying }
        #expect(!shown.files.player.isPlaying)
        await eventually { shown.files.player.player.rate == 0 }
        #expect(shown.files.player.player.rate == 0)
        #expect(Self.isNotRunOut(shown.files.player), "stopped, not run out")
    }

    /// A video nobody speaks in has no text, and can be kept all the same: it plays.
    @Test func aVideoWithoutSoundPlays() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appending(path: "Silent.mov")
        try await MadeUpFilm.write(seconds: 4, to: film)
        let file = Self.file("Silent.mov", .failed("Made up: no sound."))
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video(.kept, copy: film)
        let shown = try Shown(app)
        defer { shown.close() }
        await eventually { shown.files.player.hasPicture }
        shown.files.play()
        #expect(shown.files.player.isPlaying)
        #expect(abs(shown.files.player.length - 4) < 0.3, "\(shown.files.player.length)")
        await eventually { shown.files.player.time > 0.3 }
        #expect(shown.files.player.time > 0.3)
    }

    @Test func aClickOnTheFilmPlaysAndPauses() async throws {
        let (shown, _, folder) = try await playable()
        defer {
            shown.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let film = try #require(shown.drawn.find(PictureView.self).first, "no film on the page")
        let middle = film.convert(CGPoint(x: film.bounds.midX, y: film.bounds.midY), to: nil)
        try shown.drawn.click(at: middle)
        await eventually { shown.files.player.isPlaying }
        #expect(shown.files.player.isPlaying)
        try shown.drawn.click(at: middle)
        await eventually { !shown.files.player.isPlaying }
        #expect(!shown.files.player.isPlaying)
    }

    /// A click as the text takes it: its own tracking asks the app for the next event, and is answered with the button
    /// coming up. A drag is the button coming up elsewhere.
    ///
    /// Nothing is put into the app's queue: an event handed to it stops the main run loop, which ends the whole test
    /// process (`cancel`).
    private func press(_ text: MenuTextView, from: CGFloat, to: CGFloat) throws {
        let window = try #require(text.window)
        func event(_ type: NSEvent.EventType, _ x: CGFloat) throws -> NSEvent {
            try #require(
                NSEvent.mouseEvent(
                    with: type, location: text.convert(CGPoint(x: x, y: 8), to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let down = try event(.leftMouseDown, from), up = try event(.leftMouseUp, to)
        let ask = #selector(NSApplication.nextEvent(matching:until:inMode:dequeue:))
        let method = try #require(class_getInstanceMethod(type(of: NSApplication.shared), ask))
        let answer: @convention(block) (AnyObject, UInt64, Date?, NSString, Bool) -> NSEvent? = { _, _, _, _, _ in up }
        let before = method_setImplementation(method, imp_implementationWithBlock(answer))
        defer { method_setImplementation(method, before) }
        text.mouseDown(with: down)
    }

    @Test func aClickOnALineGoesThereAndDraggingSelects() async throws {
        let (shown, _, folder) = try await playable()
        defer {
            shown.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let line = try #require(shown.drawn.find(MenuTextView.self).first { $0.string == "The second made up line." })
        try press(line, from: 30, to: 30)
        #expect(shown.files.player.time == 2)
        #expect(!shown.files.player.isPlaying, "a click on a line goes there, as on Meetings")
        shown.files.player.seek(to: 0)
        try press(line, from: 2, to: 90)
        #expect(line.selectedRange().length > 0, "dragging selects")
        #expect(shown.files.player.time == 0, "and goes nowhere")
        // A click that takes a selection away does only that.
        line.setSelectedRange(NSRange(location: 0, length: 3))
        try press(line, from: 120, to: 120)
        #expect(line.selectedRange().length == 0)
        #expect(shown.files.player.time == 0)
        try press(line, from: 120, to: 120)
        #expect(shown.files.player.time == 2, "and the next one goes there")
    }

    @Test func withoutAKeptVideoAClickOnTheTextDoesNothing() async throws {
        let file = Self.file()
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video()
        let shown = try Shown(app)
        defer { shown.close() }
        #expect(try await shown.comes("The second made up line."))
        #expect(shown.drawn.find(MenuTextView.self).allSatisfy { $0.onClick == nil })
    }

    /// A file from before times were kept has its player, and no line to click.
    @Test func aTextWithoutTimesHasThePlayerAndNoLines() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = Self.file(timed: false)
        let app = App()
        app.library.files = [file]
        app.library.videos[file.id] = Self.video(.kept, copy: try await Self.film(in: folder))
        let shown = try Shown(app)
        defer { shown.close() }
        await eventually { shown.files.player.hasSound }
        #expect(shown.files.player.hasSound)
        #expect(try await shown.comes("made up line"))
        #expect(shown.drawn.find(MenuTextView.self).allSatisfy { $0.onClick == nil })
    }
}
