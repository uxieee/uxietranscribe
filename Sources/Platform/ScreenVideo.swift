import AVFoundation
import Contracts
import CoreVideo
import os

/// The film of the screen beside a meeting's sound.
@MainActor public protocol ScreenRecording: AnyObject {
    /// Once, when the film can't be written: it is over.
    var onFailed: (() -> Void)? { get set }
    /// The film went black although something was chosen, or (nil) it no longer is for that reason.
    var onBlack: ((FilmBlack?) -> Void)? { get set }
    /// The first picture of what is chosen is in: at the start, and after every switch.
    var onPicture: (() -> Void)? { get set }
    /// `choice` nil: the display under the pointer. Returns once a first picture is in the film, or it is black and why
    /// is known. Throws `ScreenRefused` where macOS doesn't allow filming at all; never asks.
    func start(to url: URL, filming choice: FilmChoice?) async throws
    /// While it films: black at once, until the new choice's first picture.
    func choose(_ choice: FilmChoice)
    /// While on, the picture stands still.
    func hold(_ on: Bool)
    func stop() async
}

extension ScreenRecording {
    public func start(to url: URL) async throws { try await start(to: url, filming: nil) }
}

/// macOS doesn't allow the screen to be seen.
public struct ScreenRefused: Error {
    public init() {}
}

/// What one stream of the screen says.
enum ScreenEvent: @unchecked Sendable {
    /// A new picture, its host time in seconds, and where in it what was chosen stands, in its pixels. Nil: all of it.
    case picture(CVPixelBuffer, at: Double, content: CGRect?)
    /// Nothing comes of it just now (a window minimised, or its app hidden), and then again.
    case away, back
    /// It is over, and why.
    case ended(FilmBlack)
}

struct ScreenFailure: Error {
    let black: FilmBlack
}

/// What can be seen of the window of a stream that sends nothing.
enum ScreenLook {
    case there, away, gone
}

/// One stream of the screen, of one choice. The real one is macOS's; tests make their own.
@MainActor protocol ScreenSource: AnyObject {
    /// `events` is called on any thread. Throws `ScreenFailure` where it can say why.
    func start(_ events: @escaping @Sendable (ScreenEvent) -> Void) async throws
    func stop() async
    /// Asked after it said `away`: macOS doesn't always say that a window is back.
    func look() async -> ScreenLook
}

/// What is filmed of a whole display: all of it, with this app left out.
struct ScreenPlan: Equatable {
    let display: CGDirectDisplayID
    /// Applications left out whole, so that a pill or panel opening later is left out too. Empty: this app isn't in
    /// macOS' list, and nothing may be filmed.
    let leftOut: [pid_t]
    /// Windows of those that are filmed nevertheless: none.
    let windowsKept: [CGWindowID]

    init(display: CGDirectDisplayID, running: [pid_t], own: pid_t) {
        self.display = display
        leftOut = running.filter { $0 == own }
        windowsKept = []
    }

    private static let mostLines = 1080.0

    /// The film's size for a display: its pixels, shrunk to at most 1080 lines, in even numbers as video wants them.
    static func pixels(points: CGSize, scale: CGFloat) -> CGSize {
        let width = points.width * scale, height = points.height * scale
        let shrink = min(1, mostLines / height)
        // The added hair keeps a product like 1079.999999 at 1080.
        func even(_ value: CGFloat) -> CGFloat { ((value * shrink + 0.001) / 2).rounded(.down) * 2 }
        return CGSize(width: even(width), height: even(height))
    }
}

/// Films into a file beside a meeting's sound, on the same time: what was on the screen 10 s into the meeting is 10 s
/// into the film. It has no sound. What is filmed can be changed while it runs: a new stream for each choice, and only
/// pictures of the current one get in.
@MainActor public final class ScreenVideo: ScreenRecording {
    struct Facts {
        /// Asked without macOS putting up its question.
        let hasAccess: @MainActor () -> Bool
        /// Locked, the screen saver, or another user's turn: nothing of that is filmed.
        let isHidden: @Sendable () -> Bool
        /// Host time in seconds.
        let now: @MainActor () -> Double
        /// The film's size in pixels: of the display chosen, else of the one under the pointer.
        let size: @MainActor (FilmChoice?) -> CGSize
        /// How the pictures are made up, the black ones too.
        let format: OSType
        /// False only in tests, which make the encoder one that takes nothing for a while.
        var isReady: @Sendable () -> Bool = { true }
    }

