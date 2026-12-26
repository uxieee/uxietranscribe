import Contracts
import Observation
import Storage
import SwiftUI

/// How "Find speakers" went. `wouldReplaceText`: the words can't be matched to the times, so the text would be
/// written again; nothing has changed yet.
public enum FindSpeakersResult: Equatable, Sendable {
    /// `losesLineNames`: names were changed on single lines, and those changes would go with the old text.
    case done, recordingGone, wouldReplaceText(losesLineNames: Bool)
}

/// What the screens need for speakers and the people who are remembered. The app fills these in.
public struct SpeakerActions {
    /// Nil until the app can tell speakers apart: nothing about them is shown.
    public var people: (any PeopleStore)?
    /// Where the speaker model stands, and each change of it.
    public var model: @MainActor () -> AsyncStream<ModelStatus>
    public var download, cancel: @MainActor () -> Void
    /// Someone was forgotten, or with nil everyone: their unconfirmed names leave the meetings and files.
    public var forgetGuesses: @MainActor (UUID?) -> Void
    /// In a meeting or file, that speaker is called so on every line. `person` is someone already known.
    public var name: @MainActor (_ recording: UUID, _ speaker: Int, _ name: String, _ person: UUID?) -> Void
    /// Only the line that starts there is someone else's.
    public var nameLine: @MainActor (_ recording: UUID, _ start: Double, _ name: String, _ person: UUID?) -> Void
    /// Whether that speaker's voice is that person's. Nil when it can't be told.
    public var sameVoice: @MainActor (_ recording: UUID, _ speaker: Int, _ person: UUID) async -> Bool?
    /// For a meeting or file made before speakers were told apart.
    public var findSpeakers: @MainActor (UUID) async -> FindSpeakersResult
    /// Only after the question: transcribes again, then finds the speakers.
    public var findSpeakersReplacing: @MainActor (UUID) -> Void
    /// One line about a meeting or file, or nil. Read as its page is drawn, so keep it in something `@Observable`.
    public var note: @MainActor (_ recording: UUID) -> String?

    public init(
        people: (any PeopleStore)? = nil,
        model: @escaping @MainActor () -> AsyncStream<ModelStatus> = { AsyncStream { $0.finish() } },
        download: @escaping @MainActor () -> Void = {}, cancel: @escaping @MainActor () -> Void = {},
        forgetGuesses: @escaping @MainActor (UUID?) -> Void = { _ in },
        name: @escaping @MainActor (UUID, Int, String, UUID?) -> Void = { _, _, _, _ in },
        nameLine: @escaping @MainActor (UUID, Double, String, UUID?) -> Void = { _, _, _, _ in },
        sameVoice: @escaping @MainActor (UUID, Int, UUID) async -> Bool? = { _, _, _ in nil },
        findSpeakers: @escaping @MainActor (UUID) async -> FindSpeakersResult = { _ in .done },
        findSpeakersReplacing: @escaping @MainActor (UUID) -> Void = { _ in },
        note: @escaping @MainActor (UUID) -> String? = { _ in nil }
    ) {
        self.people = people
        self.model = model
        self.download = download
        self.cancel = cancel
        self.forgetGuesses = forgetGuesses
        self.name = name
        self.nameLine = nameLine
        self.sameVoice = sameVoice
        self.findSpeakers = findSpeakers
        self.findSpeakersReplacing = findSpeakersReplacing
        self.note = note
    }
}

/// The Speakers part of Settings: the speaker model, and who is remembered.
@MainActor @Observable final class SpeakersModel {
    /// Who is about to be forgotten.
    enum Asking: Equatable {
        case one(Person), everyone

        var title: String {
            if case .one(let person) = self { "Forget \(person.name)?" } else { "Forget everyone?" }
        }

        /// Forgetting one also removes a list that couldn't be read, since nobody can be taken out of it.
        func detail(withSetAside: Bool) -> String {
            guard case .one(let person) = self else { return "Every voice is removed. Names stay in old transcripts." }
            let usual = "Their voice is removed. Their name stays in old transcripts."
            return withSetAside
                ? "\(usual) Forgetting \(person.name) also removes the list that couldn't be read, with other people's voices in it."
                : usual
        }

        var answer: String { if case .one = self { "Forget" } else { "Forget everyone" } }
    }

    static let notRecognised = "They aren't recognised while Remember voices is off."

    static let notRead = "The list of people can't be read."
    static let setAside = "A list that couldn't be read is still on this Mac. Forget everyone removes it."
    static let notChanged = "That couldn't be saved. Please try again."

    private(set) var people: [Person] = []
    private(set) var message: String?
    /// Voices are kept that the list doesn't show.
    private(set) var hasSetAside = false
    var status = ModelStatus.absent
    var asking: Asking?
    /// A typed name that someone known already has, with a voice that may not be theirs.
    struct SameName: Equatable {
        let line: Naming
        let person: Person
        let onlyThisLine: Bool
    }

