import Contracts
import Observation

/// The list of what can be filmed, open or closed. It is read each time it opens, so what is gone isn't in it, and
/// each choice is passed on once.
@MainActor @Observable final class FilmChooser {
    @ObservationIgnored let actions: FilmActions
    private(set) var isOpen = false
    /// Nil while it is being read.
    private(set) var filmable: Filmable?
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(actions: FilmActions = FilmActions()) { self.actions = actions }

    func open() {
        close()
        isOpen = true
        reading = Task { [weak self, actions] in
            let found = await actions.list()
            guard !Task.isCancelled else { return }
            self?.filmable = found
        }
    }

    func close() {
        reading?.cancel()
        isOpen = false
        filmable = nil
    }

    /// The second click of a double click finds the list closed, and is no second choice.
    func choose(_ choice: FilmChoice) {
        guard isOpen else { return }
        close()
        actions.choose(choice)
    }
}