    private struct NoFilm: Error {}

    public var onFailed: (() -> Void)?
    public var onBlack: ((FilmBlack?) -> Void)?
    public var onPicture: (() -> Void)?

    private let makeSource: @MainActor (FilmChoice?, CGSize) -> any ScreenSource
    private let facts: Facts
    private let zero: @MainActor () -> Double
    private let ticksByItself: Bool
    private let firstPictureWait: Duration
    /// How often a window that is out of sight is looked for.
    private let recheck: Duration
    private var looking: Task<Void, Never>?
    private var film: FilmWriter?
    private var size = CGSize.zero
    private var choice: FilmChoice?
    private var source: (any ScreenSource)?
    /// The number of the current stream: what an older one says is not heard.
    private var current = 0
    /// Something has come of the current stream.
    private var isHeard = false
    private var black: FilmBlack?
    private var waiting: Task<Void, Never>?
    private var ticking: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private var isHeld = false
    private var isStopped = false
    /// The file can't be written.
    private var hasEnded = false

    /// `zero` is asked at the start: the host time that is the start of the meeting's sound.
    init(
        source: @escaping @MainActor (FilmChoice?, CGSize) -> any ScreenSource, facts: Facts,
        zero: @escaping @MainActor () -> Double, ticksByItself: Bool, firstPictureWait: Duration,
        recheck: Duration = .seconds(1)
    ) {
        makeSource = source
        self.facts = facts
        self.zero = zero
        self.ticksByItself = ticksByItself
        self.firstPictureWait = firstPictureWait
        self.recheck = recheck
    }

