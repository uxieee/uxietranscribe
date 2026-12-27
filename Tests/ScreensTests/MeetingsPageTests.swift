import AVFoundation
import AppKit
import Contracts
import Foundation
import Speech
import Storage
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct MeetingsPageTests {
    final class Calls {
        var started = 0
        var stopped = 0
        var deleted: [UUID] = []
        var again: [UUID] = []
        var shown: [UUID] = []
        var renamed: [String] = []
    }

    static func meeting(
        _ name: String = "Website plan", state: WorkState = .done, missing: Set<Side> = [],
        stopped: StopReason? = .user, turns: [Turn] = [
            Turn(side: .me, start: 0, text: "Thanks for joining today."),
            Turn(side: .them, start: 30, text: "Sounds good to me."),
            Turn(side: .me, start: 75, text: "Then the price goes on top."),
        ]
    ) -> Meeting {
        Meeting(
            id: UUID(), name: name, startedAt: Date(), seconds: 120, hasVideo: false, missing: missing,
            stopReason: stopped, state: state, turns: turns, peaksMe: (0..<600).map { Float($0 % 7) / 7 },
            peaksThem: (0..<600).map { Float($0 % 5) / 5 }, leftOut: [], triedByItself: false)
    }

    func actions(_ calls: Calls, folder: URL = URL(filePath: "/nowhere")) -> MeetingActions {
        MeetingActions(
            start: { calls.started += 1 }, stop: { calls.stopped += 1 }, rename: { calls.renamed.append($1) },
            again: { calls.again.append($0) }, delete: { calls.deleted.append($0) },
            showInFinder: { calls.shown.append($0) }, folder: { _ in folder })
    }

    func page(_ meetings: [Meeting], _ calls: Calls = Calls(), pasteboard: NSPasteboard = .withUniqueName()) -> MeetingsModel {
        let library = Library()
        library.meetings = meetings
        return MeetingsModel(library: library, actions: actions(calls), copier: Copier(pasteboard: pasteboard))
    }

    func drawn(_ model: MeetingsModel) async throws -> Drawn {
        let drawn = Drawn(MeetingsPage(model: model), width: 792, height: 690)
        try await drawn.read()
        return drawn
    }

    @Test func theNewestMeetingIsOpenToBeginWith() {
        let (one, two) = (Self.meeting("One"), Self.meeting("Two"))
        let model = page([one, two])
        #expect(model.shown?.id == one.id)
        model.select(two.id)
        #expect(model.shown?.id == two.id)
        model.library.meetings.removeAll { $0.id == two.id }
        #expect(model.shown?.id == one.id)
        #expect(page([]).shown == nil)
    }

    // MARK: Times

    /// Someone who talks on: one turn with a second time where its second sentence starts.
    static let longTurn = Turn(
        side: .them, start: 0, text: "The first point is the price. The second one is the date.",
        marks: [TimeMark(word: 6, time: 31)])

    @Test func timesAreOnForMeetingsAndKept() {
        let defaults = MemoryDefaults(), store = SettingsStore(defaults: defaults)
        let model = MeetingsModel(library: Library(), actions: MeetingActions(), settings: store)
        #expect(model.showsTimes)
        model.showsTimes = false
        // As after a restart: the settings are read anew.
        let again = SettingsStore(defaults: defaults)
        #expect(!MeetingsModel(library: Library(), actions: MeetingActions(), settings: again).showsTimes)
        #expect(!again.value.meetingTimes)
        #expect(!again.value.fileTimes, "files keep their own choice")
    }

    @Test(arguments: [true, false]) func aMeetingsPageCopyAndSaveFollowTimes(times: Bool) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let meeting = Self.meeting()
        let model = page([meeting], pasteboard: pasteboard)
        model.showsTimes = times
        let drawn = try await drawn(model)
        defer { drawn.close() }
        try await drawn.settle()
        #expect(drawn.shows("0:30") == times, "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("1:15") == times)
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        #expect(Self.timesSwitch(drawn) == (times ? "On" : "Off"))
        model.copy(meeting)
        #expect(pasteboard.string(forType: .string) == Transcript.file(meeting, times: times))
        let url = FileManager.default.temporaryDirectory.appending(path: "uxie-times-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        model.save(meeting, to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == Transcript.file(meeting, times: times))
    }

    @Test(arguments: [true, false]) func aLongTurnHasALineForEachTimeOnlyWithTimes(times: Bool) async throws {
        let meeting = Self.meeting(turns: [Self.longTurn])
        let model = page([meeting])
        model.showsTimes = times
        #expect(model.lines(meeting).map(\.start) == (times ? [0, 31] : [0]))
        let drawn = try await drawn(model)
        defer { drawn.close() }
        try await drawn.settle()
        #expect(drawn.shows("0:31") == times, "\(drawn.lines.map(\.text))")
        // The name stands once, at the turn's first line.
        #expect(drawn.lines.filter { $0.text == "Them" }.count == 1)
        if times {
            try drawn.click("The second one")
            await eventually { model.player.time == 31 }
            #expect(model.player.time == 31)
            #expect(model.playingLine == 1)
        }
    }

    /// Two hours of talk, 18,000 words, each turn with a second time.
    static let twoHours: [Turn] = (0..<720).map { n in
        Turn(
            side: n.isMultiple(of: 2) ? .me : .them, start: Double(n) * 10,
            text: Array(repeating: "made up words go on", count: 5).joined(separator: " "),
            marks: [TimeMark(word: 12, time: Double(n) * 10 + 5)])
    }

    @Test(.timeLimit(.minutes(5))) func theLinesAreMadeOnceWhileAMeetingPlays() async throws {
        var meeting = Self.meeting(turns: Self.twoHours)
        meeting.seconds = 7_200
        let model = page([meeting])
        let drawn = try await drawn(model)
        defer { drawn.close() }
        try await drawn.settle()
        #expect(model.linesMade == 1)
        // As the player does: the time moves, and the page follows.
        for tick in 0..<40 {
            model.jump(to: 1_800 + Double(tick) / 10)
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(model.playingLine == 360)
        #expect(model.linesMade == 1)
        // One tick's own work, beside what 1.1 did.
        let clock = ContinuousClock()
        var found = 0
        let now = clock.measure { for _ in 0..<200 { found += model.playingLine ?? 0 } } / 200
        let before = clock.measure {
            for _ in 0..<200 { found += meeting.turns.lastIndex { $0.start <= model.player.time } ?? 0 }
        } / 200
        print("TICK two hours, \(found > 0 ? "" : "?")playing line: \(now) now, \(before) as in 1.1")
        #expect(now < .milliseconds(1))
        // The setting and the transcript each make them again, once.
        model.showsTimes = false
        _ = (model.lines(meeting), model.lines(meeting))
        #expect(model.linesMade == 2)
        model.library.meetings[0].turns.removeLast()
        _ = (model.lines(model.library.meetings[0]), model.lines(model.library.meetings[0]))
        #expect(model.linesMade == 3)
    }

    @Test func clickingALineJumpsThere() async throws {
        let model = page([Self.meeting()])
        let drawn = try await drawn(model)
        defer { drawn.close() }
        try drawn.click("Sounds good to me")
        await eventually { model.player.time == 30 }
        #expect(model.player.time == 30)
    }

    /// A real click in the middle of the drawing, which sits right above the play button's row.
    @Test func clickingTheDrawingJumpsThere() async throws {
        let model = page([Self.meeting()])
        let drawn = try await drawn(model)
        defer { drawn.close() }
        // The bar is 42 above the bottom. Its line has the same things on both sides but the play button (34 wide,
        // 14 from it), so its middle is half of that right of the card's.
        #expect(drawn.shows("2:00"))
        let card = (
            from: MeetingsPage.Split.leading + MeetingsPage.Split.listWidth(in: 792) + MeetingsPage.Split.margin,
            to: 792.0 - MeetingsPage.Split.margin)
        try drawn.click(at: CGPoint(x: (card.from + card.to) / 2 + 24, y: 42))
        await eventually { model.player.time > 0 }
        #expect(abs(model.player.time - 60) < 2, "\(model.player.time)")
        // Beyond its ends stays inside the meeting.
        model.jump(toPart: 1.4)
        #expect(model.player.time == 120)
        model.jump(toPart: -1)
        #expect(model.player.time == 0)
    }

    @Test func theLineBeingPlayedIsMarked() {
        let model = page([Self.meeting()])
        // Before anything is played, no line.
        #expect(model.playingLine == nil)
        model.jump(to: 30)
        #expect(model.playingLine == 1)
        model.jump(to: 74.9)
        #expect(model.playingLine == 1)
        model.jump(to: 75)
        #expect(model.playingLine == 2)
    }

    /// Where both talk, the bar holds both, one above the other, and VoiceOver names both.
    @Test func twoPeopleAtOnce() {
        let me: [Float] = [0.5, 0.5, 0.5, 0.5, 0, 0, 0, 0, 0, 0]
        let them: [Float] = [0, 0, 0.5, 0.5, 0.5, 0.5, 0, 0, 0.5, 0.01]
        #expect(SpeechLine.stretches(me: me, them: them, slots: 10) == [
            .init(sides: [.me], start: 0, end: 0.2), .init(sides: [.me, .them], start: 0.2, end: 0.4),
            .init(sides: [.them], start: 0.4, end: 0.6), .init(sides: [.them], start: 0.8, end: 0.9),
        ])
        #expect(SpeechLine.speaking(me: me, them: them, at: 0.3) == "You and Them")
        #expect(SpeechLine.speaking(me: me, them: them, at: 0.1) == "You")
        #expect(SpeechLine.speaking(me: me, them: them, at: 0.7) == "Nobody")
        #expect(SpeechLine.speaking(me: me, them: them, at: 1) == "Nobody")
        // A voice that only touches a stretch is not in it.
        let brief: [Float] = [0.5, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        #expect(SpeechLine.stretches(me: brief, them: [], slots: 1) == [])
    }

    /// A line's name and the bar take their colour from the same place, and four people have four of them.
    @Test func namesAndPlayerShareColours() {
        let names = [1: SpeakerName(name: "Maya", person: nil, isGuess: false),
            2: SpeakerName(name: "Jon", person: nil, isGuess: true)]
        #expect(SpeechLine.voice(.me).name == "You")
        #expect(SpeechLine.voice(.them).name == "Them")
        #expect(SpeechLine.voice(.them, speaker: 1, names: names).name == "Maya")
        #expect(SpeechLine.voice(.them, speaker: 2, names: names).name == "Jon?")
        #expect(SpeechLine.voice(.them, speaker: 3, names: names).name == "Speaker 3")
        let colours = [SpeechLine.voice(.me).colour, SpeechLine.voice(.them).colour]
            + (1...4).map { SpeechLine.voice(.them, speaker: $0).colour }
        #expect(Set(colours).count == 6)
        #expect(SpeechLine.voice(.them, speaker: 5).colour == SpeechLine.voice(.them, speaker: 1).colour)
        // The bar knows who it is from the same spans the lines came from.
        let them = [Float](repeating: 0.5, count: 10)
        let spans = [SpeakerSpan(speaker: 1, start: 0, end: 50), SpeakerSpan(speaker: 2, start: 50, end: 100)]
        #expect(SpeechLine.stretches(me: [], them: them, slots: 10, spans: spans, seconds: 100).map(\.speaker) == [1, 2])
        #expect(SpeechLine.speaking(me: [], them: them, spans: spans, names: names, seconds: 100, at: 0.7) == "Jon?")
    }

    /// The title becomes the field: Return and the tick keep the name, Esc and the cross don't.
    @Test func renamingInTheTitle() async throws {
        let calls = Calls()
        let meeting = Self.meeting()
        let model = page([meeting], calls)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(drawn.find(NSTextField.self).isEmpty)
        model.askToRename(meeting)
        await eventually { !drawn.find(NSTextField.self).isEmpty }
        let field = try #require(drawn.find(NSTextField.self).first, "no field in the title's place")
        #expect(field.stringValue == meeting.name)
        model.newName = "  Made-up new name "
        model.rename()
        #expect(calls.renamed == ["Made-up new name"])
        await eventually { drawn.find(NSTextField.self).isEmpty }
        #expect(drawn.find(NSTextField.self).isEmpty)
        model.askToRename(meeting)
        model.cancelRename()
        #expect(model.renaming == nil)
        #expect(calls.renamed.count == 1)
    }

    @Test func theChosenMeetingStaysChosenAndADeletedOneChoosesItsNeighbour() {
        let meetings = ["One", "Two", "Three"].map { Self.meeting($0) }
        let model = page(meetings)
        model.select(meetings[1].id)
        model.library.meetings[0].state = .done
        model.library.meetings.insert(Self.meeting("New"), at: 0)
        model.library.meetings[2].name = "Made-up name"
        #expect(model.shown?.id == meetings[1].id)
        model.askToDelete(meetings[1].id)
        model.delete()
        model.library.meetings.removeAll { $0.id == meetings[1].id }
        #expect(model.shown?.id == meetings[2].id)
    }

    /// Both pages put their list and their card in the same places.
    @Test func bothPagesUseTheSameLayout() async throws {
        let meetings = try await drawn(page([Self.meeting("Made-up title")]))
        defer { meetings.close() }
        let library = Library()
        library.files = [FilesPageTests.file("Made-up title")]
        let files = Drawn(
            FilesPage(
                model: FilesModel(library: library, actions: FileActions()),
                settings: SettingsStore(defaults: MemoryDefaults())), width: 792, height: 690)
        defer { files.close() }
        try await files.read()
        func places(_ drawn: Drawn) throws -> [CGPoint] {
            let found = drawn.lines.filter { $0.text.contains("Made-up title") }.sorted { $0.at.x < $1.at.x }
            try #require(found.count == 2, "a row and a title: \(found.count) of \(drawn.lines.map(\.text))")
            return found.map(\.at)
        }
        let (one, other) = (try places(meetings), try places(files))
        for (a, b) in zip(one, other) { #expect(abs(a.y - b.y) < 3) }
        // The words are the same, so where they start and end is too.
        #expect(abs(one[0].x - other[0].x) < 3 && abs(one[1].x - other[1].x) < 3, "\(one) \(other)")
    }

    /// A line's time is there for the pointer, and always for VoiceOver.
    @Test func theTimeShowsUnderThePointer() async throws {
        var meeting = Self.meeting()
        meeting.seconds = 4_000
        meeting.turns = [Turn(side: .them, start: 1_234, text: "Sounds good to me.")]
        let model = page([meeting])
        model.showsTimes = false
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(!drawn.shows("20:34"))
        model.pointed = 0
        await eventually { true }
        try await drawn.read()
        #expect(drawn.shows("20:34"), "\(drawn.lines.map(\.text))")
        model.pointed = nil
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let names = Self.spoken(try #require(drawn.window.contentView))
        #expect(names.contains("Them, 20:34: Sounds good to me."), "\(names)")
    }

    /// What VoiceOver is told of the Times control, or nil where there is none.
    static func timesSwitch(_ drawn: Drawn) -> String? {
        func ask(_ element: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        func find(_ element: NSObject, depth: Int) -> String? {
            if ask(element, "accessibilityLabel") as? String == "Times" {
                return ask(element, "accessibilityValue").map { "\($0)" } ?? ""
            }
            let children = depth > 40 ? [] : (ask(element, "accessibilityChildren") as? [NSObject] ?? [])
            return children.lazy.compactMap { find($0, depth: depth + 1) }.first
        }
        return drawn.window.contentView.flatMap { find($0, depth: 0) }
    }

    /// Everything VoiceOver is given a name for.
    static func spoken(_ element: NSObject, depth: Int = 0) -> [String] {
        func ask(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
        let own = ask("accessibilityLabel") as? String
        return (own.map { [$0] } ?? []) + children.flatMap { spoken($0, depth: depth + 1) }
    }

    @Test func progressAndErrorsShowInTheListAndInTheReader() async throws {
        let working = try await drawn(page([Self.meeting(state: .working(0.38), turns: [])]))
        defer { working.close() }
        #expect(working.shows("Transcribing, 38%"), "\(working.lines.map(\.text))")
        #expect(working.lines.filter { $0.text.contains("38%") }.count == 2)
        let failed = try await drawn(page([Self.meeting(state: .failed("Couldn't transcribe this meeting."), turns: [])]))
        defer { failed.close() }
        #expect(failed.shows("No transcript"))
        #expect(failed.shows("Couldn't transcribe this meeting"))
        #expect(failed.shows("Try again"))
        let library = Library()
        library.files = [FilesPageTests.file("a.mp3", .failed("This file can't be opened."), text: "")]
        let files = Drawn(
            FilesPage(
                model: FilesModel(library: library, actions: FileActions()),
                settings: SettingsStore(defaults: MemoryDefaults())), width: 1_080, height: 640)
        defer { files.close() }
        try await files.read()
        #expect(files.lines.filter { $0.text.contains("can't be opened") }.count == 2, "\(files.lines.map(\.text))")
    }

    @Test func theLineBeingPlayedStaysInView() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-follow-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: 8, to: folder.appending(path: "me.mov"))
        var meeting = Self.meeting(turns: (0..<60).map { Turn(side: .me, start: Double($0) / 10, text: "Made-up line \($0).") })
        meeting.seconds = 8
        let library = Library()
        library.meetings = [meeting]
        let model = MeetingsModel(library: library, actions: actions(Calls(), folder: folder))
        model.player.player.isMuted = true
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        try await drawn.read()
        #expect(!drawn.shows("line 55"))
        model.play()
        model.jump(to: 5.55)
        holdStill(model.player)
        try await Task.sleep(for: .milliseconds(400))
        try await drawn.read()
        #expect(drawn.shows("line 55"), "\(drawn.lines.map(\.text))")
        model.player.pause()
    }

    /// No frame over 33 ms. Held to that only on a calm Mac; on a busy one the number and its load are printed.
    @Test func anHourOfTextScrollsSmoothly() async throws {
        var meeting = Self.meeting(turns: (0..<900).map {
            Turn(side: $0 % 3 == 0 ? .them : .me, start: Double($0) * 4, text: "Made-up line \($0), long enough to be a sentence someone said in a call.")
        })
        meeting.seconds = 3_600
        let drawn = try await drawn(page([meeting]))
        defer { drawn.close() }
        let areas: [NSScrollView] = drawn.find(NSScrollView.self)
        let tallest = areas.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
        let text = try #require(tallest)
        let content = try #require(drawn.window.contentView)
        // Tests run before leave their windows off the screen, and the first flush commits what those have pending:
        // over 100 ms that is none of this page's. So it is done before the first frame, which is measured as before.
        CATransaction.flush()
        var frames: [Double] = []
        for step in 1...120 {
            let start = ContinuousClock.now
            text.contentView.scroll(to: NSPoint(x: 0, y: Double(step) * 40))
            text.reflectScrolledClipView(text.contentView)
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            CATransaction.flush()
            frames.append((ContinuousClock.now - start) / .milliseconds(1))
            await settle()
        }
        var load = [0.0, 0, 0]
        getloadavg(&load, 3)
        let sorted = frames.sorted()
        print(String(format: "SCROLL middle %.1f ms, slowest 5%% %.1f ms, worst %.1f ms (frame %d of 120), load %.0f",
            sorted[60], sorted[113], sorted[119], (frames.firstIndex(of: sorted[119]) ?? 0) + 1, load[0]))
        if load[0] < Double(ProcessInfo.processInfo.activeProcessorCount) / 2 { #expect(sorted[119] <= 33) }
        #expect(sorted[60] <= 33)
    }

    @Test func aNarrowWindowStillReads() async throws {
        let model = page([Self.meeting("Website plan"), Self.meeting("Weekly check-in")])
        let drawn = Drawn(MeetingsPage(model: model), width: 820, height: 492)
        defer { drawn.close() }
        try await drawn.read()
        for words in ["Record meeting", "Website plan", "Weekly check-in", "Copy", "Save", "Then the price goes on top"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        let library = Library()
        library.files = [FilesPageTests.file("a-long-made-up-recording-name.mp4")]
        let files = Drawn(
            FilesPage(
                model: FilesModel(library: library, actions: FileActions()),
                settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 492)
        defer { files.close() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await files.read()
        for words in ["Add files", "Copy", "Save", "Made-up file text"] {
            #expect(files.shows(words), "\(words): \(files.lines.map(\.text))")
        }
        // Rename and Delete are behind the three dots, which say what they are.
        let names = Self.spoken(try #require(files.window.contentView))
        #expect(names.contains("More") && !names.contains("Rename") && !names.contains("Delete"), "\(names)")
    }

    /// A second try that failed leaves the first one's lines, with Copy and Save for them.
    @Test func aFailedMeetingWithAnEarlierTextKeepsCopyAndSave() async throws {
        let calls = Calls()
        let meeting = Self.meeting(state: .failed("Couldn't transcribe this meeting."))
        let drawn = try await drawn(page([meeting], calls))
        defer { drawn.close() }
        for words in ["Thanks for joining today", "Couldn't transcribe", "Try again", "Copy", "Save"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        #expect(!MeetingsPage.hasText(Self.meeting(state: .failed("x"), turns: [])))
        #expect(!MeetingsPage.hasText(Self.meeting(state: .working(0.2))))
    }

    /// In the app's own window: the page is there under the question, and after the meeting is gone.
    @Test(.keyWindow) func deletingLeavesThePageInTheWindow() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-window-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = Library()
        library.meetings = [Self.meeting("Made-up first"), Self.meeting("Made-up second")]
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: folder), settings: SettingsStore(defaults: MemoryDefaults()),
            microphones: { [] }, pages: Set(Page.allCases), library: library,
            meetings: MeetingActions(delete: { id in library.meetings.removeAll { $0.id == id } }))
        defer { main.window.close() }
        main.place.page = .meetings
        let drawn = Drawn(main.window)
        try await drawn.read(until: "Made-up second")
        main.meetings.askToDelete(library.meetings[0].id)
        try await drawn.read(until: "Delete this meeting?")
        #expect(drawn.shows("Record meeting"), "\(drawn.lines.map(\.text))")
        main.meetings.delete()
        try await drawn.read(untilGone: "Delete this meeting?")
        try await drawn.settle()
        for words in ["Made-up second", "Record meeting", "Sounds good to me"] {
            #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))")
        }
        #expect(!drawn.shows("Made-up first"))
    }

    /// Everything VoiceOver is told as help, which is also what a tooltip says.
    private func help(in drawn: Drawn) throws -> [String] {
        func help(_ element: NSObject, depth: Int) -> [String] {
            func ask(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
            }
            let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
            return ((ask("accessibilityHelp") as? String).map { [$0] } ?? [])
                + children.flatMap { help($0, depth: depth + 1) }
        }
        return help(try #require(drawn.window.contentView), depth: 0)
    }

    /// Which colour is who, for someone who points at the bar.
    @Test func theBarSaysWhichLineIsYours() async throws {
        let model = page([Self.meeting()])
        let drawn = try await drawn(model)
        defer { drawn.close() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let said = try help(in: drawn)
        #expect(said.contains("You are the dark line, and on top when both talk"), "\(said)")
    }

    /// A click on a line jumps there and leaves the player as it was, so it doesn't say "play".
    @Test func aLineSaysAClickGoesThere() async throws {
        let model = page([Self.meeting()])
        let drawn = try await drawn(model)
        defer { drawn.close() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let said = try help(in: drawn)
        #expect(said.contains { $0.hasPrefix("Go to 0:") }, "\(said)")
        #expect(!said.contains { $0.hasPrefix("Play from") }, "\(said)")
    }

    /// Two tracks written as files, each with its own made-up tone.
    @Test func bothTracksPlayTogether() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-play-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: 2, to: folder.appending(path: "me.mov"))
        try Self.tone(seconds: 3, to: folder.appending(path: "them.mov"))
        let player = MeetingPlayer()
        await player.load(folder, seconds: 3)
        let item = try #require(player.player.currentItem)
        let tracks = try await item.asset.loadTracks(withMediaType: .audio)
        #expect(tracks.count == 2)
        for track in tracks { #expect(try await track.load(.timeRange).start == .zero) }
        #expect(abs(try await item.asset.load(.duration).seconds - 3) < 0.2)

        // One side missing still plays the other.
        try FileManager.default.removeItem(at: folder.appending(path: "me.mov"))
        await player.load(folder, seconds: 3)
        #expect(try await player.player.currentItem?.asset.loadTracks(withMediaType: .audio).count == 1)
    }

    static func tone(seconds: Double, to url: URL) throws {
        let made = url.deletingPathExtension().appendingPathExtension("m4a")
        do {
            let file = try AVAudioFile(forWriting: made, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
            ])
            let buffer = try #require(
                AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(48_000 * seconds)))
            buffer.frameLength = buffer.frameCapacity
            for i in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][i] = sin(Float(i) * 0.05) * 0.2 }
            try file.write(from: buffer)
        }
        try FileManager.default.moveItem(at: made, to: url)
    }

    @Test(arguments: [
        (Set<Side>([.them]), "Only your voice"), ([.me], "Only their voices"), ([.me, .them], "No sound was recorded"),
    ] as [(Set<Side>, String)])
    func aMissingSideIsNamed(missing: Set<Side>, words: String) async throws {
        let model = page([Self.meeting(missing: missing)])
        #expect(MeetingText.missing(missing) == words)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(drawn.shows(words))
    }

    @Test(arguments: [
        (StopReason.sleep, "the Mac went to sleep"), (.diskFull, "less than 2 GB was free"), (.quit, "the app quit"),
        (.silence, "nobody spoke for 15 minutes"), (.crash, "the app closed unexpectedly"),
        (.writeFailed, "it couldn't be saved"),
    ])
    func whyItStopped(reason: StopReason, words: String) async throws {
        #expect(MeetingText.why(reason) == "Stopped because \(words).")
        let drawn = try await drawn(page([Self.meeting(stopped: reason)]))
        defer { drawn.close() }
        #expect(drawn.shows(words))
    }

    @Test func aMeetingStoppedByHandSaysNothingAboutIt() {
        #expect(MeetingText.why(.user) == nil)
        #expect(MeetingText.why(nil) == nil)
        #expect(MeetingText.missing([]) == nil)
    }

    /// Cancelled, never saved: the window starts in the user's Documents and a test can't move it.
    @Test(.enabled(if: panelChecks), .keyWindow) func saveToFileBringsUpTheSaveWindowForTheMeeting() async throws {
        let model = page([Self.meeting()])
        let drawn = Drawn(MeetingsPage(model: model), width: 792, height: 690, takesKey: true)
        defer { drawn.close() }
        drawn.window.makeKey()
        // Without this the panel would open in the middle of the screen.
        try #require(NSApp.keyWindow === drawn.window)
        try await drawn.read(until: "Save")
        // The header's buttons are read as one line, with "Save" right of its middle.
        let line = try #require(drawn.lines.first { $0.text.contains("Save") }, "no Save: \(drawn.lines.map(\.text))")
        try drawn.click(at: CGPoint(x: line.at.x + (line.text.contains("Copy") ? 20 : 0), y: line.at.y))
        await eventually { drawn.window.attachedSheet != nil }
        let panel = try #require(drawn.window.attachedSheet as? NSSavePanel)
        #expect(panel.nameFieldStringValue == "Website plan.txt")
        #expect(panel.allowedContentTypes == [.plainText])
        await cancel(panel, on: drawn.window)
        #expect(model.message == nil)
    }

    /// Through the page: its "more" button, the menu that button shows, and that menu's own items.
    @Test func deleteAsksFirst() async throws {
        let calls = Calls()
        let meeting = Self.meeting()
        let model = page([meeting], calls)
        var menus: [NSMenu] = []
        var anchors: [CGRect] = []
        model.popUp = { menu, button in
            menus.append(menu)
            anchors.append(button.convert(button.bounds, to: nil))
        }
        let drawn = try await drawn(model)
        defer {
            drawn.window.attachedSheet.map { drawn.window.endSheet($0) }
            drawn.close()
        }
        // The "more" button is at the top right of the page.
        try drawn.click(at: CGPoint(x: 792 - 12 - 24 - 16, y: 690 - 26 - 17))
        await eventually { !menus.isEmpty }
        let menu = try #require(menus.first)
        // It opens at the button, wherever the pointer is.
        #expect(try #require(anchors.first).contains(CGPoint(x: 792 - 12 - 24 - 16, y: 690 - 26 - 17)))
        #expect(menu.items.map(\.title) == ["Rename", "Show in Finder", "Transcribe again", "", "Delete"])
        menu.performActionForItem(at: 4)
        #expect(model.deleting == meeting.id)
        #expect(calls.deleted.isEmpty)
        model.delete()
        #expect(calls.deleted == [meeting.id])
        #expect(model.deleting == nil)
        menu.performActionForItem(at: 1)
        menu.performActionForItem(at: 2)
        #expect(calls.shown == [meeting.id])
        #expect(calls.again == [meeting.id])
    }

    /// The meeting that is running: it says so, and offers nothing that would be refused.
    @Test func theRunningMeetingSaysItIsBeingRecorded() async throws {
        var running = Self.meeting("Meeting now", state: .waiting, stopped: nil, turns: [])
        running.seconds = 0
        let model = page([running, Self.meeting("Earlier one")])
        model.library.live = LiveMeeting(isRecording: true, elapsed: 700, me: [], them: [], notice: nil)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(model.isBeingRecorded(running))
        #expect(drawn.shows("Recording now"))
        #expect(drawn.shows("11:40"))
        #expect(drawn.shows("The transcript comes after you stop"))
        for words in ["Waiting", "under a minute", "Try again", "Copy", "Save"] { #expect(!drawn.shows(words), "\(words)") }
        #expect(model.menu(for: running).items.map(\.title) == ["Rename", "Show in Finder"])
        // Once it is stopped it waits like any other.
        model.library.live = nil
        #expect(!model.isBeingRecorded(running))
    }

    /// Times from an hour on stay on one line.
    @Test func longTimesStayOnOneLine() async throws {
        var long = Self.meeting(turns: [Turn(side: .me, start: 9_000, text: "Much later.")])
        long.seconds = 36_610
        let model = page([long])
        // The line's time shows under the pointer.
        model.pointed = 0
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(drawn.shows("2:30:00"), "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("10:10:10"))
    }

    /// Files shorter than the meeting says: playing stops where the sound does, and Play starts again.
    @Test func playingStopsWhereTheSoundEnds() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-end-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["me.mov", "them.mov"] { try Self.tone(seconds: 1, to: folder.appending(path: name)) }
        let player = MeetingPlayer()
        player.player.isMuted = true
        await player.load(folder, seconds: 5)
        #expect(abs(player.length - 1) < 0.2)
        player.seek(to: 4)
        #expect(player.time == player.length)
        player.seek(to: 0)
        player.toggle()
        for _ in 0..<500 where player.isPlaying { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!player.isPlaying)
        #expect(player.time == player.length)
        player.toggle()
        #expect(player.isPlaying)
        #expect(player.time == 0)
        player.pause()
    }

    /// Recording another meeting pauses the one being listened to and keeps its place.
    @Test func aRecordingElsewhereKeepsThePlace() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-keep-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: 8, to: folder.appending(path: "me.mov"))
        let library = Library()
        library.meetings = [Self.meeting()]
        let model = MeetingsModel(library: library, actions: actions(Calls(), folder: folder))
        model.player.player.isMuted = true
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        // Not chosen in the list: it is open because it is the newest.
        let listened = try #require(model.shown)
        model.jump(to: 5)
        model.play()
        holdStill(model.player)
        #expect(model.player.isPlaying)

        var running = Self.meeting("Meeting now", state: .waiting, stopped: nil, turns: [])
        running.seconds = 0
        library.meetings.insert(running, at: 0)
        library.live = LiveMeeting(isRecording: true, elapsed: 1, me: [], them: [], notice: nil)
        await eventually { !model.player.isPlaying }
        // The Mac's sound is being recorded now.
        #expect(!model.player.isPlaying)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.shown?.id == listened.id)
        #expect(model.player.time >= 5)
        library.live = nil
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.player.time >= 5)
    }

    /// Holds the audio where it is while the page goes on counting it as playing, so only the page's own code
    /// can stop it. The sound can't run out however long the main thread is busy between two steps.
    private func holdStill(_ player: MeetingPlayer) { player.player.pause() }

    /// Clicking the open meeting's row, or a deletion that removes nothing, leaves Play working.
    @Test func theOpenMeetingCanStillBePlayedAfterAClickOnItsRow() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-again-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: 6, to: folder.appending(path: "me.mov"))
        let library = Library()
        library.meetings = [Self.meeting()]
        let model = MeetingsModel(library: library, actions: actions(Calls(), folder: folder))
        model.player.player.isMuted = true
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        let open = try #require(model.shown)
        model.jump(to: 4)
        model.play()
        holdStill(model.player)
        // A click on its own row leaves the sound as it is.
        try drawn.click(open.name)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.player.isPlaying)
        #expect(model.player.time >= 4)
        // A deletion that didn't happen only pauses it.
        model.askToDelete(open.id)
        model.delete()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!model.player.isPlaying)
        #expect(model.player.hasSound)
        model.play()
        #expect(model.player.isPlaying)
        model.player.pause()
    }

    /// A meeting's folder with made-up sound and, beside it, a made-up screen recording.
    private func filmed(sound: Double = 6, film: Int = 6) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-film-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: sound, to: folder.appending(path: "me.mov"))
        try await MadeUpFilm.write(seconds: film, to: folder.appending(path: "screen.mov"))
        return folder
    }

    private func videoModel(_ folder: URL, hasVideo: Bool = true, showsVideo: Bool = true) -> MeetingsModel {
        var meeting = Self.meeting()
        meeting.hasVideo = hasVideo
        let library = Library()
        library.meetings = [meeting]
        let model = MeetingsModel(library: library, actions: actions(Calls(), folder: folder), showsVideo: showsVideo)
        model.player.player.isMuted = true
        return model
    }

    /// The grey of the picture at the player's place, which is the second of the recording it shows.
    private func picture(_ output: AVPlayerItemVideoOutput, _ player: AVPlayer) async throws -> Int {
        var found: CVPixelBuffer?
        for _ in 0..<200 where found == nil {
            found = output.copyPixelBuffer(forItemTime: player.currentTime(), itemTimeForDisplay: nil)
            if found == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let pixels = try #require(found, "no picture")
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        return Int(try #require(CVPixelBufferGetBaseAddress(pixels)).load(fromByteOffset: 1, as: UInt8.self))
    }

    @Test func thePictureFollowsTheSound() async throws {
        let folder = try await filmed()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = videoModel(folder)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        try await drawn.read()
        // The page's own picture, fed by the one player that plays the sound.
        let shown = try #require(drawn.find(PictureView.self).first, "no picture on the page")
        #expect(shown.layerPlayer === model.player.player)
        let item = try #require(model.player.player.currentItem)
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(output)

        model.jump(to: 4.5)
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs(try await picture(output, model.player.player) - MadeUpFilm.grey(4)) < 12)
        model.jump(to: 1.5)
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs(try await picture(output, model.player.player) - MadeUpFilm.grey(1)) < 12)

        // Playing stops here by itself: with the main thread held, the pause can come seconds late.
        item.forwardPlaybackEndTime = CMTime(seconds: 3.5, preferredTimescale: 600)
        model.play()
        await eventually { model.player.player.currentTime().seconds > 2.3 }
        model.player.pause()
        // The player takes a moment to come to rest.
        try await Task.sleep(for: .milliseconds(300))
        let stopped = model.player.player.currentTime().seconds
        #expect(stopped > 2.3)
        let second = Int(stopped)
        // The picture can lag the player by a frame when the Mac is busy.
        var shade = try await picture(output, model.player.player)
        for _ in 0..<50 where abs(shade - MadeUpFilm.grey(second)) >= 12 {
            try await Task.sleep(for: .milliseconds(40))
            shade = try await picture(output, model.player.player)
        }
        #expect(abs(shade - MadeUpFilm.grey(second)) < 12, "\(stopped): \(shade)")
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.player.player.currentTime().seconds == stopped)
    }

    @Test func aClickOnTheFilmPlaysAndPauses() async throws {
        let folder = try await filmed()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = videoModel(folder)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        try await drawn.read()
        let film = try #require(drawn.find(PictureView.self).first, "no picture on the page")
        let middle = film.convert(CGPoint(x: film.bounds.midX, y: film.bounds.midY), to: nil)
        try drawn.click(at: middle)
        await eventually { model.player.isPlaying }
        #expect(model.player.isPlaying)
        try drawn.click(at: middle)
        await eventually { !model.player.isPlaying }
        #expect(!model.player.isPlaying)
        #expect(model.player.time < model.player.length - 1, "stopped, not run out")
    }

    /// "Try again" takes the bar away, so nothing on the page could stop what still sounds.
    @Test(arguments: [false, true]) func transcribingAgainStopsWhatPlays(waits: Bool) async throws {
        let folder = try await filmed()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = videoModel(folder)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        model.play()
        #expect(model.player.isPlaying)
        model.library.meetings[0].state = waits ? .waiting : .working(0.1)
        await eventually { !model.player.isPlaying }
        #expect(!model.player.isPlaying)
        await eventually { model.player.player.rate == 0 }
        #expect(model.player.player.rate == 0)
        #expect(model.player.time < model.player.length - 1, "stopped, not run out")
    }

    /// A film that runs on after the sound doesn't make the meeting longer.
    @Test func theSoundSaysHowLongTheMeetingPlays() async throws {
        let folder = try await filmed(sound: 2, film: 5)
        defer { try? FileManager.default.removeItem(at: folder) }
        let player = MeetingPlayer()
        await player.load(folder, seconds: 9, video: true)
        #expect(player.hasSound)
        #expect(abs(player.length - 2) < 0.2)
    }

    @Test(arguments: [(false, true), (true, false)])
    func aMeetingWithoutVideoLooksAsBefore(hasVideo: Bool, showsVideo: Bool) async throws {
        let folder = try await filmed()
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = videoModel(folder, hasVideo: hasVideo, showsVideo: showsVideo)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        try await drawn.read()
        #expect(drawn.find(PictureView.self).isEmpty)
        let video = try await model.player.player.currentItem?.asset.loadTracks(withMediaType: .video)
        #expect(video?.isEmpty == true)
        #expect(drawn.shows("Thanks for joining today"))
    }

    /// The smallest window the app allows, with the notes a meeting can have, and larger ones.
    @Test(arguments: [(820.0, 492.0, true), (1_080.0, 632.0, false), (1_512.0, 900.0, false)])
    func theVideoStaysWhileTheTextScrolls(width: Double, height: Double, notices: Bool) async throws {
        let folder = try await filmed()
        defer { try? FileManager.default.removeItem(at: folder) }
        var meeting = Self.meeting(
            missing: notices ? [.them] : [], stopped: notices ? .silence : .user,
            turns: (0..<40).map { Turn(side: $0 % 2 == 0 ? .me : .them, start: Double($0), text: "Made-up line.") })
        meeting.hasVideo = true
        let library = Library()
        library.meetings = [meeting]
        let model = MeetingsModel(library: library, actions: actions(Calls(), folder: folder), showsVideo: true)
        let drawn = Drawn(MeetingsPage(model: model), width: width, height: height)
        defer { drawn.close() }
        await eventually { model.player.hasPicture }
        try await drawn.read()
        let picture = try #require(drawn.find(PictureView.self).first, "no picture")
        #expect(picture.frame.height >= 140 && picture.frame.height <= 262, "\(picture.frame.size)")
        #expect(picture.enclosingScrollView == nil, "the picture scrolls away with the text")
        // Room to read under it: the transcript is the other scroll area, beside the list's.
        let areas: [NSScrollView] = drawn.find(NSScrollView.self)
        let long = areas.filter { area in (area.documentView?.frame.height ?? 0) > 1_000 }
        let text = try #require(long.first, "no transcript")
        #expect(text.frame.height >= 100, "\(text.frame.size)")
    }

    @Test(arguments: [(true, true, true), (false, true, false), (true, false, false)])
    func theListSaysWhichMeetingHasVideo(hasVideo: Bool, showsVideo: Bool, says: Bool) async throws {
        var meeting = Self.meeting()
        meeting.hasVideo = hasVideo
        let library = Library()
        library.meetings = [meeting]
        let model = MeetingsModel(library: library, actions: actions(Calls()), showsVideo: showsVideo)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(drawn.shows("with video") == says, "\(drawn.lines.map(\.text))")
    }

    /// The recording says it has a film, but the file is gone, or has no picture in it.
    @Test(arguments: [false, true])
    func aFilmThatCannotBeShownLeavesNoBox(fileWithoutPicture: Bool) async throws {
        let folder = try await filmed()
        defer { try? FileManager.default.removeItem(at: folder) }
        let film = folder.appending(path: "screen.mov")
        try FileManager.default.removeItem(at: film)
        if fileWithoutPicture { try Self.tone(seconds: 2, to: film) }
        let model = videoModel(folder)
        let drawn = try await drawn(model)
        defer { drawn.close() }
        await eventually { model.player.hasSound }
        try await drawn.read()
        #expect(model.player.hasSound)
        #expect(drawn.find(PictureView.self).isEmpty)
        #expect(drawn.shows("Thanks for joining today"))
    }

    /// The tracks were deleted outside the app: the text stays, and nothing offers to play or transcribe them.
    @Test func aGoneRecordingSaysSo() async throws {
        var meeting = Self.meeting()
        meeting.isRecordingGone = true
        let model = page([meeting])
        // Without the lines' own times, which start at 0:00 too.
        model.showsTimes = false
        let drawn = try await drawn(model)
        defer { drawn.close() }
        #expect(drawn.shows("The recording is gone"), "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("Thanks for joining today"))
        #expect(drawn.shows("Save"))
        // No player: neither of its two times.
        #expect(!drawn.shows("2:00"))
        #expect(!drawn.shows("0:00"))
        #expect(model.menu(for: meeting).items.map(\.title) == ["Rename", "Show in Finder", "", "Delete"])
    }

    @Test func withNoSoundThereIsNothingToPlay() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-none-\(UUID().uuidString)")
        let player = MeetingPlayer()
        await player.load(folder, seconds: 5)
        #expect(!player.hasSound)
        player.toggle()
        #expect(!player.isPlaying)
        // The lines and the drawing can still be clicked.
        player.seek(to: 3)
        #expect(player.time == 3)
    }

    /// What plays must not get into what is dictated.
    @Test func aDictationStopsTheSound() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-dictate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Long, so that it can't run out while the dictation is waited for.
        try Self.tone(seconds: 60, to: folder.appending(path: "me.mov"))
        let library = Library()
        library.meetings = [Self.meeting()]
        let dictation = AppModel()
        let main = MainWindow(
            model: dictation, store: nil, models: .init(root: folder), settings: SettingsStore(defaults: MemoryDefaults()),
            microphones: { [] }, pages: Set(Page.allCases), library: library, meetings: actions(Calls(), folder: folder))
        let player = main.meetings.player
        player.player.isMuted = true
        main.place.page = .meetings
        main.window.styleMask = .borderless
        let drawn = Drawn(main.window)
        defer { drawn.close() }
        await eventually { player.hasSound }
        main.meetings.play()
        #expect(player.isPlaying)
        dictation.isRecording = true
        await eventually { !player.isPlaying }
        #expect(!player.isPlaying)
        await eventually { player.player.rate == 0 }
        #expect(player.player.rate == 0)
        #expect(player.time < player.length - 1, "stopped, not run out")
    }

    /// Nobody may hear what finishes opening after the page or the window has stopped its player.
    @Test(arguments: [false, true]) func whatWasStillBeingOpenedStaysShut(isAFile: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-opening-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: 3, to: folder.appending(path: "me.mov"))
        let player = MeetingPlayer()
        player.player.isMuted = true
        // Runs up to its first wait at once, so the stop comes while it is opening.
        let opening = Task.immediate {
            if isAFile {
                await player.load(folder.appending(path: "me.mov"), picture: false)
            } else {
                await player.load(folder, seconds: 3)
            }
        }
        player.stop()
        await opening.value
        #expect(player.player.currentItem == nil)
        #expect(!player.hasSound)
        player.toggle()
        #expect(!player.isPlaying)
    }

    @Test(.keyWindow) func closingTheWindowStopsTheSound() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-close-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.tone(seconds: 3, to: folder.appending(path: "me.mov"))
        let library = Library()
        library.meetings = [Self.meeting()]
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: folder), settings: SettingsStore(defaults: MemoryDefaults()),
            microphones: { [] }, pages: Set(Page.allCases), library: library, meetings: actions(Calls(), folder: folder))
        defer { main.window.close() }
        let player = main.meetings.player
        player.player.isMuted = true
        main.show(.meetings)
        await eventually { player.player.currentItem != nil }
        player.toggle()
        #expect(player.isPlaying)
        main.window.close()
        #expect(!player.isPlaying)
        await eventually { player.player.rate == 0 }
        #expect(player.player.rate == 0)
    }

    @Test func copyAndFileHaveTimesAndSpeakers() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-meeting-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let meeting = Self.meeting("Meeting, 3 March at 10:04")
        let model = page([meeting], pasteboard: pasteboard)
        model.copy(meeting)
        let copied = try #require(pasteboard.string(forType: .string))
        #expect(copied == Transcript.file(meeting))
        #expect(copied.contains("Me: Thanks for joining today."))
        #expect(copied.contains("Them: Sounds good to me."))
        #expect(copied.contains(Transcript.clock(75)))
        // A name with a colon still makes a file name.
        #expect(MeetingsModel.suggestedName(meeting) == "Meeting, 3 March at 10.04.txt")
        #expect(MeetingsModel.suggestedName(Self.meeting("a/b")) == "a-b.txt")
        model.save(meeting, to: folder.appending(path: "out.txt"))
        #expect(try String(contentsOf: folder.appending(path: "out.txt"), encoding: .utf8) == copied)
    }

    @Test(arguments: [
        (WorkState.waiting, "Waiting"), (.working(0.42), "Transcribing, 42%"),
        (.failed("The transcript didn't finish. Try again."), "The transcript didn't finish"),
    ])
    func anUnfinishedMeetingSaysWhereItStands(state: WorkState, words: String) async throws {
        let drawn = try await drawn(page([Self.meeting(state: state, turns: [])]))
        defer { drawn.close() }
        #expect(drawn.shows(words))
        #expect(drawn.shows("Try again") == { if case .failed = state { true } else { false } }())
    }

    @Test func recordButtonsBecomeStopWhileRecording() async throws {
        let calls = Calls()
        let library = Library()
        let settings = SettingsStore(defaults: MemoryDefaults())
        let model = MadeUp.model()
        let pages = Set(Page.allCases)
        let act = actions(calls)
        for recording in [false, true] {
            library.live = recording ? LiveMeeting(isRecording: true, elapsed: 5, me: [], them: [], notice: nil) : nil
            let views: [(String, Drawn)] = [
                ("home", Drawn(
                    HomePage(
                        model: model, history: HistoryModel(store: nil, app: model), settings: settings, store: nil,
                        pages: pages, library: library, meetings: act), width: 800, height: 700)),
                ("page", Drawn(MeetingsPage(model: MeetingsModel(library: library, actions: act)), width: 792, height: 690)),
                ("panel", Drawn(PanelView(model: model, pages: pages, library: library, meetings: act), width: PanelView.width, height: 600)),
            ]
            defer { views.forEach { $0.1.close() } }
            for (name, view) in views {
                try await view.read()
                // The menu bar window's tile says the time with it.
                let stop = name == "panel" ? "Stop, " : "Stop meeting"
                #expect(view.shows(stop) == recording, "\(name)")
                #expect(view.shows("Record meeting") == !recording, "\(name)")
                let before = (calls.started, calls.stopped)
                try view.click(recording ? stop : "Record meeting")
                await eventually { calls.started + calls.stopped > before.0 + before.1 }
                #expect(calls.started == before.0 + (recording ? 0 : 1), "\(name)")
                #expect(calls.stopped == before.1 + (recording ? 1 : 0), "\(name)")
            }
        }
    }

    @Test func theIconIsRedDuringAMeeting() async throws {
        let library = Library()
        let item = StatusItem(
            model: AppModel(), open: { _ in }, fix: { _ in }, stop: {}, pages: Set(Page.allCases), library: library)
        defer { NSStatusBar.system.removeStatusItem(item.item) }
        let button = try #require(item.item.button)
        #expect(button.image?.accessibilityDescription == "uxietranscribe")
        library.live = LiveMeeting(isRecording: true, elapsed: 1, me: [], them: [], notice: nil)
        await eventually { button.image?.accessibilityDescription == "Recording a meeting" }
        #expect(button.image?.accessibilityDescription == "Recording a meeting")
        #expect(button.image?.isTemplate == false)
        library.live = nil
        await eventually { button.image?.accessibilityDescription == "uxietranscribe" }
        #expect(button.image?.isTemplate == false)
    }
}

/// What VoiceOver turns on, which makes SwiftUI describe itself. It is one switch for the whole process, so it
/// goes off only when nobody needs it.
@MainActor enum VoiceOver {
    private static var users = 0

    static func on() {
        users += 1
        set(true)
    }

    static func off() {
        users -= 1
        if users == 0 { set(false) }
    }

    private static func set(_ value: Bool) {
        let asked = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApplication.shared.accessibilitySetValue(value, forAttribute: asked)
    }
}
