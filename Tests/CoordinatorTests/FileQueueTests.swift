import Contracts
import Foundation
import Testing
import os

@testable import Coordinator

/// Each file waits until the test answers for it.
private actor FakeTranscriber: LongTranscribing {
    private(set) var asked: [String] = []
    private var waiting: [String: CheckedContinuation<LongText, any Error>] = [:]
    private var reports: [String: @Sendable (Double) -> Void] = [:]
    private(set) var stopped: [String] = []

    func transcribe(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LongText {
        let name = url.lastPathComponent
        asked.append(name)
        reports[name] = progress
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting[name] = $0 }
        } onCancel: {
            Task { await self.stop(name) }
        }
    }

    private func stop(_ name: String) {
        stopped.append(name)
        waiting.removeValue(forKey: name)?.resume(throwing: CancellationError())
    }

    func report(_ name: String, _ done: Double) { reports[name]?(done) }

    func answer(_ name: String, _ words: String) {
        let timed = words.split(separator: " ").map { TimedWord(text: String($0), start: 0, end: 1) }
        waiting.removeValue(forKey: name)?.resume(returning: LongText(words: timed, seconds: 1, peaks: [], hasGap: false))
    }

    func fail(_ name: String, _ error: any Error) { waiting.removeValue(forKey: name)?.resume(throwing: error) }
}

private final class FakeLibraryStore: LibraryStore {
    private let saved = OSAllocatedUnfairLock(initialState: [FileText]())
    /// Every save, in order.
    let log = OSAllocatedUnfairLock(initialState: [FileText]())
    var all: [FileText] { saved.withLock { $0 } }
    func files() throws -> [FileText] { all.sorted { $0.addedAt > $1.addedAt } }
    func fileIDs() throws -> Set<UUID> { Set(all.map(\.id)) }
    func save(_ f: FileText) throws {
        log.withLock { $0.append(f) }
        saved.withLock { all in
            if let i = all.firstIndex(where: { $0.id == f.id }) { all[i] = f } else { all.append(f) }
        }
    }
    func deleteFile(_ id: UUID) throws { saved.withLock { $0.removeAll { $0.id == id } } }
    func meetings() throws -> [Meeting] { [] }
    func save(_ m: Meeting) throws {}
    func deleteMeeting(_ id: UUID) throws {}
}

@MainActor @Suite struct FileQueueTests {
    @MainActor private final class World {
        let library = Library()
        let store = FakeLibraryStore()
        let transcriber = FakeTranscriber()
        /// Each time the queue asked for the Mac to be kept awake, or let it go.
        private(set) var awake: [Bool] = []
        private(set) lazy var queue = FileQueue(
            library: library, store: store, transcriber: transcriber,
            text: { $0.map(\.text).joined(separator: " ") },
            paragraphs: { words in words.map { Paragraph(start: $0.start, speaker: nil, text: $0.text) } },
            // Weakly: the queue's work can end just after its test has.
            keepAwake: { [weak self] in self?.awake.append($0) })

        init(hasModel: Bool = true) { queue.hasModel = hasModel }

        func add(_ names: String...) { queue.add(names.map { URL(filePath: "/made-up/\($0)") }) }
        func row(_ name: String) -> FileText? { library.files.first { $0.url.lastPathComponent == name } }
        func state(_ name: String) -> WorkState? { row(name)?.state }
        func id(_ name: String) -> UUID { row(name)?.id ?? UUID() }

