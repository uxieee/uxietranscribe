import Contracts
import Foundation

/// The files waiting for their text, one at a time and in the order they were added. Only reads them.
@MainActor public final class FileQueue {
    private static let stoppedByAQuit = "Stopped when the app quit."
    private static let copyGone = "The kept copy is gone or was changed. The text is as it was."
    private static let notAgain = "Couldn't transcribe it again. The text is as it was."

    /// Set once a model is loaded. Nothing runs before that.
    public var hasModel = false {
        didSet { run() }
    }

    /// Told with a file's words, which aren't kept, right after its text is written, and the lines they replaced.
    public var onTranscribed: ((_ id: UUID, _ words: [TimedWord], _ before: [Paragraph]) -> Void)?
    /// Looks at a file's kept copy, never at the added file, right before the copy is read.
    public var lookAtCopy: ((UUID) -> Void)?
    /// Told of every file that is added, and of every one whose text is deleted.
    public var onAdded: ((FileText) -> Void)?
    public var onDeleted: ((UUID) -> Void)?

    private let library: Library
    private let store: any LibraryStore
    private let transcriber: any LongTranscribing
    private let text: ([TimedWord]) -> String
    private let paragraphs: ([TimedWord]) -> [Paragraph]
    private let keepAwake: (Bool) -> Void
    private var running: (id: UUID, work: Task<LongText, any Error>)?
    /// Meetings' transcripts, which go before any waiting file.
    private var urgent: [@MainActor () async -> Void] = []
    private var worker: Task<Void, Never>?

    public init(
        library: Library, store: any LibraryStore, transcriber: any LongTranscribing,
        text: @escaping ([TimedWord]) -> String, paragraphs: @escaping ([TimedWord]) -> [Paragraph] = { _ in [] },
        keepAwake: @escaping (Bool) -> Void = { _ in }
    ) {
        self.library = library
        self.store = store
        self.transcriber = transcriber
        self.text = text
        self.paragraphs = paragraphs
        self.keepAwake = keepAwake
    }

    /// Call once at launch. A file that was running when the app quit is not run again by itself: it may be why.
    public func start() {
        library.files = (try? store.files()) ?? []
        for file in library.files {
            if case .working = file.state { change(file.id) { $0.state = .failed(Self.stoppedByAQuit) } }
        }
        run()
    }

    public func add(_ urls: [URL]) {
        for url in urls {
            let file = FileText(
                id: UUID(), url: url, addedAt: Date(), state: .waiting, text: "", original: KeptVideos.facts(of: url))
            library.files.insert(file, at: 0)
            try? store.save(file)
            onAdded?(file)
        }
        run()
    }

    /// Removes a waiting or running file from the list. A click on Cancel can land just after the file has finished:
    /// then it keeps its text.
    public func cancel(_ id: UUID) {
        // A file being transcribed again has its text: it gets it back, whole.
        if library.transcribingAgain.contains(id) {
            if running?.id == id { running?.work.cancel() }
            return giveBack(id)
        }
        guard library.files.first(where: { $0.id == id })?.state != .done else { return }
        delete(id)
    }

    /// Transcribes a finished file again, from its kept copy only: without one nothing happens. The old text stays until
    /// the new one is whole, and what is saved meanwhile is the file as it was.
    public func transcribeAgain(_ id: UUID) {
        guard library.files.first(where: { $0.id == id })?.state == .done, library.videos[id]?.copy != nil,
            !library.transcribingAgain.contains(id)
        else { return }
        library.transcribingAgain.insert(id)
        library.againProblems[id] = nil
        change(id) { $0.state = .waiting }
        run()
    }

    private func giveBack(_ id: UUID, saying problem: String? = nil) {
        library.transcribingAgain.remove(id)
        library.againProblems[id] = problem
        change(id) { $0.state = .done }
        showWhetherItWaits()
    }

    /// Removes the text from the app, never the file.
    public func delete(_ id: UUID) {
        library.files.removeAll { $0.id == id }
        try? store.deleteFile(id)
        library.transcribingAgain.remove(id)
        library.againProblems[id] = nil
        if running?.id == id { running?.work.cancel() }
        onDeleted?(id)
        showWhetherItWaits()
    }

