import AppKit
import Contracts
import Foundation
import SwiftUI
import Storage
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct NamingTests {
    @MainActor final class Said {
        var everywhere: [(speaker: Int, name: String, person: UUID?)] = []
        var lines: [(start: Double, name: String, person: UUID?)] = []
    }

    private func model(_ said: Said, known: [Person] = [], store: Bool = true) -> SpeakersModel {
        let people = SpeakersSettingsTests.People([])
        for person in known { try? people.save(person) }
        return SpeakersModel(
            SpeakerActions(
                people: store ? people : nil, name: { said.everywhere.append(($1, $2, $3)) },
                nameLine: { said.lines.append(($1, $2, $3)) }))
    }

    private static func person(_ name: String) -> Person { Person(id: UUID(), name: name, prints: []) }
    private static let line = SpeakersModel.Naming(recording: UUID(), speaker: 2, start: 30)

    @Test func everywhereMeansEverywhere() {
        let said = Said()
        let speakers = model(said)
        speakers.startNaming(Self.line, as: nil)
        speakers.typed = "  "
        speakers.apply(onlyThisLine: false)
        #expect(said.everywhere.isEmpty)
        speakers.typed = " Maya "
        speakers.apply(onlyThisLine: false)
        #expect(said.everywhere.map(\.name) == ["Maya"])
        #expect(said.everywhere.first?.speaker == 2)
        #expect(said.lines.isEmpty)
        #expect(speakers.naming == nil)
    }

    @Test func oneLineCanMove() {
        let said = Said()
        let speakers = model(said)
        speakers.startNaming(Self.line, as: nil)
        speakers.typed = "Ben"
        speakers.apply(onlyThisLine: true)
        #expect(said.lines.map(\.start) == [30])
        #expect(said.everywhere.isEmpty)
    }

    /// The switch is about recognising someone next time, never about naming them now.
    @Test func namingWorksWithoutRemembering() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        settings.value.rememberVoices = false
        let said = Said()
        let speakers = model(said)
        // Settings on screen with the switch off, as after someone has turned it off.
        let drawn = Drawn(SpeakersSettings(model: speakers, settings: settings), width: 600, height: 500)
        defer { drawn.close() }
        try await drawn.read(until: "Remember voices")
        speakers.startNaming(Self.line, as: nil)
        speakers.typed = "Maya"
        speakers.apply(onlyThisLine: false)
        speakers.startNaming(Self.line, as: nil)
        speakers.typed = "Ben"
        speakers.apply(onlyThisLine: true)
        #expect(said.everywhere.map(\.name) == ["Maya"])
        #expect(said.lines.map(\.name) == ["Ben"])
    }

    /// Someone told the app to forget must not be kept again, with their voice, by a mere Return.
    @Test func aNameLeftAsItWasNamesNobody() async throws {
        let said = Said()
        let speakers = model(said)
        let forgotten = SpeakerName(name: "Anna", person: nil, isGuess: false)
        // Return in the real field, with nothing changed.
        speakers.startNaming(Self.line, as: forgotten)
        let window = NSWindow(
            contentRect: CGRect(x: -6_000, y: 200, width: 250, height: 200), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: NameField(model: speakers))
        window.orderFrontRegardless()
        defer { window.close() }
        await eventually { window.firstResponder is NSTextView }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            window.sendEvent(
                try #require(
                    NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: "\r",
                        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)))
        }
        await eventually { speakers.naming == nil }
        #expect(speakers.naming == nil, "Return closes the field")
        #expect(said.everywhere.isEmpty)
        #expect(said.lines.isEmpty)

        // The buttons under it neither, and the same text written back is no change.
        speakers.startNaming(Self.line, as: forgotten)
        speakers.typed = "Anna"
        speakers.apply(onlyThisLine: true)
        #expect(said.lines.isEmpty)
        #expect(speakers.naming == nil)

        // Typed anew, even back to the same name, it is naming.
        speakers.startNaming(Self.line, as: forgotten)
        speakers.typed = "An"
        speakers.typed = "Anna"
        speakers.apply(onlyThisLine: false)
        #expect(said.everywhere.map(\.name) == ["Anna"])
    }

    @Test func aPersonChosenFromTheListNames() {
        let said = Said()
        let anna = Self.person("Anna")
        let speakers = model(said, known: [anna])
        speakers.startNaming(Self.line, as: SpeakerName(name: "Anna", person: anna.id, isGuess: true))
        speakers.pick(anna)
        speakers.apply(onlyThisLine: false)
        #expect(said.everywhere.map(\.person) == [anna.id])
    }

    /// Picking someone is not the same as typing their name.
    @Test func twoPeopleCanShareAName() async {
        let said = Said()
        let (first, second) = (Self.person("Anna"), Self.person("Anna"))
        let speakers = model(said, known: [first, second])
        speakers.startNaming(Self.line, as: nil)
        speakers.pick(second)
        speakers.apply(onlyThisLine: false)
        #expect(said.everywhere.last?.person == second.id)
        speakers.startNaming(Self.line, as: nil)
        speakers.typed = "Anna"
        speakers.apply(onlyThisLine: false)
        // A name someone has is asked about, unless the voice says it is them.
        await eventually { speakers.sameName != nil }
        speakers.answer(same: false)
        #expect(said.everywhere.count == 2)
        #expect(said.everywhere.last?.person == nil)
        // Typing over a picked name lets go of the person.
        speakers.startNaming(Self.line, as: nil)
        speakers.pick(first)
        speakers.typed = "Annabel"
        speakers.apply(onlyThisLine: false)
        #expect(said.everywhere.last?.person == nil)
    }

    /// A typed name that someone already has: only a clear yes from the voice goes through without a question.
    @Test func theSameNameIsAskedAboutUnlessTheVoiceSaysSo() async {
        for (voice, asks) in [(true, false), (false, true), (nil, true)] as [(Bool?, Bool)] {
            let said = Said()
            let anna = Self.person("Anna")
            let people = SpeakersSettingsTests.People([])
            try? people.save(anna)
            let speakers = SpeakersModel(
                SpeakerActions(
                    people: people, name: { said.everywhere.append(($1, $2, $3)) }, sameVoice: { _, _, _ in voice }))
            speakers.startNaming(Self.line, as: nil)
            speakers.typed = "anna"
            speakers.apply(onlyThisLine: false)
            await eventually { !said.everywhere.isEmpty || speakers.sameName != nil }
            #expect((speakers.sameName != nil) == asks, "\(String(describing: voice))")
            #expect(said.everywhere.isEmpty == asks)
            if asks {
                speakers.answer(same: voice == nil)
                #expect(said.everywhere.first?.person == (voice == nil ? anna.id : nil))
                #expect(said.everywhere.first?.name == "Anna")
            } else {
                #expect(said.everywhere.first?.person == anna.id)
            }
        }
    }

    @Test func findSpeakersAsksBeforeReplacingText() async {
        for result in [
            FindSpeakersResult.done, .recordingGone, .wouldReplaceText(losesLineNames: false),
            .wouldReplaceText(losesLineNames: true),
        ] {
            var asks = false
            if case .wouldReplaceText = result { asks = true }
            var replaced: [UUID] = []
            let speakers = SpeakersModel(
                SpeakerActions(findSpeakers: { _ in result }, findSpeakersReplacing: { replaced.append($0) }))
            let recording = UUID()
            speakers.findSpeakers(in: recording)
            try? await Task.sleep(for: .milliseconds(100))
            #expect((speakers.replacing == recording) == asks)
            #expect(speakers.replaceDetail.contains("single lines") == (result == .wouldReplaceText(losesLineNames: true)))
            #expect((speakers.gone == recording) == (result == .recordingGone))
            #expect(replaced.isEmpty)
            speakers.replaceAndFind()
            #expect(replaced == (asks ? [recording] : []))
        }
    }

    @Test func findSpeakersIsInTheMenuOnlyWithSpeakers() {
        let meeting = MeetingsPageTests.meeting()
        let library = Library()
        library.meetings = [meeting]
        let page = MeetingsModel(library: library, actions: MeetingActions())
        // Without the app's part: none at all, or as the app passes it before speakers are put together.
        for without in [nil, SpeakersModel(SpeakerActions())] {
            #expect(!page.menu(for: meeting, speakers: without).items.contains { $0.title.contains("Find speakers") })
        }
        #expect(page.menu(for: meeting, speakers: model(Said())).items.contains { $0.title == "Find speakers" })
    }

    /// Names, the guess and "Find speakers" on a file, and none of it without the app's part.
    /// The menu still offers it when the recording was deleted since: the page then says why nothing happens.
    @Test func aMeetingSaysWhenItsRecordingIsGone() async throws {
        let meeting = MeetingsPageTests.meeting()
        let library = Library()
        library.meetings = [meeting]
        let speakers = SpeakersModel(
            SpeakerActions(people: SpeakersSettingsTests.People([]), findSpeakers: { _ in .recordingGone }))
        let drawn = Drawn(
            MeetingsPage(speakers: speakers, model: MeetingsModel(library: library, actions: MeetingActions())),
            width: 900, height: 690)
        defer { drawn.close() }
        try await drawn.read(until: "Thanks for joining")
        speakers.findSpeakers(in: meeting.id)
        try await drawn.read(until: "needs the recording")
        #expect(drawn.shows("needs the recording"), "\(drawn.lines.map(\.text))")
    }

    /// The name stands on the same line as the words beside it, as in a meeting.
    @Test func aNameOnAFileIsLevelWithItsWords() async throws {
        let file = FileText(
            id: UUID(), url: URL(filePath: "/nowhere/made-up.mp3"), addedAt: Date(), state: .done,
            text: "Another minute here.", speakers: [1: SpeakerName(name: "Ben", person: nil, isGuess: false)],
            spans: [], paragraphs: [Paragraph(start: 0, speaker: 1, text: "Another minute here.")])
        let library = Library()
        library.files = [file]
        let shown = try await HoverTests.Pointing(
            FilesPage(
                speakers: model(Said()), model: FilesModel(library: library, actions: FileActions()),
                settings: SettingsStore(defaults: MemoryDefaults())),
            width: 1_400, height: 600)
        defer { shown.close() }
        let name = try await shown.find("Ben")
        let words = try await shown.find("Another minute")
        let image = try shown.picture()
        let scale = CGFloat(image.pixelsWide) / shown.size.width
        /// The lowest row with ink: neither word has a letter that hangs below the line.
        func foot(_ box: CGRect) throws -> CGFloat {
            let rows = Int((box.minY - 6) * scale)..<Int((box.maxY + 6) * scale)
            let inked = rows.filter { y in
                (Int(box.minX * scale)..<Int(box.maxX * scale)).contains { x in
                    let colour = image.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                    // Any channel: a speaker's colour may be strong in red.
                    return min(colour.redComponent, colour.greenComponent, colour.blueComponent) < 0.6
                }
            }
            return CGFloat(try #require(inked.last)) / scale
        }
        let (under, beside) = try (foot(name), foot(words))
        #expect(abs(under - beside) <= 0.5, "name \(under), words \(beside)")
    }

    @Test func aFileHasTheSameNames() async throws {
        let file = FileText(
            id: UUID(), url: URL(filePath: "/nowhere/made-up.mp3"), addedAt: Date(), state: .done,
            text: "Made-up words here. More made-up words.", speakers: [1: SpeakerName(name: "Anna", person: nil, isGuess: true)],
            spans: [], paragraphs: [
                Paragraph(start: 0, speaker: 1, text: "Made-up words here."),
                Paragraph(start: 9, speaker: 1, text: "More made-up words."),
            ])
        let library = Library()
        library.files = [file]
        for speakers in [model(Said()), nil, SpeakersModel(SpeakerActions())] as [SpeakersModel?] {
            let drawn = Drawn(
                FilesPage(
                    speakers: speakers, model: FilesModel(library: library, actions: FileActions()),
                    settings: SettingsStore(defaults: MemoryDefaults())),
                // Wide enough for every tool's word.
                width: 1_400, height: 600)
            defer { drawn.close() }
            try await drawn.read(until: "More made-up")
            #expect(drawn.shows("Anna?"), "\(drawn.lines.map(\.text))")
            #expect(drawn.lines.filter { $0.text.contains("Yes, this is Anna") }.count == (speakers?.isShown == true ? 1 : 0))
            // Speakers are there already.
            #expect(!drawn.shows("Find speakers"))
        }
    }

    private static func plain(_ text: String = "Made-up words without speakers.") -> FileText {
        FileText(id: UUID(), url: URL(filePath: "/nowhere/made-up.mp3"), addedAt: Date(), state: .done, text: text)
    }

    /// At the window's own size the new action has its word, beside Copy and Save.
    @Test func findSpeakersKeepsItsWord() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        let library = Library()
        library.files = [Self.plain()]
        let drawn = Drawn(
            FilesPage(
                speakers: model(Said()), model: FilesModel(library: library, actions: FileActions()), settings: settings),
            width: 1_080, height: 600)
        defer { drawn.close() }
        try await drawn.read(until: "Made-up")
        for words in ["Find speakers", "Copy", "Save"] { #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))") }
    }

    @Test func findSpeakersIsOfferedOnAFileOnlyWhileItHelps() async throws {
        for (wanted, text, offered) in [(true, "Made-up words.", true), (false, "Made-up words.", false), (true, "", false)] {
            let (settings, clean) = try PagesTests.settings()
            defer { clean() }
            settings.value.findSpeakers = wanted
            let library = Library()
            library.files = [Self.plain(text)]
            let drawn = Drawn(
                FilesPage(
                    speakers: model(Said()), model: FilesModel(library: library, actions: FileActions()),
                    settings: settings),
                width: 1_400, height: 600)
            defer { drawn.close() }
            try await drawn.read(until: "made-up")
            #expect(drawn.shows("Find speakers") == offered, "\(wanted) \(text): \(drawn.lines.map(\.text))")
        }
    }

    /// The popover is a window of its own: with macOS in dark mode it must still be light.
    @Test(.keyWindow) func theNamingPopoverIsLight() async throws {
        let before = NSApp?.appearance
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
        defer { NSApplication.shared.appearance = before }
        let speakers = model(Said())
        let meeting = meeting(SpeakerName(name: "Ben", person: nil, isGuess: false))
        let library = Library()
        library.meetings = [meeting]
        // As the app's window is, and not through `Drawn`, which would give it the light look itself.
        let window = NSWindow(
            contentRect: CGRect(x: -6_000, y: 200, width: 900, height: 690), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = NSHostingView(
            rootView: MeetingsPage(speakers: speakers, model: MeetingsModel(library: library, actions: MeetingActions())))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        speakers.startNaming(.init(recording: meeting.id, speaker: 1, start: 30), as: nil)
        // This window's own: other tests open windows of their own at the same time.
        let popovers = { (window.childWindows ?? []).filter(\.isVisible) }
        await eventually { !popovers().isEmpty }
        let popover = try #require(popovers().first, "no popover opened")
        #expect(popover.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark]).map {
            $0 == .aqua || $0 == .vibrantLight
        } == true, "\(popover.effectiveAppearance.name.rawValue)")
        speakers.stopNaming()
    }

    private func meeting(_ name: SpeakerName) -> Meeting {
        var meeting = MeetingsPageTests.meeting(turns: [
            Turn(side: .me, start: 0, text: "Thanks for joining today."),
            Turn(side: .them, start: 30, text: "Sounds good to me.", speaker: 1),
            Turn(side: .them, start: 40, text: "One more thing.", speaker: 1),
        ])
        meeting.speakers = [1: name]
        return meeting
    }

    private func drawn(_ meeting: Meeting, _ speakers: SpeakersModel?) async throws -> Drawn {
        let library = Library()
        library.meetings = [meeting]
        let drawn = Drawn(
            MeetingsPage(speakers: speakers, model: MeetingsModel(library: library, actions: MeetingActions())),
            width: 900, height: 690)
        try await drawn.read(until: "One more thing")
        return drawn
    }

    @Test func aGuessLooksLikeAGuessAndOneClickConfirmsIt() async throws {
        let said = Said()
        let anna = UUID()
        let drawn = try await drawn(meeting(SpeakerName(name: "Anna", person: anna, isGuess: true)), model(said))
        defer { drawn.close() }
        #expect(drawn.shows("Anna?"), "\(drawn.lines.map(\.text))")
        #expect(drawn.lines.filter { $0.text.contains("Yes, this is Anna") }.count == 1)
        try drawn.click("Yes, this is Anna")
        await eventually { !said.everywhere.isEmpty }
        #expect(said.everywhere.first?.name == "Anna")
        #expect(said.everywhere.first?.person == anna)
    }

    @Test func aClickOnANameOpensTheField() async throws {
        let speakers = model(Said())
        let drawn = try await drawn(meeting(SpeakerName(name: "Ben", person: nil, isGuess: false)), speakers)
        defer { drawn.close() }
        #expect(!drawn.shows("Yes, this is"))
        try drawn.click("Ben")
        await eventually { speakers.naming != nil }
        #expect(speakers.naming?.start == 30)
        #expect(speakers.typed == "Ben")
        speakers.stopNaming()
    }

    /// The app's one line about a recording, such as why its speakers weren't found, on its meeting or its file.
    @Test func theAppsNoteAboutARecordingShowsOnItsPage() async throws {
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        let meeting = meeting(SpeakerName(name: "Ben", person: nil, isGuess: false))
        let file = Self.plain()
        let library = Library()
        library.files = [file]
        let note = "A made-up line about the speakers."
        for (id, people) in [(meeting.id, true), (file.id, true), (meeting.id, false), (file.id, false)] {
            let speakers = SpeakersModel(
                SpeakerActions(people: people ? SpeakersSettingsTests.People([]) : nil, note: { $0 == id ? note : nil }))
            let drawn = id == meeting.id
                ? try await drawn(meeting, speakers)
                : Drawn(
                    FilesPage(
                        speakers: speakers, model: FilesModel(library: library, actions: FileActions()),
                        settings: settings), width: 1_080, height: 600)
            defer { drawn.close() }
            try await drawn.read(until: id == meeting.id ? "Sounds good" : "Made-up words")
            // Nothing of speakers shows without the app's part.
            #expect(drawn.shows(note) == people, "\(drawn.lines.map(\.text))")
        }
    }

    /// Without the app's part, a guess is only shown: nothing can be clicked or confirmed.
    @Test func noSpeakersLooksAsBeforeOnAMeeting() async throws {
        let said = Said()
        for speakers in [nil, model(said, store: false)] as [SpeakersModel?] {
            let drawn = try await drawn(meeting(SpeakerName(name: "Anna", person: nil, isGuess: true)), speakers)
            defer { drawn.close() }
            #expect(drawn.shows("Anna?"))
            #expect(!drawn.shows("Yes, this is"))
            try drawn.click("Anna?")
            try await Task.sleep(for: .milliseconds(200))
            #expect(speakers?.naming == nil)
        }
    }
}

