import Contracts
import Coordinator
import Foundation
import Observation
import Screens
import Speech
import Storage

/// Telling speakers apart, put together. Not made at all while the app doesn't offer it: nothing is looked for,
/// no voice is kept and the screens show nothing of it.
@MainActor final class SpeakerParts {
    let actions: SpeakerActions
    private let finder: SpeakerFinder
    private let library: Library
    private var isDictating = false
    private var told: Task<Void, Never>?
    private var watching: Task<Void, Never>?

    init(
        places: Places, store: Store?, library: Library, meetings: MeetingController, files: FileQueue,
        transcriber: any LongTranscribing, settings: @escaping () -> AppSettings
    ) {
        let models = SpeakerModels(root: places.models)
        let finder = SpeakerFinder(models: models)
        let people = PeopleFile(data: places.data, library: store)
        self.finder = finder
        self.library = library
        let speakers = SpeakerController(
            library: library, meetings: meetings, files: files, finder: finder, people: people,
            transcriber: transcriber, rules: Self.rules, settings: settings,
            hasModel: { await models.status() == .ready })
        actions = SpeakerActions(
            people: people,
            model: {
                AsyncStream { listener in
                    let task = Task {
                        for await status in await models.updates() { listener.yield(status) }
                        listener.finish()
                    }
                    listener.onTermination = { _ in task.cancel() }
                }
            },
            // Only ever on the user's own click.
            download: { Task { try? await models.download() } },
            cancel: { Task { await models.cancel() } },
            forgetGuesses: speakers.forgetGuesses,
            name: speakers.name,
            nameLine: speakers.nameLine,
            sameVoice: { await speakers.sameVoice($0, speaker: $1, person: $2) },
            findSpeakers: { id in
                switch await speakers.findSpeakers(id) {
                case .done: .done
                case .recordingGone: .recordingGone
                // Offered only where no speakers were found yet, so no line has a name of its own.
                case .wouldReplaceText: .wouldReplaceText(losesLineNames: false)
                }
            },
            findSpeakersReplacing: speakers.findSpeakersReplacing,
            note: { speakers.notes[$0] })
        // A meeting's text goes before the speakers of anything.
        watching = Task { [weak self] in
            for await _ in Observations({ Self.isWriting(library) }) { self?.pause() }
        }
    }

    /// Every dictation goes first.
    func dictating(_ on: Bool) {
        isDictating = on
        pause()
    }

    private func pause() {
        let on = isDictating || Self.isWriting(library)
        // One after the other, so a quick dictation can't leave the finder paused.
        let before = told
        told = Task { [finder] in
            await before?.value
            await finder.setDictating(on)
        }
    }

    private static func isWriting(_ library: Library) -> Bool {
        library.meetings.contains { if case .working = $0.state { true } else { false } }
    }

    private static let rules = SpeakerRules(
        turns: Transcript.turns, paragraphs: Speakers.assign, timed: Transcript.timedParagraphs,
        fileText: Transcript.paragraphs,
        recognise: Speakers.recognise, learn: Speakers.learn, unlearn: Speakers.unlearn,
        spansToLearn: Speakers.spansToLearn, carry: Speakers.carry,
        isSameVoice: { voice, person in
            switch Speakers.compare(voice, with: person) {
            case .same: true
            case .another: false
            case .cantTell: nil
            }
        })
}