    /// A name for the app only; the file on the disk keeps its own, which an empty name gives back.
    public func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        change(id) { $0.name = name.isEmpty ? nil : name }
    }

    public func retry(_ id: UUID) {
        guard case .failed = library.files.first(where: { $0.id == id })?.state else { return }
        change(id) { $0.state = .waiting }
        run()
    }

    /// Runs `work` as soon as what is running now is done.
    public func goFirst(_ work: @escaping @MainActor () async -> Void) {
        urgent.append(work)
        run()
    }

    // MARK: Running

    /// The line is in the order added, so the next one is the oldest that waits.
    private var next: FileText? { library.files.last { $0.state == .waiting } }

    private func showWhetherItWaits() {
        library.waitsForModel = !hasModel && (next != nil || !urgent.isEmpty)
    }

    private func run() {
        showWhetherItWaits()
        guard hasModel, worker == nil, next != nil || !urgent.isEmpty else { return }
        keepAwake(true)
        worker = Task {
            while true {
                if !urgent.isEmpty {
                    await urgent.removeFirst()()
                } else if let file = next {
                    await transcribe(file)
                } else {
                    break
                }
            }
            worker = nil
            keepAwake(false)
        }
    }

    private func transcribe(_ file: FileText) async {
        let id = file.id, isAgain = library.transcribingAgain.contains(id)
        var url = library.source(of: file)
        if isAgain {
            lookAtCopy?(id)
            // Never the added file in its place.
            guard let copy = library.videos[id]?.copy else { return giveBack(id, saying: Self.copyGone) }
            url = copy
        }
        change(id) { $0.state = .working(0) }
        let work = Task { [transcriber, weak self] in
            try await transcriber.transcribe(url) { done in
                Task { @MainActor in self?.progressed(id, done) }
            }
        }
        running = (id, work)
        let result = await work.result
        running = nil
        // Cancelled or deleted: that has seen to the file.
        guard !work.isCancelled else { return }
        if isAgain, case .failure = result { return giveBack(id, saying: Self.notAgain) }
        let before = library.files.first { $0.id == id }?.paragraphs ?? []
        library.transcribingAgain.remove(id)
        change(id) { file in
            switch result {
            case .success(let long):
                // In one change, so that a text is never stored without its own times.
                file.text = text(long.words)
                file.paragraphs = paragraphs(long.words)
                file.state = .done
            case .failure(let error):
                file.state = .failed(Self.why(error))
            }
        }
        if case .success(let long) = result, library.files.contains(where: { $0.id == id }) {
            onTranscribed?(id, long.words, before)
        }
    }

    /// For the speakers: a file is only ever changed and saved here.
    public func update(_ id: UUID, _ edit: (inout FileText) -> Void) { change(id, edit) }

    /// Takes the names that were only guessed out of every file: of one person, or with nil of anyone.
    public func forgetGuesses(of person: UUID?) {
        func goes(_ name: SpeakerName) -> Bool { name.isGuess && (person == nil || name.person == person) }
        for file in library.files where file.speakers.values.contains(where: goes) {
            change(file.id) { $0.speakers = $0.speakers.filter { !goes($0.value) } }
        }
    }

    /// Shown only, not saved: what is saved stays "working" until the file is done.
    private func progressed(_ id: UUID, _ done: Double) {
        guard running?.id == id, let i = library.files.firstIndex(where: { $0.id == id }),
            case .working(let before) = library.files[i].state, done > before
        else { return }
        library.files[i].state = .working(done)
    }

    private func change(_ id: UUID, _ edit: (inout FileText) -> Void) {
        guard let i = library.files.firstIndex(where: { $0.id == id }) else { return }
        edit(&library.files[i])
        var saved = library.files[i]
        // A file being transcribed again is saved as it was, so that a quit leaves it so.
        if library.transcribingAgain.contains(id) { saved.state = .done }
        try? store.save(saved)
    }

    private static func why(_ error: any Error) -> String {
        switch error {
        case MediaError.missing: "The file is no longer there."
        case MediaError.cannotOpen: "This file can't be opened."
        case MediaError.noSound: "There is no sound in this file."
        default: "Couldn't transcribe this file."
        }
    }
}
