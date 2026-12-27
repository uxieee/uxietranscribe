import AVFoundation
import Contracts
import CoreVideo
import Testing
import os

@testable import Platform

/// Made-up pictures in place of the screen: each one a single shade of grey, so the film says which it holds.
@MainActor private final class FakeSource: ScreenSource {
    let choice: FilmChoice?
    /// The size its pictures were asked for in.
    let size: CGSize
    private var events: (@Sendable (ScreenEvent) -> Void)?
    private var waiting: CheckedContinuation<Void, Never>?
    private(set) var starts = 0
    private(set) var stops = 0
    /// The picture that comes as soon as it is started, with its time. Nil: none comes.
    var first: (shade: Int, at: Double)?
    /// The start fails, and this is why.
    var failure: FilmBlack?
    /// The start returns only after `letStart`.
    var isSlow = false
    var isRunning: Bool { starts > 0 && stops == 0 }
    /// Whether it really captures: from the end of its start until the next stop. A stop while it is still starting
    /// finds nothing to stop, as with macOS' streams.
    private(set) var isCapturing = false
    private(set) var hasStarted = false
    /// What macOS would answer, asked about a window that sends nothing.
    var seen = ScreenLook.away
    func look() async -> ScreenLook { seen }

    init(_ choice: FilmChoice?, size: CGSize, first: (shade: Int, at: Double)?) {
        self.choice = choice
        self.size = size
        self.first = first
    }

    func start(_ events: @escaping @Sendable (ScreenEvent) -> Void) async throws {
        starts += 1
        self.events = events
        if isSlow { await withCheckedContinuation { waiting = $0 } }
        if let failure { throw ScreenFailure(black: failure) }
        isCapturing = true
        hasStarted = true
        if let first { show(first.shade, at: first.at) }
    }
    func stop() async {
        stops += 1
        isCapturing = false
    }
    func letStart() {
        waiting?.resume()
        waiting = nil
    }

    /// `content`: the part of the picture, from its top left, that the window fills.
    func show(_ shade: Int, at time: Double, content: CGRect? = nil) {
        events?(.picture(Self.grey(shade, content: content), at: time, content: content))
    }
    func send(_ event: ScreenEvent) { events?(event) }

    static func grey(_ shade: Int, content: CGRect? = nil) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 320, 240, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        let start = CVPixelBufferGetBaseAddress(buffer!)!
        let row = CVPixelBufferGetBytesPerRow(buffer!)
        memset(start, content == nil ? Int32(shade) : 0, CVPixelBufferGetDataSize(buffer!))
        if let content {
            for y in 0..<Int(content.height) { memset(start + y * row, Int32(shade), Int(content.width) * 4) }
        }
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }
}

@MainActor private final class World {
    let folder = URL.temporaryDirectory.appending(path: "uxie-film-\(UUID().uuidString)")
    var url: URL { folder.appending(path: "screen.mov") }
    var now = 100.0
    var zero = 100.0
    var allowed = true
    /// As the app waits; several encoders starting at once on a busy Mac take their time.
    var wait = Duration.seconds(10)
    let hidden = OSAllocatedUnfairLock(initialState: false)
    /// While true, the encoder takes nothing, as one that is stuck.
    let refuses = OSAllocatedUnfairLock(initialState: false)
    private(set) var failures = 0
    /// What the film said of itself, in order. Nil: it is filmed again.
    private(set) var said: [FilmBlack?] = []
    /// How often it said that a first picture is in.
    private(set) var pictures = 0
    /// One for every stream that was made.
    private(set) var sources: [FakeSource] = []
    /// Says how the next source behaves. The first one gives a picture at once.
    var prepare: (FakeSource) -> Void = { _ in }
    var source: FakeSource { sources[0] }
    var last: FakeSource { sources[sources.count - 1] }
    private(set) lazy var video = makeVideo()

