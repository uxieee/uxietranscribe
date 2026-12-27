import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens
@testable import Speech

/// A film on a page and in full screen: clicks on it, what is written on it, and when its controls go.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct WatchingTests {
    /// What the picture and its buttons asked for.
    @MainActor final class Asked {
        var isOn = true
        var entered = 0
        var played = 0
    }

    private static func subtitles(_ words: String = "The price page first.") -> [Subtitle] {
        [Subtitle(start: 0, end: 4, side: .them, speaker: 1, text: words)]
    }

    private static func watching(_ asked: Asked, subtitles: [Subtitle]? = subtitles(), isFile: Bool = false) -> Watching {
        Watching(
            player: MeetingPlayer(), subtitles: subtitles, names: [1: SpeakerName(name: "Maya", person: nil, isGuess: false)],
            isFile: isFile, showsSubtitles: asked.isOn, toggleSubtitles: { asked.isOn.toggle() },
            play: { asked.played += 1 }, jump: { _ in }, enter: { asked.entered += 1 })
    }

    @Test(arguments: [false, true]) func aDoubleClickLeavesItPlayingOrPausedAsItWas(wasPlaying: Bool) {
        var isPlaying = wasPlaying
        var entered = 0
        var clicks = FilmClicks()
        for count in [1, 2, 3] {
            clicks.click(
                count, isPlaying: isPlaying, time: 0, play: { isPlaying.toggle() }, seek: { _ in },
                enter: { entered += 1 })
        }
        #expect(isPlaying == wasPlaying)
        #expect(entered == 1)
        // A single click plays or pauses.
        clicks.click(
            1, isPlaying: isPlaying, time: 0, play: { isPlaying.toggle() }, seek: { _ in }, enter: { entered += 1 })
        #expect(isPlaying != wasPlaying)
        #expect(entered == 1)
    }

    /// At the end, or just before it, a press of play starts over. A double click stays where it was all the same.
    @Test(arguments: [6.0, 5.97, 2.0], [false, true])
    func aDoubleClickStaysAtItsPlace(place: Double, wasPlaying: Bool) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try MeetingsPageTests.tone(seconds: 6, to: folder.appending(path: "me.mov"))
        let player = MeetingPlayer()
        player.player.isMuted = true
        await player.load(folder, seconds: 6)
        player.seek(to: min(place, player.length))
        // At the very end it stands still.
        if wasPlaying, place < 3 { player.toggle() }
        let before = (time: player.time, isPlaying: player.isPlaying)
        var clicks = FilmClicks()
        for count in [1, 2] {
            clicks.click(
                count, isPlaying: player.isPlaying, time: player.time, play: { player.toggle() },
                seek: { player.seek(to: $0) }, enter: {})
            // The time between the two clicks, in which a film that was paused plays on.
            if count == 1 { try await Task.sleep(for: .milliseconds(300)) }
        }
        #expect(player.isPlaying == before.isPlaying)
        #expect(abs(player.time - before.time) < 0.05, "\(before.time) to \(player.time)")
    }

    /// A double click on a button over the film, which opens or leaves full screen, sends its second click to the
    /// film that comes up under it: that one had no first click.
    @Test func aSecondClickWithoutItsFirstDoesNothing() {
        var clicks = FilmClicks()
        var done: [String] = []
        func click(_ count: Int, at time: Double) {
            clicks.click(
                count, isPlaying: true, time: time, play: { done.append("play") },
                seek: { done.append("to \($0)") }, enter: { done.append("full screen") })
        }
        click(2, at: 40)
        #expect(done == [])
        // And a first click is forgotten with its own double click.
        click(1, at: 40)
        click(2, at: 40)
        done = []
        click(2, at: 50)
        #expect(done == [])
    }

    @Test func aClickBeforeFullScreenIsNotTheFirstOfOneAfterIt() async throws {
        let asked = Asked()
        var jumps: [Double] = []
        var count = 1
        let player = MeetingPlayer()
        let watching = Watching(
            player: player, subtitles: nil, names: [:], isFile: false, showsSubtitles: false, toggleSubtitles: {},
            play: { asked.played += 1 }, jump: { jumps.append($0) }, enter: { asked.entered += 1 })
        let drawn = Drawn(FilmView(watching: watching) { count }, width: 400, height: 225)
        defer { drawn.close() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        func press() async throws {
            let found = Self.buttons(try #require(drawn.window.contentView))
            try #require(found.first { $0.name == "Play" }).press()
            try await drawn.read()
        }
        try await press()
        await eventually { asked.played == 1 }
        #expect(asked.played == 1)
        for isInFullScreen in [true, false] {
            player.isInFullScreen = isInFullScreen
            try await drawn.read()
        }
        count = 2
        try await press()
        await settle()
        #expect(asked.played == 1 && asked.entered == 0 && jumps == [], "\(asked.played) \(asked.entered) \(jumps)")
    }

    /// The film is also pressed by the keyboard and by VoiceOver, whose events have no clicks to count.
    @Test func aPressThatIsNoClickCountsAsOne() throws {
        let key = try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        #expect(FilmClicks.count(of: key) == 1)
        #expect(FilmClicks.count(of: nil) == 1)
        let second = try #require(
            NSEvent.mouseEvent(
                with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                eventNumber: 0, clickCount: 2, pressure: 0))
        #expect(FilmClicks.count(of: second) == 2)
    }

    @Test func theControlsGoOnlyWhileNothingMovesAndThePointerIsOffThem() {
        #expect(!Stillness.hides(still: 0, isOnControls: false))
        #expect(!Stillness.hides(still: Stillness.after - 0.1, isOnControls: false))
        #expect(Stillness.hides(still: Stillness.after, isOnControls: false))
        #expect(!Stillness.hides(still: 60, isOnControls: true))
    }

    private func drawn(_ asked: Asked, subtitles: [Subtitle]? = subtitles(), isFile: Bool = false) async throws -> Drawn {
        let drawn = Drawn(
            FilmOverlay(watching: Self.watching(asked, subtitles: subtitles, isFile: isFile), isPointed: true, size: 14)
                .frame(width: 600, height: 300).background(Color.black),
            width: 600, height: 300)
        try await drawn.read()
        return drawn
    }

    @Test func whatIsSaidIsWrittenOnThePictureWithItsName() async throws {
        let meeting = try await drawn(Asked())
        defer { meeting.close() }
        #expect(meeting.shows("Maya"), "\(meeting.lines.map(\.text))")
        #expect(meeting.shows("The price page first."))
        let off = Asked()
        off.isOn = false
        let quiet = try await drawn(off)
        defer { quiet.close() }
        #expect(!quiet.shows("price page"), "\(quiet.lines.map(\.text))")
    }

    @Test func aFileWithoutSpeakersHasNoName() async throws {
        let subtitles = [Subtitle(start: 0, end: 4, side: .them, speaker: nil, text: "One voice reads this.")]
        let file = try await drawn(Asked(), subtitles: subtitles, isFile: true)
        defer { file.close() }
        #expect(file.shows("One voice reads this."))
        #expect(!file.shows("Them"), "\(file.lines.map(\.text))")
    }

    /// The two buttons as VoiceOver finds them.
    static func buttons(_ element: NSObject, depth: Int = 0) -> [(name: String, press: () -> Void)] {
        func ask(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
        let below = children.flatMap { Self.buttons($0, depth: depth + 1) }
        guard ask("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue else { return below }
        let name = ask("accessibilityLabel") as? String ?? ask("accessibilityTitle") as? String ?? ""
        return [(name, { _ = element.perform(NSSelectorFromString("accessibilityPerformPress")) })] + below
    }

    @Test func theButtonsSwitchSubtitlesAndOpenFullScreen() async throws {
        let asked = Asked()
        let drawn = try await drawn(asked)
        defer { drawn.close() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let said = Self.buttons(try #require(drawn.window.contentView))
        #expect(said.map(\.name) == ["Subtitles off", "Full screen"])
        said.first?.press()
        await eventually { !asked.isOn }
        #expect(!asked.isOn)
        said.last?.press()
        await eventually { asked.entered == 1 }
        #expect(asked.entered == 1)
    }

    /// A text from before 1.4 has no finer times: the button says how to get them, and nothing is shown.
    @Test func withoutFinerTimesTheButtonSaysHowToGetThem() async throws {
        let asked = Asked()
        let drawn = try await drawn(asked, subtitles: nil)
        defer { drawn.close() }
        #expect(!drawn.shows("Transcribe again"))
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let said = Self.buttons(try #require(drawn.window.contentView))
        #expect(said.first?.name == "Subtitles need Transcribe again")
        said.first?.press()
        try await drawn.read(until: "Transcribe again")
        #expect(drawn.shows("Transcribe again to get subtitles"), "\(drawn.lines.map(\.text))")
        #expect(asked.isOn, "the switch is left as it was")
    }

    @Test func thePointerOnAFilmBringsItsButtonsAndLeavesItsColours() async throws {
        let shown = try await HoverTests.Pointing(
            FilmView(watching: Self.watching(Asked(), subtitles: [])).frame(width: 400, height: 225).background(Color.black),
            width: 400, height: 225)
        defer { shown.close() }
        // In the fill of "Full screen", clear of its sign, and a place on the film well clear of both buttons.
        let button = CGPoint(x: 374, y: 15)
        let resting = (button: try shown.colour(button.x, button.y), film: try shown.colour(60, 120))
        try await shown.settle(at: CGPoint(x: 200, y: 112)) { try shown.colour(button.x, button.y) != resting.button }
        #expect(try shown.colour(button.x, button.y) != resting.button)
        #expect(try shown.colour(60, 120) == resting.film, "\(String(resting.film, radix: 16))")
    }

    // MARK: On the pages

    private static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-watching-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static func meeting(phrases: Bool) -> Meeting {
        Meeting(
            id: UUID(), name: "Website plan", startedAt: Date(), seconds: 6, hasVideo: true, missing: [], stopReason: .user,
            state: .done,
            turns: [
                Turn(
                    side: .me, start: 0, text: "Made up words about the plan.",
                    phrases: phrases ? [Phrase(word: 0, start: 0, end: 5)] : nil)
            ], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
    }

    @Test(arguments: [true, false]) func theTextsFinerTimesDecideWhatThereIsToShow(phrases: Bool) {
        let library = Library()
        library.meetings = [Self.meeting(phrases: phrases)]
        let settings = SettingsStore(defaults: MemoryDefaults())
        let meetings = MeetingsModel(library: library, actions: MeetingActions(), showsVideo: true, settings: settings)
        #expect((meetings.watching(library.meetings[0]).subtitles != nil) == phrases)
        let paragraph = Paragraph(
            start: 0, speaker: nil, text: "A made up line.", phrases: phrases ? [Phrase(word: 0, start: 0, end: 3)] : nil)
        let file = FileText(
            id: UUID(), url: URL(filePath: "/Made Up/call.mp4"), addedAt: Date(), state: .done, text: paragraph.text,
            paragraphs: [paragraph])
        library.files = [file]
        let files = FilesModel(library: library, actions: FileActions(), settings: settings)
        #expect((files.watching(file).subtitles != nil) == phrases)
        // Switched off on one page, off on both, and remembered.
        meetings.watching(library.meetings[0]).toggleSubtitles()
        #expect(!settings.value.subtitles)
        #expect(!files.watching(file).showsSubtitles)
    }

    private func presses(_ drawn: Drawn) async throws -> [(name: String, press: () -> Void)] {
        VoiceOver.on()
        try await drawn.read()
        return Self.buttons(try #require(drawn.window.contentView))
    }

    @Test(arguments: ["meetings", "files"]) func theFilmOnEitherPageHasTheSubtitleAndBothButtons(page: String) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = Library()
        let settings = SettingsStore(defaults: MemoryDefaults())
        var entered = 0
        let view: AnyView
        let player: MeetingPlayer
        if page == "meetings" {
            try MeetingsPageTests.tone(seconds: 6, to: folder.appending(path: "me.mov"))
            try await MadeUpFilm.write(seconds: 6, to: folder.appending(path: "screen.mov"))
            library.meetings = [Self.meeting(phrases: true)]
            let model = MeetingsModel(
                library: library, actions: MeetingActions(folder: { _ in folder }), showsVideo: true, settings: settings)
            model.enterFullScreen = { entered += 1 }
            (view, player) = (AnyView(MeetingsPage(model: model)), model.player)
        } else {
            let film = try await FilesVideoTests.film(in: folder)
            var file = FilesVideoTests.file()
            file.paragraphs = [
                Paragraph(start: 0, speaker: nil, text: "Made up words about the plan.", phrases: [Phrase(word: 0, start: 0, end: 5)])
            ]
            library.files = [file]
            library.videos[file.id] = FilesVideoTests.video(.kept, copy: film)
            let model = FilesModel(library: library, actions: FileActions(), settings: settings)
            model.enterFullScreen = { entered += 1 }
            (view, player) = (AnyView(FilesPage(model: model, settings: settings)), model.player)
        }
        player.player.isMuted = true
        let drawn = Drawn(view, width: 820, height: 690)
        defer { drawn.close() }
        await eventually { player.hasPicture }
        #expect(player.hasPicture)
        let found = try await presses(drawn)
        defer { VoiceOver.off() }
        #expect(found.map(\.name).contains("Subtitles off"), "\(found.map(\.name))")
        found.first { $0.name == "Full screen" }?.press()
        await eventually { entered == 1 }
        #expect(entered == 1)
        found.first { $0.name == "Subtitles off" }?.press()
        await eventually { !settings.value.subtitles }
        #expect(!settings.value.subtitles)
    }

    private func picture(in view: NSView) -> PictureView? {
        (view as? PictureView) ?? view.subviews.lazy.compactMap { picture(in: $0) }.first
    }

    /// As drawn wherever three lines of text still show under it, lower in a small window; black beside the film.
    @Test(arguments: ["meetings", "files"]) func theFilmIsAsTallAsDrawnWhereThereIsRoom(page: String) async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try MeetingsPageTests.tone(seconds: 6, to: folder.appending(path: "me.mov"))
        try await MadeUpFilm.write(seconds: 6, to: folder.appending(path: "screen.mov"))
        let film = try await FilesVideoTests.film(in: folder)
        for (height, isTall) in [(690.0, true), (490.0, false)] {
            let library = Library()
            let settings = SettingsStore(defaults: MemoryDefaults())
            let view: AnyView
            let player: MeetingPlayer
            if page == "meetings" {
                library.meetings = [Self.meeting(phrases: true)]
                let model = MeetingsModel(
                    library: library, actions: MeetingActions(folder: { _ in folder }), showsVideo: true, settings: settings)
                (view, player) = (AnyView(MeetingsPage(model: model)), model.player)
            } else {
                let file = FilesVideoTests.file()
                library.files = [file]
                library.videos[file.id] = FilesVideoTests.video(.kept, copy: film)
                let model = FilesModel(library: library, actions: FileActions(), settings: settings)
                (view, player) = (AnyView(FilesPage(model: model, settings: settings)), model.player)
            }
            player.player.isMuted = true
            let drawn = Drawn(view, width: 820, height: height)
            defer { drawn.close() }
            await eventually { player.hasPicture }
            try await drawn.settle()
            let content = try #require(drawn.window.contentView)
            let shown = try #require(picture(in: content))
            if isTall {
                #expect(shown.frame.height == FilmHeight.drawn, "\(page) at \(height)")
            } else {
                #expect(shown.frame.height >= FilmHeight.least && shown.frame.height < FilmHeight.drawn, "\(shown.frame.height)")
            }
            let beside = try #require(shown.layer?.backgroundColor)
            #expect(beside.components?.dropLast().allSatisfy { $0 == 0 } == true, "\(beside)")
        }
    }
}