    var sameName: SameName?
    /// The recording whose text "Find speakers" would have to write again.
    var replacing: UUID?
    /// Whether writing it again also loses names changed on single lines.
    private(set) var replacingLosesLineNames = false

    var replaceDetail: String {
        let usual = "The speakers can't be matched to these words. Transcribing again writes new text."
        return replacingLosesLineNames ? "\(usual) Changes you made to names on single lines are lost too." : usual
    }
    /// The recording it was asked for and couldn't be found.
    private(set) var gone: UUID?
    /// The line whose speaker is being named.
    private(set) var naming: Naming?
    /// Closes the name being typed anywhere else, before one of these fields opens.
    @ObservationIgnored var willName: @MainActor () -> Void = {}
    /// What is in the name field, and who was picked from the list for it.
    var typed = "" {
        didSet {
            // The field writes back what it holds as it is left, which is no change.
            if typed != oldValue { isChanged = true }
            if picked != nil, people.first(where: { $0.id == picked })?.name != typed { picked = nil }
        }
    }
    /// The text was edited, or a person chosen, since the field opened.
    @ObservationIgnored private var isChanged = false
    private(set) var picked: UUID?
    private(set) var renaming: UUID?
    var newName = ""
    @ObservationIgnored let actions: SpeakerActions

    init(_ actions: SpeakerActions) { self.actions = actions }

    var isShown: Bool { actions.people != nil }

    /// The app's line about a recording.
    func note(about recording: UUID) -> String? { isShown ? actions.note(recording) : nil }

    func load() {
        message = nil
        do {
            people = try actions.people?.people() ?? []
        } catch {
            people = []
            message = Self.notRead
        }
        // After reading, which is what sets a broken list aside.
        hasSetAside = (actions.people as? any SetAsidePeople)?.hasSetAside == true
    }

    /// Whenever a voice may be on the disk, so also when the list can't be shown.
    var offersForgetEveryone: Bool { !people.isEmpty || hasSetAside || message != nil }

    struct Naming: Equatable {
        let recording: UUID
        let speaker: Int
        /// Where that line starts.
        let start: Double
    }

    func startNaming(_ line: Naming, as known: SpeakerName?) {
        willName()
        load()
        naming = line
        typed = known?.name ?? ""
        picked = known?.person
        isChanged = false
    }

    func stopNaming() { naming = nil }

    func pick(_ person: Person) {
        typed = person.name
        picked = person.id
        isChanged = true
    }