    init() { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func makeVideo() -> ScreenVideo {
        let video = ScreenVideo(
            source: { [unowned self] choice, size in
                let source = FakeSource(choice, size: size, first: sources.isEmpty ? (40, 100.1) : nil)
                prepare(source)
                sources.append(source)
                return source
            },
            facts: ScreenVideo.Facts(
                hasAccess: { [unowned self] in allowed }, isHidden: { [hidden] in hidden.withLock { $0 } },
                now: { [unowned self] in now },
                // A second screen is larger than the one the film's size was taken from.
                size: { $0 == .screen(5) ? CGSize(width: 640, height: 480) : CGSize(width: 320, height: 240) },
                format: kCVPixelFormatType_32BGRA, isReady: { [refuses] in !refuses.withLock { $0 } }),
            zero: { [unowned self] in zero }, ticksByItself: false, firstPictureWait: wait,
            recheck: .milliseconds(20))
        video.onFailed = { [unowned self] in failures += 1 }
        video.onBlack = { [unowned self] in said.append($0) }
        video.onPicture = { [unowned self] in pictures += 1 }
        return video
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// A picture at `seconds` after the start, and the clock with it. From the newest source.
    func show(_ shade: Int, _ seconds: Double) {
        now = zero + seconds
        last.show(shade, at: now)
    }

    /// The clock at `seconds` after the start, and the film kept going.
    func pass(_ seconds: Double) {
        now = zero + seconds
        video.tick()
    }

    func choose(_ choice: FilmChoice, at seconds: Double) {
        now = zero + seconds
        video.choose(choice)
    }

    /// Until something that happens on its own has happened.
    func until(_ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(2)) }
        #expect(done())
    }

    /// Every picture in the file: when it shows, and its grey, in the middle or at `across` of its width.
    static func frames(_ url: URL, across: Double = 0.5) async throws -> [(at: Double, shade: Int)] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var frames: [(Double, Int)] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let image = sample.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(image, .readOnly)
            let spot = CVPixelBufferGetBytesPerRow(image) * (CVPixelBufferGetHeight(image) / 2)
                + Int(Double(CVPixelBufferGetWidth(image)) * across) * 4
            let shade = Int(CVPixelBufferGetBaseAddress(image)!.load(fromByteOffset: spot, as: UInt8.self))
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
            frames.append((sample.presentationTimeStamp.seconds, shade))
        }
        return frames
    }

    /// The grey that shows at `seconds`.
    static func shade(_ frames: [(at: Double, shade: Int)], at seconds: Double) -> Int? {
        frames.last { $0.at <= seconds + 0.001 }?.shade
    }
}

/// Encoding shifts a shade a little.
private func near(_ shade: Int?, _ wanted: Int) -> Bool { shade.map { abs($0 - wanted) <= 12 } ?? false }

/// One at a time: each makes a video encoder of its own, and a few dozen at once stand still for minutes. The app has
/// one.
@MainActor @Suite(.serialized) struct ScreenVideoTests {
    @Test func videoStartsAtTheSameTime() async throws {
        let w = World()
        defer { w.cleanUp() }
        // The sound's start is 100; the first picture comes 0.1 s later.
        try await w.video.start(to: w.url)
        w.show(120, 2)
        w.show(200, 4)
        w.now = w.zero + 6
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(frames.first?.at == 0)
        #expect(near(World.shade(frames, at: 1.8), 40))
        #expect(near(World.shade(frames, at: 2.2), 120))
        #expect(near(World.shade(frames, at: 4.2), 200))
        // It lasts as long as the sound does, though nothing on the screen moved at the end.
        #expect(abs((frames.last?.at ?? 0) - 6) < 0.2)
    }

