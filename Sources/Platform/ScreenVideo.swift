import AVFoundation
import CoreVideo
import os

/// The film of the screen beside a meeting's sound.
@MainActor public protocol ScreenRecording: AnyObject {
    /// Once, when the film ends by itself: its display went, or the file can't be written.
    var onFailed: (() -> Void)? { get set }
    /// Returns once a first picture is in the film. Throws `ScreenRefused` where macOS doesn't allow it; never asks.
    func start(to url: URL) async throws
    /// While on, the picture stands still.
    func hold(_ on: Bool)
    func stop() async
}

/// macOS doesn't allow the screen to be seen.
public struct ScreenRefused: Error {
    public init() {}
}

/// Where pictures of the screen come from. The real one is macOS's; tests make their own.
@MainActor protocol ScreenSource: AnyObject {
    /// `picture` is called on any thread with each new one and its host time in seconds; `ended` once, if it stops by
    /// itself.
    func start(
        picture: @escaping @Sendable (CVPixelBuffer, Double) -> Void, ended: @escaping @Sendable () -> Void
    ) async throws
    func stop() async
}

/// What is filmed: one display, with this app left out.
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
/// into the film. It has no sound.
@MainActor public final class ScreenVideo: ScreenRecording {
    struct Facts {
        /// Asked without macOS putting up its question.
        let hasAccess: @MainActor () -> Bool
        /// Locked, the screen saver, or another user's turn: nothing of that is filmed.
        let isHidden: @Sendable () -> Bool
        /// Host time in seconds.
        let now: @MainActor () -> Double
    }

    private struct NoPicture: Error {}

    public var onFailed: (() -> Void)?

    private let source: any ScreenSource
    private let facts: Facts
    private let zero: @MainActor () -> Double
    private let ticksByItself: Bool
    private let firstPictureWait: Duration
    private var film: FilmWriter?
    private var ticking: Task<Void, Never>?
    private var closing: Task<Void, Never>?
    private var isHeld = false
    private var isStopped = false
    /// It ended by itself.
    private var hasEnded = false

    /// `zero` is asked at the start: the host time that is the start of the meeting's sound.
    init(
        source: any ScreenSource, facts: Facts, zero: @escaping @MainActor () -> Double, ticksByItself: Bool,
        firstPictureWait: Duration
    ) {
        self.source = source
        self.facts = facts
        self.zero = zero
        self.ticksByItself = ticksByItself
        self.firstPictureWait = firstPictureWait
    }

