import Contracts
import Foundation
import Observation
import Storage

public enum MicrophoneAccess: Equatable, Sendable { case notAsked, allowed, denied }

public struct KeyAccess: Equatable, Sendable {
    public var canPost: Bool
    /// A real key press has reached the app. macOS can say "allowed" while none ever arrive.
    public var keyArrived: Bool

    public init(canPost: Bool, keyArrived: Bool) {
        self.canPost = canPost
        self.keyArrived = keyArrived
    }
}

/// How setup finds out where each step stands. Asked about twice a second while setup is open.
public struct SetupChecks {
    public var microphone: @MainActor () async -> MicrophoneAccess
    public var keyAccess: @MainActor () async -> KeyAccess
    public var model: @MainActor () async -> ModelStatus
    /// True once a dictation has worked.
    public var tryIt: @MainActor () async -> Bool

    public init(
        microphone: @escaping @MainActor () async -> MicrophoneAccess,
        keyAccess: @escaping @MainActor () async -> KeyAccess, model: @escaping @MainActor () async -> ModelStatus,
        tryIt: @escaping @MainActor () async -> Bool
    ) {
        self.microphone = microphone
        self.keyAccess = keyAccess
        self.model = model
        self.tryIt = tryIt
    }
}

/// The first run, step by step. Remembers what is done, so it goes on where it stopped.
@MainActor @Observable public final class SetupFlow {
    public enum Step: CaseIterable, Sendable { case microphone, keyAccess, model, tryIt }

    public private(set) var done: Set<Step> = []
    /// True once every step was done. It stays true.
    public private(set) var isFinished: Bool

    private(set) var microphone = MicrophoneAccess.notAsked
    private(set) var keyAccess = KeyAccess(canPost: false, keyArrived: false)
    private(set) var model = ModelStatus.absent
    private(set) var hasOpenedSettings = false
    /// The microphones connected right now.
    private(set) var connected: [(uid: String, name: String)] = []

    @ObservationIgnored private let checks: SetupChecks
    @ObservationIgnored private let defaults: UserDefaults

    private enum Key {
        static let keyArrived = "setup.keyArrived"
        static let tried = "setup.tried"
        static let finished = "setup.finished"
    }

    public init(checks: SetupChecks, defaults: UserDefaults = .standard) {
        self.checks = checks
        self.defaults = defaults
        isFinished = defaults.bool(forKey: Key.finished)
    }

    /// The first unfinished step. Nil when all are done.
    public var current: Step? { Step.allCases.first { !done.contains($0) } }

    /// The running app isn't told that the permission was turned on: only a relaunch shows it.
    var offersRelaunch: Bool { hasOpenedSettings && !done.contains(.keyAccess) }

    public func refresh() async {
        microphone = await checks.microphone()
        mark(.microphone, microphone == .allowed)

        keyAccess = await checks.keyAccess()
        if keyAccess.canPost, keyAccess.keyArrived { defaults.set(true, forKey: Key.keyArrived) }
        mark(.keyAccess, keyAccess.canPost && defaults.bool(forKey: Key.keyArrived))

        model = await checks.model()
        mark(.model, model == .ready)

        if await checks.tryIt() { defaults.set(true, forKey: Key.tried) }
        mark(.tryIt, defaults.bool(forKey: Key.tried))
        finishIfDone()
    }

    func openedKeyAccessSettings() { hasOpenedSettings = true }

    /// For someone who doesn't want to try a sentence now.
    func skipTrying() {
        defaults.set(true, forKey: Key.tried)
        mark(.tryIt, true)
        finishIfDone()
    }

    func microphonesNow(_ now: [(uid: String, name: String)]) {
        if !now.elementsEqual(connected, by: ==) { connected = now }
    }

    /// Until one is chosen, the Mac's default is used.
    func pickMicrophone(_ uid: String?, in settings: SettingsStore) {
        settings.value.microphoneUID = uid
    }

    private func mark(_ step: Step, _ isDone: Bool) {
        if isDone { done.insert(step) } else { done.remove(step) }
    }

    private func finishIfDone() {
        guard current == nil, !isFinished else { return }
        isFinished = true
        defaults.set(true, forKey: Key.finished)
    }
}