    @Test func aStillScreenStillFillsTheFilm() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        for second in 1...12 {
            w.now = w.zero + Double(second)
            w.video.tick()
        }
        await w.video.stop()
        let times = try await World.frames(w.url).map(\.at)
        #expect(times.count >= 12)
        #expect(zip(times, times.dropFirst()).allSatisfy { $1 - $0 <= 1.2 })
    }

    @Test func aFilmCutOffMidwayStillOpens() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        for second in 1...27 {
            w.show(second * 8, Double(second))
        }
        await w.video.flush()
        // As the app would leave it, killed here: never closed. The encoder of a busy Mac gets a few seconds to catch up,
        // as it has in a meeting, where pictures come in their own time.
        let copy = w.folder.appending(path: "cut.mov")
        var length = 0.0
        for _ in 0..<50 where length < 17 {
            try await Task.sleep(for: .milliseconds(100))
            try? FileManager.default.removeItem(at: copy)
            try FileManager.default.copyItem(at: w.url, to: copy)
            length = (try? await AVURLAsset(url: copy).load(.duration).seconds) ?? 0
        }
        #expect(length >= 17 && length <= 28)
        #expect(near(World.shade(try await World.frames(copy), at: 16.5), 128))
        await w.video.stop()
    }

    /// A dictation's text is on the screen as it is pasted.
    @Test func whileHeldThePictureStandsStill() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.video.hold(true)
        w.show(240, 2)
        w.now = w.zero + 3
        w.video.tick()
        w.video.hold(false)
        w.show(160, 4)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 2.5), 80))
        #expect(!frames.contains { $0.at < 2.9 && near($0.shade, 240) })
        // Over at 3: the screen as it then is, which a still screen would not send again.
        #expect(near(World.shade(frames, at: 3.5), 240))
        #expect(near(World.shade(frames, at: 4.2), 160))
    }

    /// A meeting started while something is being dictated: nothing of the screen until that is over.
    @Test func heldFromTheStartTheFilmIsBlack() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.video.hold(true)
        try await w.video.start(to: w.url)
        w.now = w.zero + 1
        w.video.tick()
        w.video.hold(false)
        w.show(160, 2)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 0.5), 0))
        #expect(near(World.shade(frames, at: 2.2), 160))
    }

    /// Locked, or behind the screen saver.
    @Test func nothingOfAHiddenScreenGetsIn() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.hidden.withLock { $0 = true }
        w.show(240, 2)
        w.now = w.zero + 3
        w.video.tick()
        w.hidden.withLock { $0 = false }
        w.show(160, 4)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(!frames.contains { near($0.shade, 240) })
        #expect(near(World.shade(frames, at: 3.5), 80))
        #expect(near(World.shade(frames, at: 4.2), 160))
    }

    @Test func anUnpluggedDisplayIsBlackAndNothingTakesItsPlace() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(120, 2)
        w.now = w.zero + 3
        w.source.send(.ended(.screenUnplugged))
        try await w.until { w.said == [.screenUnplugged] }
        w.pass(5)
        await w.video.stop()
        #expect(w.failures == 0)
        #expect(w.sources.count == 1)
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 2.5), 120))
        #expect(near(World.shade(frames, at: 4.5), 0))
    }

    /// The start of a meeting never asks macOS, and films nothing it isn't allowed to.
    @Test func withoutAccessNothingIsStartedAndNothingIsMade() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.allowed = false
        await #expect(throws: ScreenRefused.self) { try await w.video.start(to: w.url) }
        #expect(w.sources.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: w.url.path))
    }

    @Test func withNoPictureAtAllTheFilmIsBlackAndSaidAndLeavesNoFile() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.prepare = { $0.first = nil }
        w.wait = .milliseconds(300)
        try await w.video.start(to: w.url)
        #expect(w.said == [.failed])
        w.pass(2)
        await w.video.stop()
        #expect(!FileManager.default.fileExists(atPath: w.url.path))
    }

    @Test func stoppedWhileItStartsNothingRunsOn() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.prepare = { $0.first = nil }
        let starting = Task { try await w.video.start(to: w.url) }
        try await w.until { w.sources.first?.starts == 1 }
        await w.video.stop()
        await #expect(throws: (any Error).self) { try await starting.value }
        #expect(w.source.stops >= 1)
        #expect(!FileManager.default.fileExists(atPath: w.url.path))
    }

    /// A dictation's words must not come in with the film.
    @Test func theFilmHasNoSoundTrack() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(120, 1)
        await w.video.stop()
        let asset = AVURLAsset(url: w.url)
        #expect(try await asset.loadTracks(withMediaType: .audio).isEmpty)
        let format = try #require(
            try await asset.loadTracks(withMediaType: .video).first?.load(.formatDescriptions).first)
        #expect(format.mediaSubType == .hevc)
    }

    // MARK: Choosing what is filmed

    @Test func aSwitchIsBlackUntilTheNewChoicesFirstPicture() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.choose(.window(7), at: 2)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        #expect(w.last.choice == .window(7))
        #expect(w.source.stops == 1)
        w.pass(4)
        w.show(160, 5)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 1.5), 80))
        #expect(near(World.shade(frames, at: 2.1), 0))
        #expect(near(World.shade(frames, at: 4.5), 0))
        #expect(near(World.shade(frames, at: 5.2), 160))
        // The old choice is never repeated.
        #expect(!frames.contains { $0.at > 2.01 && near($0.shade, 80) })
    }

    @Test func aPictureOfTheOldChoiceThatComesLateIsNeverWritten() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        w.now = w.zero + 1.5
        w.source.show(240, at: w.now)
        w.pass(3)
        await w.video.stop()
        #expect(!(try await World.frames(w.url)).contains { near($0.shade, 240) })
    }

    @Test func ofManyQuickSwitchesOnlyTheLastGoesOn() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.prepare = { $0.isSlow = true }
        w.choose(.window(1), at: 1)
        w.choose(.window(2), at: 1)
        w.choose(.window(3), at: 1)
        try await w.until { w.sources.count == 4 && w.last.starts == 1 }
        // Each one that was started is let finish, the older ones last.
        for source in w.sources.reversed() { source.letStart() }
        try await w.until { w.sources.dropLast().allSatisfy { !$0.isRunning } }
        for (number, source) in w.sources.dropLast().enumerated() { source.show(200 + number * 20, at: w.zero + 1.5) }
        w.show(160, 2)
        #expect(w.last.isRunning && w.last.choice == .window(3))
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 2.2), 160))
        #expect(!frames.contains { $0.shade > 180 })
        #expect(w.said.isEmpty)
    }

    @Test func aMeetingThatEndsInTheMiddleOfASwitchLeavesAWholeFilm() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.prepare = { $0.isSlow = true }
        w.choose(.window(7), at: 2)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        w.now = w.zero + 3
        await w.video.stop()
        w.last.letStart()
        try await w.until { w.last.stops >= 1 && w.last.stops >= w.last.starts }
        let frames = try await World.frames(w.url)
        #expect(abs((frames.last?.at ?? 0) - 3) < 0.2)
        #expect(near(World.shade(frames, at: 2.5), 0))
    }

    @Test func stopFilmingIsBlackAndChoosingAgainGoesOn() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.choose(.stop, at: 2)
        try await w.until { w.source.stops == 1 }
        w.pass(4)
        #expect(w.sources.count == 1)
        w.choose(.screen(5), at: 5)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        // One size for the whole film.
        #expect(w.last.size == CGSize(width: 320, height: 240))
        w.show(160, 6)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 4), 0))
        #expect(near(World.shade(frames, at: 6.2), 160))
        #expect(w.said.isEmpty)
    }

    @Test(arguments: [FilmBlack.failed, .refused, .windowClosed])
    func aSwitchThatDoesNotWorkIsBlackAndSaid(why: FilmBlack) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.prepare = { $0.failure = why }
        w.choose(.window(7), at: 2)
        try await w.until { w.said == [why] }
        w.pass(4)
        await w.video.stop()
        #expect(w.sources.allSatisfy { !$0.isRunning })
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 3.5), 0))
        #expect(!frames.contains { $0.at > 2.01 && near($0.shade, 80) })
        #expect(w.failures == 0)
    }

    @Test func aHiddenWindowIsBlackAndFilmedAgainWhenItIsBack() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        w.show(80, 2)
        w.now = w.zero + 3
        w.last.send(.away)
        try await w.until { w.said == [.windowHidden] }
        w.pass(5)
        w.now = w.zero + 6
        w.last.send(.back)
        // A new stream on the same window: a still one would send nothing to the old.
        try await w.until { w.sources.count == 3 && w.last.starts == 1 }
        #expect(w.last.choice == .window(7))
        w.show(160, 7)
        try await w.until { w.said == [.windowHidden, nil] }
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 2.5), 80))
        #expect(near(World.shade(frames, at: 4.5), 0))
        #expect(near(World.shade(frames, at: 7.2), 160))
    }

    /// Also when macOS' own control stops the sharing: it isn't started again.
    @Test(arguments: [FilmBlack.windowClosed, .stoppedByMacOS])
    func aStreamThatIsOverIsBlackAndNothingIsTakenInItsPlace(why: FilmBlack) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.now = w.zero + 2
        w.source.send(.ended(why))
        try await w.until { w.said == [why] }
        // What still comes from it is not written.
        w.source.show(240, at: w.zero + 2.5)
        w.pass(4)
        await w.video.stop()
        #expect(w.sources.count == 1)
        #expect(w.source.stops >= 1)
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 3.5), 0))
        #expect(!frames.contains { near($0.shade, 240) })
    }

    @Test func aChosenWindowThatIsGoneAtTheStartDoesNotLoseTheFilm() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.prepare = { [unowned w] in
            $0.first = nil
            if w.sources.isEmpty { $0.failure = .windowClosed }
        }
        try await w.video.start(to: w.url, filming: .window(7))
        #expect(w.said == [.windowClosed])
        w.pass(2)
        w.prepare = { _ in }
        w.choose(.screen(5), at: 3)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        w.show(160, 4)
        try await w.until { w.said == [.windowClosed, nil] }
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(frames.first?.at == 0)
        #expect(near(World.shade(frames, at: 1), 0))
        #expect(near(World.shade(frames, at: 4.2), 160))
    }

    @Test func aSwitchDuringADictationIsBlackAndTheOneNewPictureShowsAfterIt() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.video.hold(true)
        w.choose(.window(7), at: 2)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        // A still window sends one picture, here during the dictation.
        w.show(160, 3)
        w.pass(4)
        w.now = w.zero + 5
        w.video.hold(false)
        w.pass(7)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 4.5), 0))
        #expect(!frames.contains { $0.at < 4.9 && near($0.shade, 160) })
        #expect(near(World.shade(frames, at: 5.5), 160))
    }

    /// A window's picture made while the screen is locked is of the window; a screen's is of the lock.
    @Test(arguments: [(FilmChoice.window(7), true), (.screen(5), false)])
    func aPictureMadeWhileTheScreenIsLocked(choice: FilmChoice, showsAfter: Bool) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(choice, at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        w.hidden.withLock { $0 = true }
        w.show(160, 2)
        w.pass(3)
        // The writer asks whether the screen is open as it writes, on its own queue.
        await w.video.flush()
        w.hidden.withLock { $0 = false }
        w.pass(5)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(!frames.contains { $0.at < 4.9 && near($0.shade, 160) })
        // A screen's is never shown: the black of the switch stays.
        #expect(near(World.shade(frames, at: 5.5), showsAfter ? 160 : 0))
    }

    @Test func aWindowOfAnotherShapeStandsInTheMiddle() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        // Half as wide as the film, at its top left as macOS hands it over.
        w.now = w.zero + 2
        w.last.show(160, at: w.now, content: CGRect(x: 0, y: 0, width: 160, height: 240))
        // Resized: now narrower still.
        w.now = w.zero + 3
        w.last.show(200, at: w.now, content: CGRect(x: 0, y: 0, width: 80, height: 240))
        w.pass(4)
        await w.video.stop()
        let left = try await World.frames(w.url, across: 0.1)
        let middle = try await World.frames(w.url, across: 0.5)
        let inside = try await World.frames(w.url, across: 0.3)
        #expect(near(World.shade(left, at: 2.5), 0))
        #expect(near(World.shade(inside, at: 2.5), 160))
        #expect(near(World.shade(middle, at: 2.5), 160))
        #expect(near(World.shade(inside, at: 3.5), 0))
        #expect(near(World.shade(middle, at: 3.5), 200))
    }

    @Test func aPictureInVideosOwnColoursIsCentredToo() throws {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 64, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        let picture = try #require(buffer)
        CVPixelBufferLockBaseAddress(picture, [])
        for plane in 0..<2 {
            memset(
                CVPixelBufferGetBaseAddressOfPlane(picture, plane), plane == 0 ? 200 : 90,
                CVPixelBufferGetBytesPerRowOfPlane(picture, plane) * CVPixelBufferGetHeightOfPlane(picture, plane))
        }
        CVPixelBufferUnlockBaseAddress(picture, [])

        let centred = try #require(FilmPicture.centred(picture, content: CGRect(x: 0, y: 0, width: 32, height: 32)))
        CVPixelBufferLockBaseAddress(centred, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(centred, .readOnly) }
        func byte(plane: Int, _ x: Int, _ y: Int) -> UInt8 {
            CVPixelBufferGetBaseAddressOfPlane(centred, plane)!.load(
                fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(centred, plane) + x, as: UInt8.self)
        }
        // Black, then the window from 16 to 48 of 64, then black.
        #expect(byte(plane: 0, 8, 16) == 16 && byte(plane: 0, 56, 16) == 16)
        #expect(byte(plane: 0, 16, 16) == 200 && byte(plane: 0, 47, 16) == 200)
        #expect(byte(plane: 1, 8, 8) == 128 && byte(plane: 1, 56, 8) == 128)
        #expect(byte(plane: 1, 16, 8) == 90 && byte(plane: 1, 47, 8) == 90)
    }

    /// macOS doesn't always say that a window is back (it didn't after a minimise, nor after full screen).
    @Test func aWindowThatIsBackIsFilmedAgainThoughNothingSaysSo() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        w.show(80, 2)
        w.now = w.zero + 3
        w.last.send(.away)
        try await w.until { w.said == [.windowHidden] }
        // Still out of sight: no stream is started for it.
        try await Task.sleep(for: .milliseconds(100))
        #expect(w.sources.count == 2)
        w.now = w.zero + 5
        w.last.seen = .there
        try await w.until { w.sources.count == 3 && w.last.starts == 1 }
        #expect(w.last.choice == .window(7))
        w.show(160, 6)
        try await w.until { w.said == [.windowHidden, nil] }
        await w.video.stop()
        #expect(w.sources.count == 3)
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 4), 0))
        #expect(near(World.shade(frames, at: 6.2), 160))
    }

    @Test func aWindowClosedWhileItIsOutOfSightIsSaidClosed() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.source.send(.away)
        try await w.until { w.said == [.windowHidden] }
        w.source.seen = .gone
        try await w.until { w.said == [.windowHidden, .windowClosed] }
        w.source.seen = .there
        try await Task.sleep(for: .milliseconds(100))
        #expect(w.sources.count == 1)
        #expect(w.source.stops >= 1)
        await w.video.stop()
    }

    /// A window minimised just as its stream starts: macOS can say so before it hands over a first picture.
    @Test func aPictureThatComesAfterTheWindowWentAwayDoesNotEndTheLookingForIt() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        w.now = w.zero + 2
        w.last.send(.away)
        try await w.until { w.said == [.windowHidden] }
        w.show(80, 3)
        try await Task.sleep(for: .milliseconds(100))
        #expect(w.said == [.windowHidden])
        #expect(w.pictures == 1)
        w.last.seen = .there
        try await w.until { w.sources.count == 3 && w.last.starts == 1 }
        w.show(160, 5)
        try await w.until { w.said == [.windowHidden, nil] }
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 3.5), 0))
        #expect(near(World.shade(frames, at: 5.2), 160))
    }

    /// Or it says nothing at all: a window that is out of sight is looked for, not given up.
    @Test(arguments: [ScreenLook.away, .gone, .there])
    func aWindowsStreamThatSaysNothingIsAskedWhy(seen: ScreenLook) async throws {
        let w = World()
        defer { w.cleanUp() }
        w.wait = .milliseconds(300)
        w.prepare = { $0.seen = seen }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        let why: FilmBlack = seen == .away ? .windowHidden : seen == .gone ? .windowClosed : .failed
        try await w.until { w.said == [why] }
        if seen == .away {
            w.prepare = { _ in }
            w.last.seen = .there
            try await w.until { w.sources.count == 3 && w.last.starts == 1 }
            w.show(160, 3)
            try await w.until { w.said == [.windowHidden, nil] }
        }
        await w.video.stop()
        #expect(w.sources.allSatisfy { !$0.isRunning })
    }

    // MARK: A picture the encoder doesn't take in time

    @Test(arguments: ["stop filming", "a hidden window", "a switch"])
    func aBlackThatCouldNotBeWrittenIsWrittenNextAndTheOldChoiceDoesNotComeBack(why: String) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        await w.video.flush()
        w.refuses.withLock { $0 = true }
        w.now = w.zero + 2
        switch why {
        case "stop filming": w.video.choose(.stop)
        case "a switch": w.video.choose(.window(7))
        default:
            w.source.send(.away)
            try await w.until { w.said == [.windowHidden] }
        }
        await w.video.flush()
        w.refuses.withLock { $0 = false }
        w.pass(3)
        w.pass(4)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 3.5), 0))
        #expect(!frames.contains { $0.at > 2.01 && near($0.shade, 80) })
    }

    /// A still window sends one picture only.
    @Test func thePictureThatCouldNotBeWrittenIsWrittenNext() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.choose(.window(7), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        await w.video.flush()
        w.refuses.withLock { $0 = true }
        w.show(160, 2)
        await w.video.flush()
        w.refuses.withLock { $0 = false }
        w.pass(3)
        w.pass(4)
        await w.video.stop()
        #expect(near(World.shade(try await World.frames(w.url), at: 3.5), 160))
    }

    @Test func aFirstPictureThatCouldNotBeWrittenStillStartsTheFilm() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.refuses.withLock { $0 = true }
        var isStarted = false
        let starting = Task {
            try await w.video.start(to: w.url)
            isStarted = true
        }
        try await Task.sleep(for: .milliseconds(400))
        #expect(!isStarted)
        w.refuses.withLock { $0 = false }
        try await w.until { isStarted }
        w.now = w.zero + 1
        await w.video.stop()
        _ = await starting.result
        let frames = try await World.frames(w.url)
        #expect(frames.first?.at == 0)
        #expect(near(frames.first?.shade, 40))
    }

    // MARK: What is no longer chosen

    @Test(arguments: ["another choice", "the meeting's end"])
    func aStreamThatFinishesStartingTooLateIsStopped(after: String) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.prepare = { $0.isSlow = true }
        w.choose(.window(1), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        let late = w.last
        w.prepare = { _ in }
        if after == "another choice" {
            w.choose(.window(2), at: 2)
            try await w.until { w.sources.count == 3 && w.last.starts == 1 }
        } else {
            await w.video.stop()
        }
        late.letStart()
        try await w.until { late.hasStarted && !late.isCapturing }
        await w.video.stop()
        #expect(w.sources.allSatisfy { !$0.isCapturing })
    }

    @Test(arguments: ["it went away", "it is over", "its first picture", "it is back"])
    func whatAnOldStreamSaysIsNotHeard(what: String) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        // A stream that had no picture yet, then another choice.
        w.choose(.window(1), at: 1)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        let old = w.last
        w.choose(.window(2), at: 2)
        try await w.until { w.sources.count == 3 && w.last.starts == 1 }
        w.show(160, 3)
        try await w.until { w.pictures == 2 }
        var said: [FilmBlack?] = []
        switch what {
        case "it went away": old.send(.away)
        case "it is over": old.send(.ended(.windowClosed))
        case "its first picture": old.show(80, at: w.zero + 3.5)
        default:
            // The new choice is out of sight: the old one's coming back is not its coming back.
            w.now = w.zero + 3.5
            w.last.send(.away)
            said = [.windowHidden]
            try await w.until { w.said == said }
            old.send(.back)
        }
        try await Task.sleep(for: .milliseconds(100))
        #expect(w.said == said)
        #expect(w.pictures == 2)
        #expect(w.sources.count == 3)
        if said.isEmpty { w.show(200, 4) }
        w.pass(5)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 4.5), said.isEmpty ? 200 : 0))
    }

    /// Kept aside during a dictation, and then no longer what is chosen.
    @Test(arguments: [FilmChoice.window(7), .stop])
    func aPictureKeptForTheEndOfADictationIsNotShownOnceSomethingElseIsChosen(then: FilmChoice) async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(80, 1)
        w.video.hold(true)
        w.show(160, 2)
        await w.video.flush()
        w.choose(then, at: 3)
        if then != .stop { try await w.until { w.sources.count == 2 && w.last.starts == 1 } }
        // Over before the new choice has a picture.
        w.now = w.zero + 4
        w.video.hold(false)
        w.pass(5)
        await w.video.stop()
        let frames = try await World.frames(w.url)
        #expect(near(World.shade(frames, at: 4.5), 0))
        #expect(!frames.contains { near($0.shade, 160) })
    }

    /// Until a choice's first picture is in, nobody may say that it is filmed.
    @Test func theFirstPictureOfEveryChoiceIsSaidOnce() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        try await w.until { w.pictures == 1 }
        w.show(80, 1)
        w.choose(.window(7), at: 2)
        try await w.until { w.sources.count == 2 && w.last.starts == 1 }
        #expect(w.pictures == 1)
        w.show(160, 3)
        w.show(200, 4)
        try await w.until { w.pictures == 2 }
        await w.video.stop()
        #expect(w.pictures == 2)
    }

    @Test func onlyOpenWindowsOfOtherAppsAreOffered() {
        func window(
            _ id: UInt32, _ title: String = "A title", pid: pid_t = 10, app: String = "Notes", layer: Int = 0,
            size: CGSize = CGSize(width: 600, height: 400), onScreen: Bool = true
        ) -> SeenWindow {
            SeenWindow(
                id: id, title: title, app: pid, appName: app, identifier: "made.up.\(app.lowercased())",
                layer: layer, size: size, isOnScreen: onScreen)
        }
        let seen = [
            window(1, pid: 30, app: "Zoom"),
            window(2), window(3),
            // Ours, out of sight, a menu bar item, one with no title, one too small to be a window.
            window(4, pid: 42, app: "uxietranscribe"), window(5, onScreen: false), window(6, layer: 25),
            window(7, ""), window(8, size: CGSize(width: 40, height: 20)),
        ]
        let offered = FilmSight.offered(seen, own: 42)
        #expect(offered.apps.map(\.name) == ["Notes", "Zoom"])
        #expect(offered.apps.map { $0.windows.map(\.id) } == [[2, 3], [1]])
        #expect(offered.identifiers == [10: "made.up.notes", 30: "made.up.zoom"])
    }

    @Test func aPictureHasAtMost1080Lines() {
        #expect(ScreenPlan.pixels(points: CGSize(width: 1728, height: 1117), scale: 2) == CGSize(width: 1670, height: 1080))
        #expect(ScreenPlan.pixels(points: CGSize(width: 1920, height: 1080), scale: 1) == CGSize(width: 1920, height: 1080))
        #expect(ScreenPlan.pixels(points: CGSize(width: 1280, height: 721), scale: 1) == CGSize(width: 1280, height: 720))
    }

    /// As a whole application, so a pill or panel that opens later is left out too.
    @Test func theAppLeavesItselfOutAsAnApplication() {
        let plan = ScreenPlan(display: 7, running: [10, 42, 99], own: 42)
        #expect(plan.display == 7)
        #expect(plan.leftOut == [42])
        #expect(plan.windowsKept.isEmpty)
        // Not in macOS' list: nothing may be filmed, as it could not be left out.
        #expect(ScreenPlan(display: 7, running: [10, 99], own: 42).leftOut.isEmpty)
    }
}