    public func start(to url: URL) async throws {
        guard !isStopped else { throw CancellationError() }
        guard facts.hasAccess() else { throw ScreenRefused() }
        let film = FilmWriter(url: url, zero: zero(), isHidden: facts.isHidden) { [weak self] in
            Task { @MainActor in self?.fail() }
        }
        film.hold(isHeld)
        self.film = film
        do {
            try await source.start(
                picture: { film.append($0, at: $1) }, ended: { [weak self] in Task { @MainActor in self?.fail() } })
            let deadline = ContinuousClock.now + firstPictureWait
            while !film.hasPicture, !isStopped, !hasEnded, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            // Stopped while it was starting: the source may have started after it was told to stop.
            if isStopped {
                await source.stop()
                throw CancellationError()
            }
            guard film.hasPicture, !hasEnded else { throw NoPicture() }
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

    public func hold(_ on: Bool) {
        isHeld = on
        film?.hold(on)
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

    private func fail() {
        guard !hasEnded, !isStopped else { return }
        hasEnded = true
        // Before its first picture, the start says so by failing.
        guard film?.hasPicture == true else { return }
        Task { await close() }
        onFailed?()
    }

    private func close() async {
        ticking?.cancel()
        if closing == nil {
            let now = facts.now()
            closing = Task { [source, film] in
                await source.stop()
                await film?.finish(at: now)
            }
        }
        await closing?.value
    }
}

/// The film's file: HEVC, in fragments of 3 s, so that one that was never closed still opens. Pictures are put at their
/// own time after `zero`; the first counts from 0.
private final class FilmWriter: @unchecked Sendable {
    private static let fragment = 3.0
    private let log = Logger(subsystem: "com.xanderroque.uxietranscribe", category: "meeting")
    private let queue = DispatchQueue(label: "uxietranscribe.film", qos: .userInitiated)
    private let url: URL
    private let zero: Double
    private let isHidden: @Sendable () -> Bool
    private let onFailure: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: (picture: false, failed: false))
    // Everything below is used on the queue only.
    private var writer: AVAssetWriter?
    private var receiver: AVAssetWriterInput.PixelBufferReceiver?
    /// The picture that shows now, and how far into the film it was last written.
    private var shown: CVPixelBuffer?
    private var reached = 0.0
    private var isHeld = false
    private var isClosed = false

    var hasPicture: Bool { state.withLock { $0.picture } }
    var hasFailed: Bool { state.withLock { $0.failed } }

    init(url: URL, zero: Double, isHidden: @escaping @Sendable () -> Bool, onFailure: @escaping @Sendable () -> Void) {
        self.url = url
        self.zero = zero
        self.isHidden = isHidden
        self.onFailure = onFailure
    }

    /// `time` is the host time of the picture.
    func append(_ picture: CVPixelBuffer, at time: Double) {
        nonisolated(unsafe) let picture = picture
        // Asked as the picture arrives: by the time it is written the screen may be open again.
        let hidden = isHidden()
        queue.async { [self] in
            guard !isClosed, !hasFailed else { return }
            if isHeld || hidden {
                // Nothing to stand still on yet: black, so that the film has begun and shows nothing.
                if shown == nil, let black = Self.black(like: picture) { write(black, at: 0) }
                return
            }
            write(picture, at: time - zero)
        }
    }

    /// The picture that shows goes on, at the host time `time`.
    func tick(at time: Double) {
        queue.async { [self] in
            guard !isClosed, !hasFailed, let shown, time - zero - reached >= 0.9 else { return }
            write(shown, at: time - zero)
        }
    }

    func hold(_ on: Bool) { queue.async { [self] in isHeld = on } }

    func flush() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    /// Ends the film at the host time `time` and closes the file. A film without a picture leaves none.
    func finish(at time: Double) async {
        await withCheckedContinuation { done in
            queue.async { [self] in
                if !isClosed, !hasFailed, let shown, time - zero - reached > 0.05 { write(shown, at: time - zero) }
                isClosed = true
                shown = nil
                if writer?.status == .writing { receiver?.finish() }
                done.resume()
            }
        }
        guard let writer else { return }
        if writer.status == .writing { await writer.finishWriting() }
        if writer.status != .completed { fail("The film couldn't be closed.") }
        if !hasPicture { try? FileManager.default.removeItem(at: url) }
    }

    private func write(_ picture: CVPixelBuffer, at time: Double) {
        do {
            if writer == nil { try open(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture)) }
            guard let receiver else { return }
            // The first stands at the start, so that the film begins when the sound does.
            let at = shown == nil ? 0 : max(time, reached + 1.0 / 30)
            nonisolated(unsafe) let ready = picture
            // Not ready for a moment is waited for; a picture it can't take in that time is left out.
            for _ in 0..<200 {
                if try receiver.appendImmediately(
                    CVReadOnlyPixelBuffer(unsafeBuffer: ready), with: CMTime(seconds: at, preferredTimescale: 600))
                {
                    shown = picture
                    reached = at
                    state.withLock { $0.picture = true }
                    return
                }
                usleep(1_000)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func open(width: Int, height: Int) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: Self.fragment, preferredTimescale: 600)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 2_000_000, AVVideoExpectedSourceFrameRateKey: 15,
                    AVVideoMaxKeyFrameIntervalDurationKey: Self.fragment,
                ],
            ])
        input.expectsMediaDataInRealTime = true
        receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
    }

    private static func black(like picture: CVPixelBuffer) -> CVPixelBuffer? {
        var black: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture),
            CVPixelBufferGetPixelFormatType(picture),
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &black)
        guard let black else { return nil }
        CVPixelBufferLockBaseAddress(black, [])
        defer { CVPixelBufferUnlockBaseAddress(black, []) }
        if CVPixelBufferIsPlanar(black) {
            // Video's black: the lowest brightness, and no colour.
            for plane in 0..<CVPixelBufferGetPlaneCount(black) {
                memset(
                    CVPixelBufferGetBaseAddressOfPlane(black, plane), plane == 0 ? 16 : 128,
                    CVPixelBufferGetBytesPerRowOfPlane(black, plane) * CVPixelBufferGetHeightOfPlane(black, plane))
            }
        } else {
            memset(CVPixelBufferGetBaseAddress(black), 0, CVPixelBufferGetDataSize(black))
        }
        return black
    }

    private func fail(_ why: String) {
        guard state.withLock({ state in defer { state.failed = true }; return !state.failed }) else { return }
        log.error("The film couldn't be written: \(why, privacy: .public)")
        onFailure()
    }
}
