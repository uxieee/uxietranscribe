import AppKit
import Contracts
import CryptoKit
import Speech
import Foundation
import Storage
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct FilesPageTests {
    final class Calls {
        var added: [[URL]] = []
        var cancelled: [UUID] = []
        var retried: [UUID] = []
        var deleted: [UUID] = []
        var renamed: [(UUID, String)] = []
        var names: [String] { renamed.map(\.1) }
    }

    static func file(_ name: String = "talk.mp4", _ state: WorkState = .done, text: String = "Made-up file text") -> FileText {
        FileText(id: UUID(), url: URL(filePath: "/Made Up/\(name)"), addedAt: Date(), state: state, text: text)
    }

    func page(_ files: [FileText], pasteboard: NSPasteboard = .withUniqueName()) -> (FilesModel, Calls) {
        let library = Library()
        library.files = files
        let calls = Calls()
        let actions = FileActions(
            add: { calls.added.append($0) }, cancel: { calls.cancelled.append($0) },
            retry: { calls.retried.append($0) }, delete: { calls.deleted.append($0) },
            rename: { calls.renamed.append(($0, $1)) })
        return (FilesModel(library: library, actions: actions, copier: Copier(pasteboard: pasteboard)), calls)
    }

    // MARK: Deleting

    @Test func aTextIsAskedAboutBeforeItGoes() {
        let done = Self.file("a.mp3"), empty = Self.file("b.mp3", .failed("x"), text: "")
        let (model, calls) = page([done, empty])
        // Nothing to lose: no question.
        model.press(.delete, on: empty)
        #expect(calls.deleted == [empty.id])
        #expect(model.deleting == nil)
        model.press(.delete, on: done)
        #expect(model.deleting == done.id)
        #expect(calls.deleted == [empty.id])
        model.delete()
        #expect(calls.deleted == [empty.id, done.id])
        #expect(model.deleting == nil)
        model.press(.delete, on: done)
        model.open()
        #expect(model.deleting == nil, "the question isn't kept for the next visit")
    }

    @Test func theQuestionDeletesTheFileItWasAskedAbout() {
        let files = ["a.mp3", "b.mp3"].map { Self.file($0) }
        let (model, calls) = page(files)
        model.press(.delete, on: files[0])
        model.library.files.insert(Self.file("new.mp3", .working(0.5), text: ""), at: 0)
        model.library.files[2].state = .done
        model.delete()
        #expect(calls.deleted == [files[0].id])
    }

    /// The app's window on Files, far off the screen. What is deleted or cancelled leaves the list, as in the app.
    private final class Removed {
        var deleted: [UUID] = []
        var cancelled: [UUID] = []
        var gone: (UUID) -> Void = { _ in }
    }

    private func window(_ files: [FileText]) async throws -> (MainWindow, Drawn, Removed, () -> Void) {
        let (settings, clean) = try PagesTests.settings()
        let data = FileManager.default.temporaryDirectory.appending(path: "uxie-delete-\(UUID().uuidString)")
        let removed = Removed()
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: data), settings: settings, microphones: { [] },
            pages: Set(Page.allCases),
            files: FileActions(
                cancel: { removed.cancelled.append($0); removed.gone($0) },
                delete: { removed.deleted.append($0); removed.gone($0) }))
        removed.gone = { [weak main] id in main?.files.library.files.removeAll { $0.id == id } }
        main.files.library.files = files
        main.place.page = .files
        main.window.setContentSize(CGSize(width: 1_080, height: 700))
        let drawn = Drawn(main.window)
        try await drawn.read(until: files[0].title)
        try await drawn.settle()
        return (main, drawn, removed, { drawn.close(); clean() })
    }

    /// The first click on a word, and a second of the same double click on the spot, a moment later.
    private func doubleClick(_ drawn: Drawn, _ words: String, apart: Int) async throws -> Duration {
        let spot = try #require(drawn.lines.first { $0.text.contains(words) }, "\(drawn.lines.map(\.text))").at
        let began = ContinuousClock.now
        try drawn.click(at: spot)
        try await Task.sleep(for: .milliseconds(apart))
        let after = ContinuousClock.now - began
        try drawn.click(at: spot, count: 2)
        try await Task.sleep(for: .milliseconds(300))
        return after
    }

    /// Delete behind the three dots, double-clicked: the second click lands where the list was.
    @Test(.keyWindow, arguments: [80, 150, 250, 450]) func aDoubleClickOnDeleteDeletesNoText(apart: Int) async throws {
        let files = ["a.mp3", "b.mp3", "c.mp3"].map { Self.file($0, text: "Made-up words.") }
        let (main, drawn, removed, done) = try await window(files)
        defer { done() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let list = try await drawn.openMore()
        let popped = try #require(list.window)
        let row = try #require(list.rows.first { $0.item.title == "Delete" }, "\(list.rows.map(\.item.title))")
        let inList = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        let under = drawn.window.convertPoint(fromScreen: popped.convertPoint(toScreen: inList))
        let began = ContinuousClock.now
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            popped.sendEvent(
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: inList, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: popped.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        #expect(main.files.deleting == files[0].id, "asked about")
        try await Task.sleep(for: .milliseconds(apart))
        let after = ContinuousClock.now - began
        try drawn.click(at: under, count: 2)
        try await Task.sleep(for: .milliseconds(300))
        #expect(removed.deleted.isEmpty)
        #expect(main.files.library.files.count == 3)
        // On a busy Mac the second click can come too late to be one of a double click.
        if after < Question.deaf { #expect(main.files.deleting == files[0].id, "the question is still there") }
    }

    @Test(.keyWindow, arguments: [80, 250, 450]) func aDoubleClickOnCancelDeletesNoText(apart: Int) async throws {
        var files = ["b.mp3", "c.mp3"].map { Self.file($0, text: "Made-up words.") }
        files.insert(Self.file("a.mp3", .waiting, text: ""), at: 0)
        let (main, drawn, removed, done) = try await window(files)
        defer { done() }
        _ = try await doubleClick(drawn, "Cancel", apart: apart)
        #expect(removed.cancelled == [files[0].id])
        #expect(removed.deleted.isEmpty)
        #expect(main.files.library.files.map(\.id) == [files[1].id, files[2].id])
    }

    @Test(.keyWindow) func theQuestionsOwnDeleteTakesOneTextAndCancelTakesNone() async throws {
        let files = ["a.mp3", "b.mp3"].map { Self.file($0, text: "Made-up words.") }
        let (main, drawn, removed, done) = try await window(files)
        defer { done() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        func askToDelete() async throws {
            let list = try await drawn.openMore()
            #expect(list.rows.first { $0.item.title == "Delete" }?.accessibilityPerformPress() == true)
        }
        try await askToDelete()
        try await drawn.read(until: "Delete this text?")
        try await drawn.settle()
        #expect(drawn.shows("Your file stays where it is."), "\(drawn.lines.map(\.text))")
        try drawn.click("Cancel")
        try await drawn.read(untilGone: "Delete this text?")
        #expect(removed.deleted.isEmpty)
        try await drawn.settle()
        try await askToDelete()
        try await drawn.read(until: "Delete this text?")
        try await drawn.settle()
        // The red answer, under the question's line, clicked twice.
        let answer = try #require(drawn.lines.first { $0.text == "Delete" }, "\(drawn.lines.map(\.text))").at
        try drawn.click(at: answer)
        try await Task.sleep(for: .milliseconds(150))
        try drawn.click(at: answer, count: 2)
        await eventually { removed.deleted == [files[0].id] }
        #expect(removed.deleted == [files[0].id])
        #expect(main.files.library.files.map(\.id) == [files[1].id])
    }

    // MARK: Times

    /// A file whose times were kept, with a second time in its first paragraph; `speakers` names who talks.
    static func timedFile(speakers: Bool = false) -> FileText {
        var file = Self.file(text: "The first point is the price. The second one is the date.\n\nThen we stop here.")
        file.paragraphs = [
            Paragraph(
                start: 0, speaker: speakers ? 1 : nil, text: "The first point is the price. The second one is the date.",
                marks: [TimeMark(word: 6, time: 31)]),
            Paragraph(start: 64, speaker: speakers ? 2 : nil, text: "Then we stop here."),
        ]
        return file
    }

    private func shown(_ model: FilesModel) async throws -> (Drawn, () -> Void) {
        let (store, clean) = try PagesTests.settings()
        let drawn = Drawn(FilesPage(model: model, settings: store), width: 792, height: 690)
        try await drawn.read()
        try await drawn.settle()
        return (drawn, { drawn.close(); clean() })
    }

    @Test func timesAreOffForFilesAndKept() {
        let defaults = MemoryDefaults(), store = SettingsStore(defaults: defaults)
        let model = FilesModel(library: Library(), actions: FileActions(), settings: store)
        #expect(!model.showsTimes)
        model.showsTimes = true
        // As after a restart: the settings are read anew.
        let again = SettingsStore(defaults: defaults)
        #expect(FilesModel(library: Library(), actions: FileActions(), settings: again).showsTimes)
        #expect(again.value.fileTimes && again.value.meetingTimes)
    }

    @Test(arguments: [(true, false), (false, false), (true, true), (false, true)])
    func aFilesPageCopyAndSaveFollowTimes(times: Bool, speakers: Bool) async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let file = Self.timedFile(speakers: speakers)
        let (model, _) = page([file], pasteboard: pasteboard)
        model.showsTimes = times
        let (drawn, done) = try await shown(model)
        defer { done() }
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        #expect(MeetingsPageTests.timesSwitch(drawn) == (times ? "On" : "Off"))
        #expect(drawn.shows("0:31") == times, "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("1:04") == times)
        #expect(drawn.shows("Speaker 2") == speakers)
        model.press(.copy, on: file)
        #expect(pasteboard.string(forType: .string) == Transcript.file(file, times: times))
        #expect(model.words(of: file) == Transcript.file(file, times: times))
        // With times off and nobody named, the text is what it always was.
        if !times, !speakers { #expect(model.words(of: file) == file.text) }
    }

    /// Written before times were kept: nothing to switch, and copied as it was.
    @Test func anOlderFileHasNoTimesControl() async throws {
        var old = Self.file(text: "Made-up words from before.")
        old.paragraphs = [Paragraph(start: 0, speaker: 1, text: "Made-up words from before.", marks: nil)]
        for file in [Self.file(text: "Made-up words from before."), old] {
            let (model, _) = page([file])
            model.showsTimes = true
            let (drawn, done) = try await shown(model)
            defer { done() }
            VoiceOver.on()
            defer { VoiceOver.off() }
            try await drawn.read()
            #expect(MeetingsPageTests.timesSwitch(drawn) == nil)
            #expect(!drawn.shows("0:00"))
            #expect(model.words(of: file) == file.text)
        }
    }

    /// With the text in lines, Select All in one takes them all and Copy writes the whole with its times.
    @Test func selectAllAndCopyTakeTheWholeTextWithItsTimes() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let file = Self.timedFile()
        let (model, _) = page([file], pasteboard: pasteboard)
        model.showsTimes = true
        let (drawn, done) = try await shown(model)
        defer { done() }
        let pieces = drawn.find(MenuTextView.self)
        #expect(pieces.count == 3)
        let first = try #require(pieces.first)
        first.selectAll(nil)
        await eventually { drawn.find(MenuTextView.self).allSatisfy { $0.selectedRange().length == $0.string.utf16.count } }
        #expect(drawn.find(MenuTextView.self).allSatisfy { $0.selectedRange().length == $0.string.utf16.count })
        first.copy(nil)
        #expect(pasteboard.string(forType: .string) == Transcript.file(file, times: true))
    }

    /// What is selected on the page, piece by piece.
    private func selected(_ drawn: Drawn) -> [Int] { drawn.find(MenuTextView.self).map { $0.selectedRange().length } }

    /// Select All in one piece, and wait until every piece has it.
    private func selectAll(_ drawn: Drawn) async throws {
        try #require(drawn.find(MenuTextView.self).first).selectAll(nil)
        await eventually { self.selected(drawn).allSatisfy { $0 > 0 } }
        #expect(selected(drawn).allSatisfy { $0 > 0 })
    }

    /// A selection belongs to the text it was made in.
    @Test func selectAllDoesntOutliveItsText() async throws {
        let files = ["a.mp3", "b.mp3"].map { name in
            var file = Self.timedFile()
            file = FileText(
                id: UUID(), url: URL(filePath: "/Made Up/\(name)"), addedAt: Date(), state: .done, text: file.text,
                paragraphs: file.paragraphs)
            return file
        }
        let (model, _) = page(files)
        model.showsTimes = true
        let (drawn, done) = try await shown(model)
        defer { done() }
        /// Waits for the pieces to be `wanted`: the page that was on show is still there, selection and all, while
        /// it fades, and with other tests at work that takes longer than the picture takes to stand still. A
        /// selection that did outlive its text never comes to that.
        func settled(_ wanted: [Int]) async throws {
            try await drawn.settle()
            for _ in 0..<500 where selected(drawn) != wanted { try await Task.sleep(for: .milliseconds(10)) }
        }

        // A file added here arrives and is the one on show.
        try await selectAll(drawn)
        var new = Self.timedFile()
        new = FileText(
            id: UUID(), url: URL(filePath: "/Made Up/new.mp3"), addedAt: Date(), state: .done, text: new.text,
            paragraphs: new.paragraphs)
        #expect(model.add([new.url]))
        model.library.files.insert(new, at: 0)
        try await settled([0, 0, 0])
        #expect(model.shown?.id == new.id)
        #expect(selected(drawn) == [0, 0, 0], "a file that was added")
        // Another file picked in the list, and back again.
        model.select(files[0].id)
        try await settled([0, 0, 0])
        try await selectAll(drawn)
        model.select(files[1].id)
        try await settled([0, 0, 0])
        #expect(selected(drawn) == [0, 0, 0], "the next file")
        model.select(files[0].id)
        try await settled([0, 0, 0])
        #expect(selected(drawn) == [0, 0, 0], "and back")
        // Times off and on again.
        try await selectAll(drawn)
        model.showsTimes = false
        try await settled([0])
        #expect(selected(drawn) == [0], "one piece")
        model.showsTimes = true
        try await settled([0, 0, 0])
        #expect(selected(drawn) == [0, 0, 0], "times on again")
    }

    /// Nor the page: left and come back to, nothing is selected.
    @Test(.keyWindow) func selectAllDoesntOutliveThePage() async throws {
        let (main, drawn, _, done) = try await window([Self.timedFile()])
        defer { done() }
        main.files.showsTimes = true
        try await drawn.settle()
        try await selectAll(drawn)
        main.place.page = .meetings
        try await drawn.read(untilGone: "Then we stop here")
        main.place.page = .files
        try await drawn.read(until: "Then we stop here")
        try await drawn.settle()
        #expect(selected(drawn) == [0, 0, 0])
    }

    /// A long file's words are split once, not again when the page is drawn anew.
    @Test func theLinesOfAFileAreMadeOnce() async throws {
        var file = Self.file("long.mp3", text: "Made-up words of a long talk.")
        file.paragraphs = (0..<400).map { n in
            Paragraph(
                start: Double(n) * 20, speaker: nil, text: "Made-up words of part \(n), and then some more of it.",
                marks: [TimeMark(word: 5, time: Double(n) * 20 + 10)])
        }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let (model, _) = page([file], pasteboard: pasteboard)
        model.showsTimes = true
        let (drawn, done) = try await shown(model)
        defer { done() }
        #expect(model.partsMade == 1)
        try #require(drawn.find(MenuTextView.self).first).selectAll(nil)
        model.press(.copy, on: file)
        try await drawn.settle()
        #expect(model.partsMade == 1)
        // With the times off the page is one piece, and on again they are as they were.
        model.showsTimes = false
        try await drawn.settle()
        model.showsTimes = true
        try await drawn.settle()
        #expect(model.partsMade == 1)
        model.library.files[0].paragraphs.removeLast()
        try await drawn.settle()
        #expect(model.partsMade == 2, "a new text makes them again")
    }

    @Test func withTimesOffTheTextIsOnePiece() async throws {
        let (model, _) = page([Self.timedFile()])
        let (drawn, done) = try await shown(model)
        defer { done() }
        #expect(drawn.find(MenuTextView.self).map(\.string) == [Self.timedFile().text])
    }

    @Test func everyStateHasItsButtons() {
        #expect(FileRow.buttons(.waiting) == [.cancel])
        #expect(FileRow.buttons(.working(0.4)) == [.cancel])
        #expect(FileRow.buttons(.done) == [.copy, .save, .delete])
        #expect(FileRow.buttons(.failed("x")) == [.retry, .delete])
        // Words an earlier try left can still be taken away.
        #expect(FileRow.buttons(.failed("x"), hasText: true) == [.retry, .copy, .save, .delete])
    }

    @Test func theButtonsDoWhatTheySay() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let one = Self.file(text: "Made-up result")
        let (model, calls) = page([one], pasteboard: pasteboard)
        model.press(.cancel, on: one)
        model.press(.retry, on: one)
        model.press(.delete, on: one)
        model.delete()
        model.press(.copy, on: one)
        #expect(calls.cancelled == [one.id])
        #expect(calls.retried == [one.id])
        #expect(calls.deleted == [one.id])
        #expect(pasteboard.string(forType: .string) == "Made-up result")
        #expect(model.copier.label(for: one.id) == "Copied")
    }

    @Test func aRowSaysWhereItStands() {
        func line(_ state: WorkState, waits: Bool = false) -> String {
            FileRow.line(Self.file("a.mp3", state, text: "First part.\n\nSecond part."), waitsForModel: waits)
        }
        #expect(line(.waiting) == "Waiting")
        #expect(line(.waiting, waits: true) == "Waiting for a model")
        #expect(line(.working(0.384)) == "Transcribing, 38%")
        // A finished one says when, and nothing of its text, however long.
        #expect(line(.done) == "Today")
        // A model that is missing only matters to what waits.
        #expect(line(.done, waits: true) == "Today")
    }

    @Test(arguments: [
        "The file is no longer there.", "This file can't be opened.", "There is no sound in this file.",
        "Stopped when the app quit.",
    ])
    func errorsArePlain(sentence: String) {
        #expect(FileRow.line(Self.file("a.mp3", .failed(sentence)), waitsForModel: false) == sentence)
    }

    /// Read off the drawn page, state by state.
    @Test(arguments: [
        (WorkState.waiting, ["Waiting", "Cancel"], ["Copy", "Delete"]),
        (.working(0.38), ["Transcribing with Parakeet Ultra", "38%", "Cancel"], ["Copy", "Delete"]),
        // Rename and Delete are behind the three dots.
        (.done, ["Made-up file text", "Copy", "Save"], ["Cancel", "Try again", "Rename", "Delete"]),
        (.failed("The file is no longer there."), ["The file is no longer there.", "Try again"], ["Copy", "Cancel", "Delete"]),
    ] as [(WorkState, [String], [String])])
    func thePageShowsEachState(state: WorkState, there: [String], missing: [String]) async throws {
        let (model, _) = page([Self.file("talk.mp4", state, text: state == .done ? "Made-up file text" : "")])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 1_080, height: 640)
        defer { drawn.close() }
        try await drawn.read()
        for words in there + ["talk.mp4", "Add files"] { #expect(drawn.shows(words), "\(words): \(drawn.lines.map(\.text))") }
        for words in missing { #expect(!drawn.shows(words), "\(words)") }
    }

    /// A long name keeps its end, where the kind of file is.
    @Test func aLongNameInTheListIsCutInTheMiddle() async throws {
        let (model, _) = page([Self.file("made-up-recording-of-the-whole-weekly-planning-call-final.mp4")])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 1_080, height: 640)
        defer { drawn.close() }
        try await drawn.read()
        // The list is at the left; the card shows the whole name.
        let row = try #require(
            drawn.lines.filter { $0.text.hasPrefix("made-up") }.min { $0.at.x < $1.at.x }, "\(drawn.lines.map(\.text))")
        #expect(row.text.hasSuffix("mp4"), "\(row.text)")
    }

    @Test func withNoFilesThePageAsksForOne() async throws {
        let (model, _) = page([])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 492)
        defer { drawn.close() }
        try await drawn.read()
        for words in ["Drop a video or audio file here", "Choose a file"] { #expect(drawn.shows(words), "\(words)") }
        #expect(!drawn.shows("Add files"))
        // While one is over the page it says what letting go does, also when there are files.
        model.library.files = [Self.file()]
        model.isTargeted = true
        for _ in 0..<50 where !drawn.shows("Drop it to transcribe") {
            try await Task.sleep(for: .milliseconds(100))
            try await drawn.read()
        }
        #expect(drawn.shows("Drop it to transcribe"), "\(drawn.lines.map(\.text))")
    }

    @Test func eachFailureHasItsOwnHelp() {
        let failures = [
            "The file is no longer there.", "This file can't be opened.", "There is no sound in this file.",
            "Couldn't transcribe this file.",
        ]
        let help = failures.compactMap(FilesPage.help)
        #expect(help.count == 4 && Set(help).count == 4)
        // Only a missing file asks to be put back.
        #expect(help.filter { $0.contains("Put it back") } == [help[0]])
    }

    /// A second try that failed leaves the first one's words, with what went wrong above them.
    @Test func aFailedSecondTryKeepsTheOldText() async throws {
        let (model, calls) = page([Self.file("talk.mp4", .failed("Couldn't transcribe this file."), text: "Made-up older words")])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 492)
        defer { drawn.close() }
        try await drawn.read()
        for words in ["Made-up older words", "Couldn't transcribe", "Try again", "Copy", "Save"] {
            #expect(drawn.shows(words), "\(words)")
        }
        try drawn.click("Try again")
        await eventually { !calls.retried.isEmpty }
        #expect(calls.retried.count == 1)
    }

    @Test func theChosenItemStaysChosen() {
        let (one, two) = (Self.file("one.mp3"), Self.file("two.mp3", .working(0.2)))
        let (model, _) = page([one, two])
        model.select(two.id)
        model.library.files[1].state = .done
        model.library.files.insert(Self.file("new.mp3"), at: 0)
        model.library.files[2].name = "Made-up name"
        #expect(model.shown?.id == two.id)
    }

    @Test func aDeletedItemChoosesItsNeighbour() {
        let files = ["a.mp3", "b.mp3", "c.mp3"].map { Self.file($0) }
        let (model, _) = page(files)
        model.select(files[1].id)
        model.press(.delete, on: files[1])
        model.delete()
        model.library.files.remove(at: 1)
        #expect(model.shown?.id == files[2].id)
        // The last one: the one above.
        model.press(.delete, on: files[2])
        model.delete()
        model.library.files.removeLast()
        #expect(model.shown?.id == files[0].id)
    }

    @Test func saveSuggestsTheSameNameAsTxt() {
        #expect(FilesModel.suggestedName(URL(filePath: "/Made Up/talk.mp4")) == "talk.txt")
        #expect(FilesModel.suggestedName(URL(filePath: "/Made Up/notes v1.2.m4a")) == "notes v1.2.txt")
        #expect(FilesModel.suggestedName(URL(filePath: "/Made Up/noextension")) == "noextension.txt")
    }

    @Test func savingWritesTheText() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-save-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (model, _) = page([])
        let target = folder.appending(path: "talk.txt")
        model.save("Made-up café text", to: target)
        #expect(try String(contentsOf: target, encoding: .utf8) == "Made-up café text")
        #expect(model.message == nil)
        model.save("x", to: folder.appending(path: "missing/talk.txt"))
        #expect(model.message == FilesModel.notSaved)
    }

    /// The same text view as on Home: plain copies, and Delete on a right click.
    @Test func anOpenFileTextIsSelectableAsPlainText() async throws {
        let done = Self.file("a.mp3", text: "Made-up words")
        let (model, calls) = page([done])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 700, height: 420)
        defer { drawn.close() }
        try await drawn.read()
        let text = try #require(drawn.find(MenuTextView.self).first)
        #expect(text.string == "Made-up words")
        #expect(!text.isRichText)
        text.onDelete()
        #expect(model.deleting == done.id)
        #expect(calls.deleted.isEmpty)
    }

    /// A long text with paragraphs, at several window widths: the view is tall enough for its last line.
    @Test(arguments: [632, 700, 792, 908, 1_150] as [CGFloat])
    func theWholeOfALongTextShows(width: CGFloat) async throws {
        let sentences = (0..<200).map { n in
            "Made-up sentence number \(n) that goes on for some fifteen words so it looks like real speech."
                + (n % 3 == 2 ? "\n\n" : " ")
        }
        let done = Self.file("a.mp3", text: sentences.joined() + "THE END")
        let (model, _) = page([done])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: width, height: 690)
        defer { drawn.close() }
        try await drawn.read()
        let view = try #require(drawn.find(MenuTextView.self).first)
        #expect(view.frame.height >= Self.heightNeeded(view) - 1, "\(view.frame.height) at \(view.frame.width)")
        // The text takes the card, beside the list. With a mouse, macOS keeps a scroll bar's room free as well.
        let style = NSScroller.preferredScrollerStyle
        let bar = style == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: style) : 0
        #expect(view.frame.width > width - 244 - 120 - bar, "\(view.frame.width) of \(width)")
    }

    /// Where the view itself puts the end of its last line.
    static func heightNeeded(_ view: NSTextView) -> CGFloat {
        if let layout = view.textLayoutManager {
            layout.ensureLayout(for: layout.documentRange)
            var end: CGFloat = 0
            layout.enumerateTextLayoutFragments(from: layout.documentRange.endLocation, options: [.reverse, .ensuresLayout]) {
                end = $0.layoutFragmentFrame.maxY
                return false
            }
            return end
        }
        guard let layout = view.layoutManager, let container = view.textContainer else { return .infinity }
        layout.ensureLayout(for: container)
        return layout.usedRect(for: container).maxY
    }

    @Test func droppingSeveralAddsAll() {
        let (model, calls) = page([])
        let urls = [URL(filePath: "/Made Up/a.mp3"), URL(filePath: "/Made Up/b.mp4"), URL(filePath: "/Made Up/c.wav")]
        #expect(model.add(urls))
        #expect(calls.added == [urls])
        #expect(model.message == nil)
    }

    @Test func aFolderIsRefused() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-drop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (model, calls) = page([])
        #expect(!model.add([folder]))
        #expect(calls.added.isEmpty)
        #expect(model.message == "Choose a video or audio file.")
        // The files dropped with it are still added.
        let file = URL(filePath: "/Made Up/a.mp3")
        #expect(model.add([folder, file]))
        #expect(calls.added == [[file]])
        #expect(model.message == "Choose a video or audio file.")
        // The next good drop clears the message. A web address is not a file.
        #expect(model.add([file]))
        #expect(model.message == nil)
        #expect(!model.add([URL(string: "https://example.com/a.mp3")!]))
    }

    /// The gallery's buttons act on a made-up queue, so they can be tried by hand.
    @Test func theGalleryQueueAddsCancelsRetriesAndDeletes() async {
        let queue = MadeUpQueue()
        let model = FilesModel(library: queue.library, actions: queue.actions)
        let before = queue.library.files.count
        model.add([URL(filePath: "/Made Up/new.mp3")])
        #expect(queue.library.files.count == before + 1)
        let added = queue.library.files[0]
        model.press(.cancel, on: added)
        #expect(queue.library.files.count == before)
        let failed = queue.library.files.last!
        model.press(.retry, on: failed)
        await eventually { queue.library.files.last?.state != failed.state }
        #expect(queue.library.files.last?.state != failed.state)
        model.press(.delete, on: failed)
        #expect(queue.library.files.count == before - 1)
    }

    /// The drag AppKit would hand the window: a real pasteboard, at the middle of the page.
    @MainActor private final class Drag: NSObject, @MainActor NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        let draggingDestinationWindow: NSWindow?
        let draggingLocation: NSPoint
        let draggingSourceOperationMask: NSDragOperation = .copy
        var draggedImageLocation: NSPoint { draggingLocation }
        let draggedImage: NSImage? = nil
        let draggingSource: Any? = nil
        let draggingSequenceNumber = 1
        var draggingFormation: NSDraggingFormation = .default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        let springLoadingHighlight: NSSpringLoadingHighlight = .none

        init(_ urls: [URL], in window: NSWindow) {
            draggingDestinationWindow = window
            draggingLocation = NSPoint(x: window.frame.width * 0.6, y: window.frame.height * 0.4)
            super.init()
            draggingPasteboard.writeObjects(urls as [NSURL])
        }

        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(
            options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
            searchOptions: [NSPasteboard.ReadingOptionKey: Any],
            using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
        ) {}
        func resetSpringLoading() {}
    }

    /// A row dragged from the list and let go on the page carries no file, and adds none.
    @Test func aDraggedRowDroppedOnFilesAddsNothing() async throws {
        let calls = Calls()
        let library = Library()
        library.files = [Self.file("made-up.mp3")]
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: FileManager.default.temporaryDirectory),
            settings: SettingsStore(defaults: MemoryDefaults()), microphones: { [] }, pages: Set(Page.allCases),
            library: library, files: FileActions(add: { calls.added.append($0) }))
        defer { main.window.close() }
        main.place.page = .files
        main.window.setFrameOrigin(NSPoint(x: -6_000, y: 200))
        main.window.orderFrontRegardless()
        func targets(_ view: NSView) -> [NSView] {
            (view.registeredDraggedTypes.isEmpty ? [] : [view]) + view.subviews.flatMap(targets)
        }
        let content = try #require(main.window.contentView)
        await eventually { !targets(content).isEmpty }
        let target = try #require(targets(content).first, "nothing takes a drop")
        let drag = Drag([], in: main.window)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let mark = try JSONEncoder().encode(DraggedItem(id: library.files[0].id))
        drag.draggingPasteboard.declareTypes([.init(DraggedItem.type.identifier)], owner: nil)
        drag.draggingPasteboard.setData(mark, forType: .init(DraggedItem.type.identifier))
        if target.draggingEntered(drag) != [] {
            _ = target.draggingUpdated(drag)
            if target.prepareForDragOperation(drag) { _ = target.performDragOperation(drag) }
        }
        #expect(!main.files.isTargeted, "the page doesn't ask for it")
        try await Task.sleep(for: .milliseconds(500))
        #expect(calls.added.isEmpty)
        #expect(main.files.library.files.count == 1)
    }

    @Test func aDropAnywhereOnFilesWorks() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-drag-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "made-up.mp3")
        try Data("made up".utf8).write(to: file)
        let calls = Calls()
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: folder),
            settings: SettingsStore(defaults: MemoryDefaults()), microphones: { [] }, pages: Set(Page.allCases),
            library: Library(), files: FileActions(add: { calls.added.append($0) }))
        defer { main.window.close() }
        main.place.page = .files
        // Off the screen: nothing shows and nothing takes the keyboard.
        main.window.setFrameOrigin(NSPoint(x: -6_000, y: 200))
        main.window.orderFrontRegardless()
        func targets(_ view: NSView) -> [NSView] {
            (view.registeredDraggedTypes.isEmpty ? [] : [view]) + view.subviews.flatMap(targets)
        }
        let content = try #require(main.window.contentView)
        await eventually { !targets(content).isEmpty }
        let target = try #require(targets(content).first, "nothing takes a drop")
        let drag = Drag([file], in: main.window)
        defer { drag.draggingPasteboard.releaseGlobally() }
        #expect(target.draggingEntered(drag) != [])
        #expect(target.draggingUpdated(drag) != [])
        #expect(target.prepareForDragOperation(drag))
        #expect(target.performDragOperation(drag))
        await eventually { !calls.added.isEmpty }
        #expect(calls.added.map { $0.map(\.lastPathComponent) } == [["made-up.mp3"]])
    }

    /// The page in a window that has the keyboard, so its button puts the panel on that window, far off the screen.
    private func keyPage(_ model: FilesModel) async throws -> Drawn {
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 790, height: 640,
            takesKey: true)
        drawn.window.makeKey()
        // Without this the panel would open in the middle of the screen.
        try #require(NSApp.keyWindow === drawn.window)
        try await drawn.read()
        return drawn
    }

    @Test(.enabled(if: panelChecks), .keyWindow) func theChooseBoxBringsUpTheOpenWindow() async throws {
        let (model, calls) = page([])
        let drawn = try await keyPage(model)
        defer { drawn.close() }
        try drawn.click("Choose a file")
        let panel = try #require(drawn.window.attachedSheet as? NSOpenPanel)
        #expect(panel.allowsMultipleSelection)
        #expect(!panel.canChooseDirectories)
        #expect(panel.allowedContentTypes == [.audiovisualContent])
        await cancel(panel, on: drawn.window)
        #expect(calls.added.isEmpty)
    }

    /// Cancelled, never saved: the window starts in the user's Documents and a test can't move it.
    @Test(.enabled(if: panelChecks), .keyWindow) func saveToFileBringsUpTheSaveWindow() async throws {
        let (model, _) = page([Self.file("talk.mp4", text: "Made-up result")])
        let drawn = try await keyPage(model)
        defer { drawn.close() }
        try drawn.click("Save")
        await eventually { drawn.window.attachedSheet != nil }
        let panel = try #require(drawn.window.attachedSheet as? NSSavePanel)
        #expect(panel.nameFieldStringValue == "talk.txt")
        #expect(panel.allowedContentTypes == [.plainText])
        await cancel(panel, on: drawn.window)
        #expect(model.message == nil)
    }

    // MARK: Renaming

    /// The page with one file, in a window that can be typed in, far off the screen.
    private func renaming(_ file: FileText) async throws -> (FilesModel, Calls, Drawn) {
        let (model, calls) = page([file])
        let drawn = try await keyPage(model)
        return (model, calls, drawn)
    }

    /// A real double click on those words, and the name field it brings up.
    private func doubleClick(_ words: String, on drawn: Drawn) async throws -> NSTextView {
        // The row's name, on the left: the card shows the same one as its title.
        let line = try #require(
            drawn.lines.filter { $0.text.localizedCaseInsensitiveContains(words) }.min { $0.at.x < $1.at.x }, "\(words)")
        try drawn.click(at: line.at, count: 1)
        try drawn.click(at: line.at, count: 2)
        await eventually { drawn.window.firstResponder is NSTextView }
        return try #require(drawn.window.firstResponder as? NSTextView, "no name field")
    }

    private func type(_ words: String, in field: NSTextView) {
        field.selectAll(nil)
        field.insertText(words, replacementRange: field.selectedRange())
    }

    private func press(_ key: UInt16, _ characters: String, on drawn: Drawn) throws {
        drawn.window.sendEvent(
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: drawn.window.windowNumber, context: nil, characters: characters,
                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key)))
    }

    @Test(.keyWindow, arguments: [WorkState.waiting, .working(0.3), .done, .failed("This file can't be opened.")])
    func aFileCanBeRenamed(state: WorkState) async throws {
        let file = Self.file("talk.mp4", state, text: "Made-up result")
        let (model, calls, drawn) = try await renaming(file)
        defer { drawn.close() }
        let field = try await doubleClick("talk.mp4", on: drawn)
        #expect(field.string == "talk.mp4")
        type("Made-up interview", in: field)
        // A step of progress meanwhile leaves what is typed.
        if case .working = state { model.library.files[0].state = .working(0.7) }
        try await drawn.read()
        #expect(drawn.shows("Made-up interview"))
        try press(36, "\r", on: drawn)
        await eventually { !calls.renamed.isEmpty }
        #expect(calls.names == ["Made-up interview"])
        #expect(calls.renamed.first?.0 == file.id)
        #expect(model.renaming == nil)
        #expect(model.shown?.id == file.id)
    }

    @Test(.keyWindow) func escLeavesTheNameAsItWas() async throws {
        let (model, calls, drawn) = try await renaming(Self.file("talk.mp4"))
        defer { drawn.close() }
        let field = try await doubleClick("talk.mp4", on: drawn)
        type("Made-up interview", in: field)
        try press(53, "\u{1b}", on: drawn)
        await eventually { model.renaming == nil }
        #expect(model.renaming == nil)
        #expect(calls.renamed.isEmpty)
        try await drawn.read()
        #expect(drawn.shows("talk.mp4"))
        #expect(!drawn.shows("Made-up interview"))
    }

    @Test(.keyWindow) func aSingleClickOnARowChoosesIt() async throws {
        let (model, calls) = page([Self.file("talk.mp4"), Self.file("other.mp3")])
        let drawn = try await keyPage(model)
        defer { drawn.close() }
        try drawn.click("other.mp3")
        await eventually { model.shown?.url.lastPathComponent == "other.mp3" }
        #expect(model.shown?.url.lastPathComponent == "other.mp3")
        #expect(model.renaming == nil)
        #expect(calls.renamed.isEmpty)
    }

    /// The buttons VoiceOver is given, by the name it reads out. SwiftUI's own elements answer the calls without
    /// declaring the protocol, so they are asked by name.
    private func spokenButtons(_ element: NSObject, depth: Int = 0) -> [(name: String, press: () -> Void)] {
        func ask(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
        let below = children.flatMap { spokenButtons($0, depth: depth + 1) }
        guard ask("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue else { return below }
        let name = ask("accessibilityLabel") as? String ?? ask("accessibilityTitle") as? String ?? ""
        return [(name, { _ = element.perform(NSSelectorFromString("accessibilityPerformPress")) })] + below
    }

    /// A row is a button, for VoiceOver and the keyboard.
    @Test func voiceOverCanChooseARow() async throws {
        let (model, _) = page([Self.file("talk.mp4"), Self.file("other.mp3")])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 820, height: 640)
        defer { drawn.close() }
        // What VoiceOver turns on, which makes SwiftUI describe itself.
        VoiceOver.on()
        defer { VoiceOver.off() }
        try await drawn.read()
        let content = try #require(drawn.window.contentView)
        let buttons = spokenButtons(content)
        let row = try #require(
            buttons.first { $0.name.hasPrefix("other.mp3") }, "no button by that name: \(buttons.map(\.name))")
        row.press()
        await eventually { model.shown?.url.lastPathComponent == "other.mp3" }
        #expect(model.shown?.url.lastPathComponent == "other.mp3")
    }

    @Test func aRightClickOffersRename() async throws {
        let (model, _) = page([Self.file("talk.mp4")])
        let drawn = Drawn(
            FilesPage(model: model, settings: SettingsStore(defaults: MemoryDefaults())), width: 790, height: 640)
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
        let item = try #require(menu.items.firstIndex { $0.title == "Rename" })
        menu.performActionForItem(at: item)
        await eventually { model.renaming != nil }
        #expect(model.renaming == model.library.files[0].id)
        #expect(model.newName == "talk.mp4")
    }

    @Test func anEmptyNameGivesTheFilesOwnNameBack() {
        var file = Self.file("talk.mp4")
        file.name = "Made-up interview"
        let (model, calls) = page([file])
        // Emptied, spaces only, or typed back to what the file is called.
        for typed in ["", "   ", "talk.mp4"] {
            model.startRenaming(file)
            #expect(model.newName == "Made-up interview")
            model.newName = typed
            model.keepName()
        }
        #expect(calls.names == ["", "", ""])
        model.startRenaming(file)
        model.newName = "  Another name  "
        model.keepName()
        #expect(calls.names.last == "Another name")
    }

    @Test func saveSuggestsTheNewName() {
        var file = Self.file("talk.mp4")
        #expect(FilesModel.suggestedName(file) == "talk.txt")
        file.name = "Made-up interview"
        #expect(FilesModel.suggestedName(file) == "Made-up interview.txt")
        file.name = "Call 3/4: notes"
        #expect(FilesModel.suggestedName(file) == "Call 3-4. notes.txt")
    }

    /// Through the page's model and the database, with a real file beside it.
    @Test func theFileOnTheDiskKeepsItsName() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-rename-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "talk.mp3")
        try Data("made-up sound".utf8).write(to: url)
        let store = try Store(url: folder.appending(path: "data.sqlite"), calendar: { .current })
        let file = FileText(id: UUID(), url: url, addedAt: Date(), state: .done, text: "Made-up result")
        let library = Library()
        library.files = [file]
        let model = FilesModel(
            library: library,
            actions: FileActions(rename: { id, name in
                var renamed = file
                renamed.name = name
                try? store.save(renamed)
            }))
        func checksum() throws -> String {
            SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
        }
        let before = try checksum()
        model.startRenaming(file)
        model.newName = "Made-up interview"
        model.keepName()
        print("checksum of talk.mp3 before \(before) after \(try checksum())")
        #expect(try checksum() == before)
        #expect(try store.files().first?.title == "Made-up interview")
        #expect(try store.files().first?.url.lastPathComponent == "talk.mp3")
        #expect(try Data(contentsOf: url) == Data("made-up sound".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix("mp3") } == ["talk.mp3"])
    }

    /// The window shows the page, and the panel's button opens it.
    @Test(.keyWindow) func theFilesPageOpensInTheWindow() throws {
        let main = MainWindow(
            model: AppModel(), store: nil, models: .init(root: FileManager.default.temporaryDirectory),
            settings: SettingsStore(defaults: MemoryDefaults()), microphones: { [] }, pages: Set(Page.allCases),
            library: Library(), files: FileActions())
        defer { main.window.close() }
        main.show(.files)
        #expect(main.page == .files)
        #expect(main.window.title == "Files")
    }
}