    func apply(onlyThisLine: Bool) {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let line = naming, !name.isEmpty else { return }
        naming = nil
        // Left as it was, it names nobody: someone forgotten would be kept again by a mere Return. A guess is
        // confirmed by its own button.
        guard isChanged else { return }
        let namesakes = people.filter { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        guard picked == nil, !namesakes.isEmpty else {
            return say(name, picked, line, onlyThisLine: onlyThisLine)
        }
        // Typed, not picked: the voice says whether it is one of them.
        Task {
            var unsure: Person?
            for person in namesakes {
                switch await actions.sameVoice(line.recording, line.speaker, person.id) {
                case true?: return say(person.name, person.id, line, onlyThisLine: onlyThisLine)
                default: unsure = unsure ?? person
                }
            }
            if let unsure { sameName = SameName(line: line, person: unsure, onlyThisLine: onlyThisLine) }
        }
    }

    /// The answer to "The same Anna?".
    func answer(same: Bool) {
        guard let asked = sameName else { return }
        sameName = nil
        say(asked.person.name, same ? asked.person.id : nil, asked.line, onlyThisLine: asked.onlyThisLine)
    }

    private func say(_ name: String, _ person: UUID?, _ line: Naming, onlyThisLine: Bool) {
        if onlyThisLine {
            actions.nameLine(line.recording, line.start, name, person)
        } else {
            actions.name(line.recording, line.speaker, name, person)
        }
    }

    func findSpeakers(in recording: UUID) {
        gone = nil
        Task {
            switch await actions.findSpeakers(recording) {
            case .done: break
            case .recordingGone: gone = recording
            case .wouldReplaceText(let loses):
                replacingLosesLineNames = loses
                replacing = recording
            }
        }
    }

    func replaceAndFind() {
        if let replacing { actions.findSpeakersReplacing(replacing) }
        replacing = nil
    }

    /// One click says a guess was right.
    func confirm(_ guess: SpeakerName, speaker: Int, in recording: UUID) {
        actions.name(recording, speaker, guess.name, guess.person)
    }

    /// Follows the model until the section closes.
    func watch() async {
        load()
        for await status in actions.model() { self.status = status }
    }

    /// Switching speakers on fetches the model, when it isn't there.
    func turned(on: Bool) {
        guard on else { return }
        switch status {
        case .absent, .failed: actions.download()
        case .downloading, .preparing, .ready: break
        }
    }

    func startRenaming(_ person: Person) {
        willName()
        renaming = person.id
        newName = person.name
    }

    func stopRenaming() { renaming = nil }

    func rename() {
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let id = renaming else { return }
        renaming = nil
        guard !name.isEmpty, var person = people.first(where: { $0.id == id }) else { return }
        person.name = name
        change { try $0.save(person) }
    }

    /// Only after the question.
    func forget() {
        switch asking {
        case .one(let person):
            change { try $0.forget(person.id) }
            actions.forgetGuesses(person.id)
        case .everyone:
            change { try $0.forgetAll() }
            actions.forgetGuesses(nil)
        case nil: break
        }
        asking = nil
    }

    private func change(_ work: (any PeopleStore) throws -> Void) {
        guard let store = actions.people else { return }
        do {
            try work(store)
            load()
        } catch {
            load()
            message = Self.notChanged
        }
    }
}

struct SpeakersSettings: View {
    let model: SpeakersModel
    @Bindable var settings: SettingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(
                title: "Tell speakers apart",
                note: model.status == .ready ? "In meetings and files" : "In meetings and files. Downloads 22 MB once.",
                first: true
            ) {
                Toggle("Tell speakers apart", isOn: $settings.value.findSpeakers)
                    .toggleStyle(SwitchStyle()).labelsHidden()
            }
            if settings.value.findSpeakers { download }
            SettingRow(title: "Remember voices", note: "Someone you named is recognised next time") {
                Toggle("Remember voices", isOn: $settings.value.rememberVoices)
                    .toggleStyle(SwitchStyle()).labelsHidden()
            }
            HStack {
                Text("People").sectionTitle()
                Spacer()
                if model.offersForgetEveryone {
                    Button("Forget everyone") { model.asking = .everyone }.buttonStyle(.appQuiet)
                }
            }
            .frame(minHeight: 34)
            .padding(.top, 18)
            .padding(.bottom, 2)
            if !settings.value.rememberVoices, !model.people.isEmpty {
                Text(SpeakersModel.notRecognised).font(.system(size: 13)).foregroundStyle(Color.sub)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 4)
            }
            if let message = model.message { MessageLine(text: message) }
            if model.hasSetAside { MessageLine(text: SpeakersModel.setAside) }
            if model.people.isEmpty, model.message == nil, !model.hasSetAside {
                Text("Nobody yet. Name a speaker in a meeting or a file.").foregroundStyle(Color.sub)
                    .padding(.vertical, 8)
            }
            ForEach(model.people) { person in row(person, first: person.id == model.people.first?.id) }
        }
        .onChange(of: settings.value.findSpeakers) { _, on in model.turned(on: on) }
        .task { await model.watch() }
    }

    /// Where the model stands, while there is something to say about it.
    @ViewBuilder private var download: some View {
        switch model.status {
        case .downloading(let part):
            HStack(spacing: 10) {
                ProgressBar(part: part)
                Text("\(Int((part * 100).rounded()))%").font(.number(13, .regular)).foregroundStyle(Color.sub)
                Button("Cancel") { model.actions.cancel() }.buttonStyle(.appQuiet)
            }
            .padding(.bottom, 8)
        case .preparing:
            Text("Getting ready").font(.system(size: 13)).foregroundStyle(Color.sub).padding(.bottom, 8)
        case .failed(let sentence):
            MessageLine(text: sentence, action: ("Try again", { model.actions.download() })).padding(.bottom, 8)
        case .absent:
            MessageLine(text: "The speaker model isn't downloaded yet.", action: ("Download", { model.actions.download() }))
                .padding(.bottom, 8)
        case .ready: EmptyView()
        }
    }

    private func row(_ person: Person, first: Bool) -> some View {
        HStack(spacing: 8) {
            if model.renaming == person.id {
                @Bindable var model = model
                TextField("Name", text: $model.newName)
                    .textFieldStyle(.roundedBorder)
                    .takesKeyboard()
                    .onSubmit { model.rename() }
                    .onExitCommand { model.stopRenaming() }
                Button("Keep") { model.rename() }.buttonStyle(.app)
                Button("Cancel") { model.stopRenaming() }.buttonStyle(.appQuiet)
            } else {
                Text(person.name).fontWeight(.medium).lineLimit(1)
                Spacer()
                Button("Rename") { model.startRenaming(person) }.buttonStyle(.appQuiet)
                    .accessibilityLabel("Rename \(person.name)")
                Button("Forget") { model.asking = .one(person) }.buttonStyle(.appQuiet)
                    .accessibilityLabel("Forget \(person.name)")
            }
        }
        .frame(minHeight: 48)
        .overlay(alignment: .top) { if !first { Color.line.frame(height: 1) } }
    }
}
