import Contracts
import Foundation
import Platform

/// Carries out settings: all of them at launch, then only what changed. That is why nothing needs a relaunch.
@MainActor public final class SettingsFollower {
    private let shortcut: (Shortcut, RecordingMode) -> Void
    private let microphone: (String?) -> Void
    private let placement: (PillPlacement) -> Void
    private let pill: () -> Void
    private let openAtLogin: (Bool) -> Void
    private let model: (ModelID) -> Void
    private let screen: (Bool) -> Void
    private var applied: AppSettings?

    public init(
        shortcut: @escaping (Shortcut, RecordingMode) -> Void, microphone: @escaping (String?) -> Void,
        placement: @escaping (PillPlacement) -> Void, pill: @escaping () -> Void,
        openAtLogin: @escaping (Bool) -> Void, model: @escaping (ModelID) -> Void,
        screen: @escaping (Bool) -> Void = { _ in }
    ) {
        self.shortcut = shortcut
        self.microphone = microphone
        self.placement = placement
        self.pill = pill
        self.openAtLogin = openAtLogin
        self.model = model
        self.screen = screen
    }

    public func apply(_ new: AppSettings) {
        let old = applied
        applied = new
        if old?.shortcut != new.shortcut || old?.mode != new.mode { shortcut(new.shortcut, new.mode) }
        if old == nil || old?.microphoneUID != new.microphoneUID { microphone(new.microphoneUID) }
        if old?.pillPlacement != new.pillPlacement { placement(new.pillPlacement) }
        if old?.pillAlwaysVisible != new.pillAlwaysVisible { pill() }
        if old?.openAtLogin != new.openAtLogin { openAtLogin(new.openAtLogin) }
        if old?.model != new.model { model(new.model) }
        // Flipped by hand: a switch that is on at launch asks and changes nothing.
        if let old, old.recordScreen != new.recordScreen { screen(new.recordScreen) }
    }
}

/// Which problem the menu bar panel shows. Only one at a time, the most important first.
public enum ProblemRules {
    public static func problem(
        canPost: Bool, microphoneAllowed: Bool, model: ModelStatus, secureInput: Bool, shortcut: Shortcut,
        isRecording: Bool, now: AppModel.Problem?
    ) -> AppModel.Problem? {
        // A lone modifier still arrives while a password field is in use.
        let isBlocked: Bool
        if case .modifier = shortcut { isBlocked = false } else { isBlocked = secureInput }
        // Its warning has the Stop button, the only way left to end a recording, so nothing may hide it.
        if isRecording, isBlocked { return .secureInput }
        if !canPost { return .keyAccess }
        // A microphone that wouldn't open is cleared by the next recording that works, not here.
        if !microphoneAllowed || now == .microphone { return .microphone }
        switch model {
        case .absent, .downloading, .failed: return .modelMissing
        case .preparing, .ready: break
        }
        return isBlocked ? .secureInput : nil
    }
}

/// Loads the chosen model as soon as it is on this Mac.
@MainActor public final class ModelLoader {
    private let load: @MainActor (ModelID) async throws -> Void
    private var chosen: ModelID?
    private var statuses: [ModelID: ModelStatus] = [:]
    private var loading: ModelID?
    /// Some model is in memory. It keeps working while another one is on its way.
    public private(set) var hasLoaded = false

    public init(load: @escaping @MainActor (ModelID) async throws -> Void) { self.load = load }

    /// Where the chosen model is now.
    public var status: ModelStatus { chosen.flatMap { statuses[$0] } ?? .preparing }

    public func choose(_ id: ModelID) {
        chosen = id
        loadIfReady()
    }

    public func changed(_ id: ModelID, _ status: ModelStatus) {
        statuses[id] = status
        if id == chosen { loadIfReady() }
    }

    private func loadIfReady() {
        guard let id = chosen, statuses[id] == .ready, loading != id else { return }
        loading = id
        Task {
            // A model that doesn't load is reported through its status.
            if (try? await load(id)) != nil { hasLoaded = true }
            if loading == id { loading = nil }
        }
    }
}

/// Does something just before every paste, and once a pasted text was read.
@MainActor public final class HookedPaster: Pasting {
    private let paster: any Pasting
    private let before: () -> Void
    private let read: () -> Void

    public init(_ paster: any Pasting, before: @escaping () -> Void, read: @escaping () -> Void) {
        self.paster = paster
        self.before = before
        self.read = read
    }

    public func prepare() { paster.prepare() }

    /// `.pasted` only means that ⌘V was sent. This is what tells whether the text arrived.
    public func outcome() async -> PasteOutcome {
        let outcome = await paster.outcome()
        if outcome == .read || outcome == .readAndLeft { read() }
        return outcome
    }

    public func paste(_ text: String, restore: Bool) async -> PasteResult {
        before()
        return await paster.paste(text, restore: restore)
    }
}

/// Tells once when the microphone becomes allowed while the app runs.
public struct ArrivingAccess: Sendable {
    private var wasAllowed: Bool?
    public init() {}

    /// The first answer is how things were at launch, so it is never news.
    public mutating func arrived(_ isAllowed: Bool) -> Bool {
        defer { wasAllowed = isAllowed }
        return isAllowed && wasAllowed == false
    }
}

/// What a press of the shortcut does. It is never silently ignored, except inside setup.
public enum ShortcutGate {
    public enum Answer: Equatable, Sendable { case act, ignore, openSetup }

    /// `model` is where the chosen model is now, not what setup last saw: setup stops looking when its window closes.
    public static func answer(
        _ action: HotkeyAction, model: ModelStatus, hasLoadedModel: Bool, microphoneAllowed: Bool, isSetupOpen: Bool
    ) -> Answer {
        // Whatever is running can always be stopped.
        guard action == .start else { return .act }
        let hasModel =
            switch model {
            case .ready: true
            // On this Mac and nearly there, so record now and paste when it is ready. Setup waits until its step is done.
            case .preparing: !isSetupOpen || hasLoadedModel
            case .absent, .downloading, .failed: hasLoadedModel
            }
        if hasModel, microphoneAllowed { return .act }
        // Setup asks for a key press before the model is there, and that must not start a dictation.
        return isSetupOpen ? .ignore : .openSetup
    }
}

/// What the app knows about seeing the screen, and the only place that asks macOS for it.
@MainActor public final class ScreenAsking {
    public enum Access: Sendable { case unknown, allowed, refused }

    private static let key = "askedForScreen"
    private let canSee: () -> Bool
    private let ask: () -> Void
    private let defaults: UserDefaults
    private var askedNow = false

    /// `canSee` is asked without macOS putting up anything; `ask` puts up its question, the first time only.
    public init(canSee: @escaping () -> Bool, ask: @escaping () -> Void, defaults: UserDefaults) {
        self.canSee = canSee
        self.ask = ask
        self.defaults = defaults
    }

    /// The switch was turned on. After a refusal macOS shows nothing, and it isn't asked twice in one run.
    public func switchedOn() {
        guard !canSee(), !askedNow else { return }
        askedNow = true
        defaults.set(true, forKey: Self.key)
        ask()
    }

    public var access: Access {
        if canSee() { return .allowed }
        return askedNow || defaults.bool(forKey: Self.key) ? .refused : .unknown
    }
}