        func until(_ what: String, _ location: SourceLocation = #_sourceLocation, _ done: () async -> Bool) async {
            for _ in 0..<2000 {
                if await done() { return }
                try? await Task.sleep(for: .milliseconds(2))
            }
            Issue.record("never happened: \(what)", sourceLocation: location)
        }
        func asked(_ names: String...) async {
            await until("asked for \(names)") { await transcriber.asked == names }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(60)) }
    }

    /// Otherwise macOS slows a menu bar app with no window in front, or sleeps in the middle of a long file.
    @Test func theMacStaysAwakeOnlyWhileThereIsWork() async {
        let w = World(hasModel: false)
        w.add("a.mp4", "b.mp3")
        await w.settle()
        #expect(w.awake.isEmpty)
        w.queue.hasModel = true
        await w.asked("a.mp4")
        await w.transcriber.answer("a.mp4", "one")
        await w.asked("a.mp4", "b.mp3")
        #expect(w.awake == [true])
        await w.transcriber.answer("b.mp3", "two")
        await w.until("let go") { w.awake == [true, false] }
    }

    @Test func aFileCanBeRenamedAlsoWhileItIsTranscribed() async {
        let w = World()
        w.add("a.mp4", "b.mp3")
        await w.asked("a.mp4")
        w.queue.rename(w.id("a.mp4"), to: "  Monday  ")
        w.queue.rename(w.id("b.mp3"), to: "Tuesday")
        func saved(_ name: String) -> String? { w.store.all.first { $0.url.lastPathComponent == name }?.name }
        #expect(saved("a.mp4") == "Monday" && saved("b.mp3") == "Tuesday")
        // Neither progress nor the finished text takes the name away.
        await w.transcriber.report("a.mp4", 0.5)
        await w.settle()
        await w.transcriber.answer("a.mp4", "one")
        await w.asked("a.mp4", "b.mp3")
        #expect(w.row("a.mp4")?.title == "Monday" && saved("a.mp4") == "Monday")
        #expect(w.row("a.mp4")?.url.lastPathComponent == "a.mp4")
        // An empty name gives the file's own back.
        w.queue.rename(w.id("a.mp4"), to: "   ")
        #expect(w.row("a.mp4")?.name == nil && saved("a.mp4") == nil)
        #expect(w.row("a.mp4")?.title == "a.mp4")
    }

    /// Its size and date tell later whether it is still the same file.
    @Test func anAddedFileKeepsItsSizeAndDateAndTheCopiesAreTold() async throws {
        let url = URL.temporaryDirectory.appending(path: "uxie-queue-\(UUID().uuidString).mp4")
        try Data("made-up".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let w = World(hasModel: false)
        var added: [FileText] = [], deleted: [UUID] = []
        w.queue.onAdded = { added.append($0) }
        w.queue.onDeleted = { deleted.append($0) }
        w.queue.add([url])
        let file = try #require(w.library.files.first)
        #expect(file.original?.size == 7 && file.original == KeptVideos.facts(of: url))
        #expect(w.store.all.first?.original == file.original)
        #expect(added == [file])
        w.queue.cancel(file.id)
        #expect(deleted == [file.id])
    }

    @Test func aCopyThatFailsLeavesTheTranscriptAlone() async throws {
        let root = URL.temporaryDirectory.appending(path: "uxie-queue-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "a.mp4")
        try Data("made-up".utf8).write(to: url)
        let w = World()
        var copy = VideoCopy(clones: false, piece: 4)
        copy.between = { throw POSIXError(.EIO) }
        let videos = KeptVideos(
            folder: root.appending(path: "Videos"), library: w.library, ids: { [] }, isOn: { true }, setOn: { _ in },
            freeSpace: { .max }, copy: copy)
        w.queue.onAdded = videos.added
        w.queue.add([url])
        let id = w.id("a.mp4")
        await w.asked("a.mp4")
        await w.until("the copy failed") { w.library.videos[id]?.state == .failed }
        await w.transcriber.answer("a.mp4", "one")
        await w.until("done") { w.state("a.mp4") == .done }
        #expect(w.row("a.mp4")?.text == "one")
    }

    @Test func aFileThatIsGoneIsTranscribedFromItsKeptCopy() async {
        let w = World(hasModel: false)
        w.add("a.mp4")
        w.library.videos[w.id("a.mp4")] = KeptVideo(
            state: .kept, bytes: 1, copy: URL(filePath: "/made-up/copy/a-kept.mp4"), originalGone: true)
        w.queue.hasModel = true
        await w.asked("a-kept.mp4")
        await w.transcriber.answer("a-kept.mp4", "one")
        await w.until("done") { w.state("a.mp4") == .done }
        // The text is still the added file's.
        #expect(w.row("a.mp4")?.url.path() == "/made-up/a.mp4")
    }

    @Test func oneAtATimeInOrder() async {
        let w = World()
        w.add("a.mp4", "b.mp3")
        w.add("c.wav")
        await w.asked("a.mp4")
        await w.settle()
        #expect(await w.transcriber.asked == ["a.mp4"])
        // Newest first on screen.
        #expect(w.library.files.map(\.url.lastPathComponent) == ["c.wav", "b.mp3", "a.mp4"])
        #expect(w.state("a.mp4") == .working(0))
        #expect(w.state("b.mp3") == .waiting)

        await w.transcriber.answer("a.mp4", "one two")
        await w.asked("a.mp4", "b.mp3")
        #expect(w.state("a.mp4") == .done)
        #expect(w.row("a.mp4")?.text == "one two")
        #expect(w.store.all.first { $0.url.lastPathComponent == "a.mp4" } == w.row("a.mp4"))
        await w.transcriber.answer("b.mp3", "three")
        await w.asked("a.mp4", "b.mp3", "c.wav")
    }

    @Test func progressIsShownAndOnlyGoesUp() async {
        let w = World()
        w.add("a.mp4")
        await w.asked("a.mp4")
        await w.transcriber.report("a.mp4", 0.5)
        await w.until("half") { w.state("a.mp4") == .working(0.5) }
        await w.transcriber.report("a.mp4", 0.2)
        await w.settle()
        #expect(w.state("a.mp4") == .working(0.5))
        await w.transcriber.answer("a.mp4", "done")
        await w.until("done") { w.state("a.mp4") == .done }
        await w.transcriber.report("a.mp4", 0.9)
        await w.settle()
        #expect(w.state("a.mp4") == .done)
    }

    /// What is saved says it was working, so a start after a crash can tell.
    @Test func theRunningFileIsSavedAsWorking() async {
        let w = World()
        w.add("a.mp4")
        await w.asked("a.mp4")
        #expect(w.store.all.map(\.state) == [.working(0)])
    }

    @Test func cancelMovesToTheNext() async {
        let w = World()
        w.add("a.mp4", "b.mp4", "c.mp4")
        await w.asked("a.mp4")
        w.queue.cancel(w.id("b.mp4"))
        w.queue.cancel(w.id("a.mp4"))
        await w.asked("a.mp4", "c.mp4")
        #expect(await w.transcriber.stopped == ["a.mp4"])
        #expect(w.library.files.map(\.url.lastPathComponent) == ["c.mp4"])
        #expect(w.store.all.map(\.url.lastPathComponent) == ["c.mp4"])
    }

    /// Also with speakers off, and in one save with the text: a text is never stored without its times.
    @Test func aTranscribedFileKeepsItsTimes() async {
        let w = World()
        w.add("a.mp4")
        await w.asked("a.mp4")
        await w.transcriber.answer("a.mp4", "one two")
        await w.until("done") { w.state("a.mp4") == .done }
        #expect(w.row("a.mp4")?.paragraphs.map(\.text) == ["one", "two"])
        let withText = w.store.log.withLock { $0.filter { !$0.text.isEmpty } }
        #expect(!withText.isEmpty && withText.allSatisfy { $0.paragraphs.map(\.text) == ["one", "two"] })
    }

    /// A click on Cancel can land just after the file has finished.
    @Test func cancelTakesNoFinishedText() async {
        let w = World()
        w.add("a.mp4")
        await w.asked("a.mp4")
        await w.transcriber.answer("a.mp4", "one two")
        await w.until("done") { w.state("a.mp4") == .done }
        w.queue.cancel(w.id("a.mp4"))
        #expect(w.row("a.mp4")?.text == "one two")
        #expect(w.store.all.map(\.text) == ["one two"])
    }

    @Test(arguments: [
        (MediaError.missing, "The file is no longer there."),
        (.cannotOpen, "This file can't be opened."),
        (.noSound, "There is no sound in this file."),
    ])
    func aFileThatCantBeReadSaysWhy(error: MediaError, message: String) async {
        let w = World()
        w.add("a.mp4", "b.mp4")
        await w.asked("a.mp4")
        await w.transcriber.fail("a.mp4", error)
        await w.asked("a.mp4", "b.mp4")
        #expect(w.state("a.mp4") == .failed(message))
        #expect(w.store.all.first { $0.url.lastPathComponent == "a.mp4" }?.state == .failed(message))
    }

    @Test func aFileMovedWhileWaitingSaysSo() async {
        let w = World()
        w.add("a.mp4", "moved.mp4")
        await w.asked("a.mp4")
        await w.transcriber.answer("a.mp4", "first")
        await w.asked("a.mp4", "moved.mp4")
        await w.transcriber.fail("moved.mp4", MediaError.missing)
        await w.until("said so") { w.state("moved.mp4") == .failed("The file is no longer there.") }
    }

    @Test func anyOtherFailureIsSaidPlainly() async {
        struct Broken: Error {}
        let w = World()
        w.add("a.mp4")
        await w.asked("a.mp4")
        await w.transcriber.fail("a.mp4", Broken())
        await w.until("said so") { w.state("a.mp4") == .failed("Couldn't transcribe this file.") }
    }

    @Test func afterAQuitItOffersTryAgain() async throws {
        let w = World()
        let url = URL(filePath: "/made-up/crasher.mp4")
        try w.store.save(FileText(id: UUID(), url: url, addedAt: Date(), state: .working(0.4), text: ""))
        w.queue.start()
        #expect(w.state("crasher.mp4") == .failed("Stopped when the app quit."))
        #expect(w.store.all.first?.state == .failed("Stopped when the app quit."))
        await w.settle()
        #expect(await w.transcriber.asked.isEmpty)
        w.queue.retry(w.id("crasher.mp4"))
        await w.asked("crasher.mp4")
    }

    @Test func waitingFilesGoOnAfterAStart() async throws {
        let w = World()
        for (n, name) in ["older.mp4", "newer.mp4"].enumerated() {
            try w.store.save(
                FileText(
                    id: UUID(), url: URL(filePath: "/made-up/\(name)"), addedAt: Date(timeIntervalSince1970: Double(n)),
                    state: .waiting, text: ""))
        }
        w.queue.start()
        await w.asked("older.mp4")
        await w.transcriber.answer("older.mp4", "one")
        await w.asked("older.mp4", "newer.mp4")
    }

    @Test func itWaitsForAModel() async {
        let w = World(hasModel: false)
        #expect(!w.library.waitsForModel)
        w.add("a.mp4")
        await w.settle()
        #expect(w.library.waitsForModel)
        #expect(w.state("a.mp4") == .waiting)
        #expect(await w.transcriber.asked.isEmpty)
        w.queue.hasModel = true
        #expect(!w.library.waitsForModel)
        await w.asked("a.mp4")
    }

    @Test func tryAgainOnAMissingFileSaysSo() async {
        let w = World()
        w.add("gone.mp4")
        await w.asked("gone.mp4")
        await w.transcriber.fail("gone.mp4", MediaError.missing)
        await w.until("failed") { w.state("gone.mp4") == .failed("The file is no longer there.") }
        w.queue.retry(w.id("gone.mp4"))
        await w.asked("gone.mp4", "gone.mp4")
        await w.transcriber.fail("gone.mp4", MediaError.missing)
        await w.until("failed again") { w.state("gone.mp4") == .failed("The file is no longer there.") }
    }

    @Test func tryAgainOnlyForAFileThatFailed() async {
        let w = World()
        w.add("a.mp4")
        await w.asked("a.mp4")
        await w.transcriber.answer("a.mp4", "kept")
        await w.until("done") { w.state("a.mp4") == .done }
        w.queue.retry(w.id("a.mp4"))
        await w.settle()
        #expect(w.row("a.mp4")?.text == "kept")
        #expect(await w.transcriber.asked == ["a.mp4"])
    }

    @Test func deleteNeverTouchesTheFile() async throws {
        let source = URL.temporaryDirectory.appending(path: "uxie-queue-\(UUID().uuidString).wav")
        try Data("not really sound".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let w = World()
        w.queue.add([source])
        await w.asked(source.lastPathComponent)
        await w.transcriber.answer(source.lastPathComponent, "words")
        await w.until("done") { w.library.files.first?.state == .done }
        w.queue.delete(try #require(w.library.files.first).id)
        #expect(w.library.files.isEmpty)
        #expect(w.store.all.isEmpty)
        #expect(try Data(contentsOf: source) == Data("not really sound".utf8))
    }

    @Test func aMeetingGoesFirst() async {
        @MainActor final class Order { var lines: [String] = [] }
        let w = World()
        let order = Order()
        w.add("a.mp4", "b.mp4")
        await w.asked("a.mp4")
        w.queue.goFirst { order.lines.append("meeting, after \(await w.transcriber.asked)") }
        await w.settle()
        // It never stops the file that is running.
        #expect(order.lines.isEmpty)
        await w.transcriber.answer("a.mp4", "one")
        await w.asked("a.mp4", "b.mp4")
        #expect(order.lines == [#"meeting, after ["a.mp4"]"#])
    }

    @Test func aMeetingWaitsForAModelToo() async {
        @MainActor final class Order { var ran = false }
        let w = World(hasModel: false)
        let order = Order()
        w.queue.goFirst { order.ran = true }
        await w.settle()
        #expect(!order.ran)
        #expect(w.library.waitsForModel)
        w.queue.hasModel = true
        await w.until("ran") { order.ran }
    }

    // MARK: Transcribe again

    /// A transcribed file with a kept copy.
    private func transcribedAndKept(_ w: World, _ name: String = "a.mp4") async -> UUID {
        w.add(name)
        await w.until("asked") { await w.transcriber.asked.contains(name) }
        await w.transcriber.answer(name, "old words")
        await w.until("done") { w.state(name) == .done }
        let id = w.id(name)
        w.library.videos[id] = KeptVideo(
            state: .kept, bytes: 5, copy: URL(filePath: "/made-up/kept/kept-\(name)"), originalGone: false)
        return id
    }

    @Test func transcribingAgainReadsTheKeptCopyAndKeepsTheOldTextUntilTheNewIsWhole() async {
        let w = World()
        let id = await transcribedAndKept(w)
        let videos = w.library.videos
        w.queue.transcribeAgain(id)
        #expect(w.library.transcribingAgain == [id])
        await w.asked("a.mp4", "kept-a.mp4")
        #expect(w.state("a.mp4") == .working(0) && w.row("a.mp4")?.text == "old words")
        // What is saved meanwhile is the file as it was, also when something else about it is changed.
        #expect(w.store.all.first?.state == .done)
        w.queue.rename(id, to: "Call")
        #expect(w.store.all.first?.state == .done && w.store.all.first?.text == "old words")
        await w.transcriber.answer("kept-a.mp4", "new words")
        await w.until("done") { w.state("a.mp4") == .done }
        #expect(w.row("a.mp4")?.text == "new words" && w.store.all.first?.text == "new words")
        #expect(w.row("a.mp4")?.paragraphs.map(\.text) == ["new", "words"])
        #expect(w.library.transcribingAgain.isEmpty && w.library.againProblems.isEmpty)
        #expect(w.library.videos == videos)
    }

    @Test func withoutAKeptCopyNothingIsTranscribedAgain() async {
        let w = World()
        let id = await transcribedAndKept(w)
        w.library.videos[id] = nil
        w.queue.transcribeAgain(id)
        await w.settle()
        #expect(w.state("a.mp4") == .done && w.library.transcribingAgain.isEmpty)
        #expect(await w.transcriber.asked == ["a.mp4"])
    }

    @Test(arguments: ["waiting", "working"]) func cancelGivesBackTheOldText(when: String) async {
        let w = World()
        let id = await transcribedAndKept(w)
        let videos = w.library.videos
        if when == "waiting" {
            w.add("b.mp4")
            await w.asked("a.mp4", "b.mp4")
        }
        w.queue.transcribeAgain(id)
        if when == "working" { await w.asked("a.mp4", "kept-a.mp4") }
        w.queue.cancel(id)
        await w.until("given back") { w.state("a.mp4") == .done && w.library.transcribingAgain.isEmpty }
        #expect(w.row("a.mp4")?.text == "old words" && w.store.all.first { $0.id == id }?.state == .done)
        #expect(w.library.videos == videos && w.library.againProblems.isEmpty)
        if when == "working" {
            await w.until("stopped") { await w.transcriber.stopped == ["kept-a.mp4"] }
        } else {
            await w.transcriber.answer("b.mp4", "b")
            await w.until("b done") { w.state("b.mp4") == .done }
            #expect(await w.transcriber.asked == ["a.mp4", "b.mp4"])
        }
        await w.until("let go") { w.awake.last == false }
    }

    @Test func aRunThatFailsKeepsTheOldTextAndSaysWhy() async {
        let w = World()
        let id = await transcribedAndKept(w)
        w.queue.transcribeAgain(id)
        await w.asked("a.mp4", "kept-a.mp4")
        await w.transcriber.fail("kept-a.mp4", MediaError.noSound)
        await w.until("over") { w.library.transcribingAgain.isEmpty }
        #expect(w.state("a.mp4") == .done && w.row("a.mp4")?.text == "old words")
        #expect(w.library.againProblems[id] == "Couldn't transcribe it again. The text is as it was.")
        // Gone as soon as it is tried anew.
        w.queue.transcribeAgain(id)
        #expect(w.library.againProblems.isEmpty)
    }

    @Test func aCopyThatIsGoneBeforeItsTurnEndsTheRunAndTheOriginalIsNotRead() async {
        let w = World()
        let id = await transcribedAndKept(w)
        w.add("b.mp4")
        await w.asked("a.mp4", "b.mp4")
        w.queue.transcribeAgain(id)
        w.library.videos[id] = nil
        await w.transcriber.answer("b.mp4", "b")
        await w.until("over") { w.library.transcribingAgain.isEmpty }
        #expect(w.state("a.mp4") == .done && w.row("a.mp4")?.text == "old words")
        #expect(w.library.againProblems[id] == "The kept copy is gone or was changed. The text is as it was.")
        #expect(await w.transcriber.asked == ["a.mp4", "b.mp4"])
    }

    @Test func aQuitInTheMiddleLeavesTheOldText() async {
        let w = World()
        let id = await transcribedAndKept(w)
        w.queue.transcribeAgain(id)
        await w.asked("a.mp4", "kept-a.mp4")
        // The next start: a new queue over what was saved.
        let after = Library()
        FileQueue(
            library: after, store: w.store, transcriber: FakeTranscriber(), text: { _ in "" }
        ).start()
        #expect(after.files.first?.state == .done && after.files.first?.text == "old words")
    }

    @Test func theSpeakersAreToldWhatTheLinesWereBefore() async {
        let w = World()
        var told: [[String]] = []
        w.queue.onTranscribed = { _, _, before in told.append(before.map(\.text)) }
        let id = await transcribedAndKept(w)
        w.queue.transcribeAgain(id)
        await w.asked("a.mp4", "kept-a.mp4")
        await w.transcriber.answer("kept-a.mp4", "new words")
        await w.until("told") { told.count == 2 }
        #expect(told == [[], ["old", "words"]])
    }

    @Test func aFileDeletedWhileItIsTranscribedAgainIsGone() async {
        let w = World()
        let id = await transcribedAndKept(w)
        w.queue.transcribeAgain(id)
        await w.asked("a.mp4", "kept-a.mp4")
        w.queue.delete(id)
        await w.until("stopped") { await w.transcriber.stopped == ["kept-a.mp4"] }
        await w.settle()
        #expect(w.library.files.isEmpty && w.store.all.isEmpty && w.library.transcribingAgain.isEmpty)
    }
}