    public func start(to url: URL, filming choice: FilmChoice?) async throws {
        guard !isStopped else { throw CancellationError() }
        guard facts.hasAccess() else { throw ScreenRefused() }
        // Once for the whole film: what is chosen later is fitted into it.
        size = facts.size(choice)
        let film = FilmWriter(
            url: url, zero: zero(), size: size, format: facts.format, isHidden: facts.isHidden,
            isReady: facts.isReady
        ) { [weak self] in
            Task { @MainActor in self?.fail() }
        }
        film.hold(isHeld, at: facts.now())
        self.film = film
        open(choice)
        do {
            // A stream that says nothing is given up after `firstPictureWait`, which puts black into the film.
            let deadline = ContinuousClock.now + firstPictureWait + .seconds(5)
            var looks = 0
            while !film.hasBegun, !isStopped, !hasEnded, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                looks += 1
                // What the encoder didn't take is tried again: the ticks haven't begun.
                if looks % 10 == 0 { tick() }
            }
            if isStopped { throw CancellationError() }
            if hasEnded || !film.hasBegun { throw NoFilm() }
        } catch {
            await close()
            throw error
        }
        if ticksByItself {
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self?.tick()
                }
            }
        }
    }

    public func choose(_ choice: FilmChoice) {
        guard film != nil, !isStopped, !hasEnded else { return }
        say(nil)
        open(choice)
    }

    public func hold(_ on: Bool) {
        isHeld = on
        film?.hold(on, at: facts.now())
    }

    public func stop() async {
        isStopped = true
        await close()
    }

    /// Once a second: a screen that doesn't change gives no new picture, and the film must still go on.
    func tick() {
        guard !isStopped, !hasEnded else { return }
        film?.tick(at: facts.now())
    }

    /// For tests: everything handed over is with the file writer.
    func flush() async { await film?.flush() }

    /// Black at once, and a stream of its own for the choice.
    private func open(_ choice: FilmChoice?) {
        guard let film else { return }
        self.choice = choice
        let old = source
        source = nil
        current += 1
        let number = current
        isHeard = false
        waiting?.cancel()
        looking?.cancel()
        let isWindow = if case .window = choice { true } else { false }
        // The very first picture begins the film: there is nothing to blacken yet.
        if number == 1, choice != .stop {
            film.follow(number, isWindow: isWindow)
        } else {
            film.black(at: facts.now(), then: number, isWindow: isWindow)
        }
        guard choice != .stop else {
            Task { await old?.stop() }
            return
        }
        let source = makeSource(choice, size)
        self.source = source
        let events = listener(number, film)
        let wait = firstPictureWait
        waiting = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, number == current, !isHeard else { return }
            // A window that is out of sight may send nothing at all: it is looked for, not given up.
            let seen = isWindow ? await source.look() : .there
            guard number == current, !isHeard else { return }
            switch seen {
            case .away: heard(.away, from: number)
            case .gone: lose(.windowClosed)
            case .there: lose(.failed)
            }
        }
        Task {
            await old?.stop()
            guard number == current, !isStopped else { return }
            do {
                try await source.start(events)
            } catch {
                if number == current, !isStopped { lose((error as? ScreenFailure)?.black ?? .failed) }
                return
            }
            // Chosen again or stopped while it was starting: it may have started after it was told to stop.
            if number != current || isStopped { await source.stop() }
        }
    }

    /// What the stream with this number says. A picture keeps the number it came with, and the writer asks it again.
    private func listener(_ number: Int, _ film: FilmWriter) -> @Sendable (ScreenEvent) -> Void {
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        return { [weak self] event in
            if case .picture(let picture, let time, let content) = event {
                film.append(picture, content: content, at: time, of: number)
                // Only the first is news.
                guard isFirst.withLock({ first in defer { first = false }; return first }) else { return }
            }
            Task { @MainActor in self?.heard(event, from: number) }
        }
    }

    private func heard(_ event: ScreenEvent, from number: Int) {
        guard number == current, !isStopped, !hasEnded else { return }
        isHeard = true
        switch event {
        case .picture:
            // One that comes late, after the window went away, isn't in the film, and the looking goes on.
            guard black != .windowHidden else { return }
            say(nil)
            onPicture?()
        case .away:
            film?.black(at: facts.now(), then: nil, isWindow: true)
            say(.windowHidden)
            lookFor(number)
        case .back:
            guard black == .windowHidden else { return }
            say(nil)
            // A new stream: of a still window the old one might send nothing.
            open(choice)
        case .ended(let why):
            lose(why)
        }
    }

    /// Until the window of this stream is there again, or gone.
    private func lookFor(_ number: Int) {
        looking?.cancel()
        let recheck = recheck
        looking = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: recheck)
                guard !Task.isCancelled, let source = self?.source else { return }
                let seen = await source.look()
                guard let self, !Task.isCancelled, number == current, black == .windowHidden else { return }
                switch seen {
                case .away: continue
                case .there: return heard(.back, from: number)
                case .gone: return lose(.windowClosed)
                }
            }
        }
    }

    /// The current stream is given up: black until something is chosen.
    private func lose(_ why: FilmBlack) {
        current += 1
        waiting?.cancel()
        looking?.cancel()
        film?.black(at: facts.now(), then: nil, isWindow: false)
        let old = source
        source = nil
        Task { await old?.stop() }
        say(why)
    }

    private func say(_ why: FilmBlack?) {
        guard why != black else { return }
        black = why
        onBlack?(why)
    }

    private func fail() {
        guard !hasEnded, !isStopped else { return }
        hasEnded = true
        // Before anything is in it, the start says so by failing.
        guard film?.hasBegun == true else { return }
        Task { await close() }
        onFailed?()
    }

    private func close() async {
        ticking?.cancel()
        waiting?.cancel()
        looking?.cancel()
        if closing == nil {
            let now = facts.now()
            current += 1
            let source = source
            closing = Task { [film] in
                await source?.stop()
                await film?.finish(at: now)
            }
        }
        await closing?.value
    }
}