/// `UXIE_PICTURES=<folder>`. Made-up people only.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), .serialized)
struct NamingPictureTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_PICTURES"] ?? "/")

    private func write(_ view: some View, width: CGFloat, height: CGFloat, _ name: String) async throws {
        let drawn = Drawn(view, width: width, height: height)
        defer { drawn.close() }
        try await Task.sleep(for: .milliseconds(700))
        let content = try #require(drawn.window.contentView)
        content.layoutSubtreeIfNeeded()
        let image = try #require(content.bitmapImageRepForCachingDisplay(in: content.bounds))
        content.cacheDisplay(in: content.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:])).write(to: folder.appending(path: name))
    }

    @Test func drawFilesAndQuestions() async throws {
        let speakers = SpeakersModel(SpeakerActions(people: SpeakersSettingsTests.People(["Anna"])))
        let (settings, clean) = try PagesTests.settings()
        defer { clean() }
        settings.value.findSpeakers = true
        let named = FileText(
            id: UUID(), url: URL(filePath: "/nowhere/interview.mp3"), addedAt: Date(), state: .done,
            text: "Made-up words.",
            speakers: [1: SpeakerName(name: "Anna", person: nil, isGuess: false), 2: SpeakerName(name: "Ben", person: nil, isGuess: true)],
            paragraphs: [
                Paragraph(start: 0, speaker: 1, text: "Thanks for coming. Can you tell me how it started?"),
                Paragraph(start: 9, speaker: 2, text: "It started with a list on a kitchen table."),
                Paragraph(start: 20, speaker: 3, text: "And a very long evening."),
            ])
        let plain = FileText(
            id: UUID(), url: URL(filePath: "/nowhere/lecture.mp3"), addedAt: Date(), state: .done,
            text: "Made-up words of a lecture, all in one piece, as files made before speakers are.")
        for (name, file) in [("file-named.png", named), ("file-find.png", plain)] {
            let library = Library()
            library.files = [file]
            let page = FilesPage(
                speakers: speakers, model: FilesModel(library: library, actions: FileActions()), settings: settings)
            try await write(page.background(Sky()), width: 1_080, height: 560, name)
        }
        for (name, question) in [
            (
                "same-name.png",
                Question(
                    title: "The same Anna?", detail: "Someone called Anna is already remembered.",
                    answer: "Yes, the same Anna", other: ("No, another Anna", {}), destructive: false, yes: {}, no: {})
            ),
            (
                "replace-text.png",
                Question(
                    title: "Replace the text?",
                    detail: "The speakers can't be matched to these words. Transcribing again writes new text.",
                    answer: "Replace and find speakers", yes: {}, no: {})
            ),
        ] {
            try await write(question.font(.system(size: 14)).background(Sky()), width: 520, height: 360, name)
        }
    }

    @Test func drawNaming() async throws {
        let people = SpeakersSettingsTests.People(["Anna", "Ben", "Maya"])
        let speakers = SpeakersModel(SpeakerActions(people: people))
        var meeting = MeetingsPageTests.meeting(turns: [
            Turn(side: .me, start: 0, text: "Thanks for joining today. Shall we start with the plan?"),
            Turn(side: .them, start: 30, text: "Sounds good to me. I have two things to add.", speaker: 1),
            Turn(side: .them, start: 52, text: "And I have one question about the price.", speaker: 2),
            Turn(side: .me, start: 75, text: "Then the price goes on top."),
        ])
        meeting.speakers = [1: SpeakerName(name: "Anna", person: nil, isGuess: true)]
        let library = Library()
        library.meetings = [meeting]
        let page = MeetingsPage(speakers: speakers, model: MeetingsModel(library: library, actions: MeetingActions()))
        try await write(page.background(Sky()), width: 900, height: 620, "guess.png")
        speakers.startNaming(.init(recording: meeting.id, speaker: 2, start: 52), as: nil)
        speakers.pick(try #require(speakers.people.last))
        try await write(NameField(model: speakers), width: 250, height: 250, "name-field.png")
    }
}
