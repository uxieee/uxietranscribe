import AVFoundation
import CoreVideo
import Testing
import os

@testable import Platform

/// Made-up pictures in place of the screen: each one a single shade of grey, so the film says which it holds.
@MainActor private final class FakeSource: ScreenSource {
    private var picture: (@Sendable (CVPixelBuffer, Double) -> Void)?
    private var ended: (@Sendable () -> Void)?
    private(set) var starts = 0
    private(set) var stops = 0
    /// The picture that comes as soon as it is started, with its time. Nil: none comes.
    var first: (shade: Int, at: Double)? = (40, 100.1)

    func start(
        picture: @escaping @Sendable (CVPixelBuffer, Double) -> Void, ended: @escaping @Sendable () -> Void
    ) async throws {
        starts += 1
        self.picture = picture
        self.ended = ended
        if let first { picture(Self.grey(first.shade), first.at) }
    }
    func stop() async { stops += 1 }

    func show(_ shade: Int, at time: Double) { picture?(Self.grey(shade), time) }
    func goAway() { ended?() }

    static func grey(_ shade: Int) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, 320, 240, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        CVPixelBufferLockBaseAddress(buffer!, [])
        memset(CVPixelBufferGetBaseAddress(buffer!), Int32(shade), CVPixelBufferGetDataSize(buffer!))
        CVPixelBufferUnlockBaseAddress(buffer!, [])
        return buffer!
    }
}

@MainActor private final class World {
    let source = FakeSource()
    let folder = URL.temporaryDirectory.appending(path: "uxie-film-\(UUID().uuidString)")
    var url: URL { folder.appending(path: "screen.mov") }
    var now = 100.0
    var zero = 100.0
    var allowed = true
    /// As the app waits; several encoders starting at once on a busy Mac take their time.
    var wait = Duration.seconds(10)
    let hidden = OSAllocatedUnfairLock(initialState: false)
    private(set) var failures = 0
    private(set) lazy var video = makeVideo()

    init() { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

    private func makeVideo() -> ScreenVideo {
        let video = ScreenVideo(
            source: source,
            facts: ScreenVideo.Facts(
                hasAccess: { [unowned self] in allowed }, isHidden: { [hidden] in hidden.withLock { $0 } },
                now: { [unowned self] in now }),
            zero: { [unowned self] in zero }, ticksByItself: false, firstPictureWait: wait)
        video.onFailed = { [unowned self] in failures += 1 }
        return video
    }

    func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// A picture at `seconds` after the start, and the clock with it.
    func show(_ shade: Int, _ seconds: Double) {
        now = zero + seconds
        source.show(shade, at: now)
    }

    /// Every picture in the file: when it shows, and its grey.
    static func frames(_ url: URL) async throws -> [(at: Double, shade: Int)] {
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
            let middle = CVPixelBufferGetBytesPerRow(image) * (CVPixelBufferGetHeight(image) / 2)
                + CVPixelBufferGetWidth(image) * 2
            let shade = Int(CVPixelBufferGetBaseAddress(image)!.load(fromByteOffset: middle, as: UInt8.self))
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

@MainActor @Suite struct ScreenVideoTests {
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

    /// Check 12: a dictation's text is on the screen as it is pasted.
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
        #expect(near(World.shade(frames, at: 3.5), 80))
        #expect(near(World.shade(frames, at: 4.2), 160))
        #expect(!frames.contains { near($0.shade, 240) })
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
        #expect(!frames.contains { near($0.shade, 40) })
        #expect(near(World.shade(frames, at: 2.2), 160))
    }

    /// Check 14.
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

    @Test func anUnpluggedDisplayEndsTheFilmAndIsNotReplaced() async throws {
        let w = World()
        defer { w.cleanUp() }
        try await w.video.start(to: w.url)
        w.show(120, 2)
        w.source.goAway()
        for _ in 0..<200 where w.failures == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(w.failures == 1)
        // A display that comes back changes nothing.
        w.source.goAway()
        w.video.tick()
        await w.video.stop()
        #expect(w.failures == 1)
        #expect(w.source.starts == 1)
        #expect(near(World.shade(try await World.frames(w.url), at: 2), 120))
    }

    /// Check 15: the start of a meeting never asks macOS, and films nothing it isn't allowed to.
    @Test func withoutAccessNothingIsStartedAndNothingIsMade() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.allowed = false
        await #expect(throws: ScreenRefused.self) { try await w.video.start(to: w.url) }
        #expect(w.source.starts == 0)
        #expect(!FileManager.default.fileExists(atPath: w.url.path))
    }

    @Test func withNoPictureAtAllTheStartFailsAndLeavesNoFile() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.source.first = nil
        w.wait = .milliseconds(300)
        await #expect(throws: (any Error).self) { try await w.video.start(to: w.url) }
        #expect(w.source.stops == 1)
        #expect(!FileManager.default.fileExists(atPath: w.url.path))
    }

    @Test func stoppedWhileItStartsNothingRunsOn() async throws {
        let w = World()
        defer { w.cleanUp() }
        w.source.first = nil
        let starting = Task { try await w.video.start(to: w.url) }
        for _ in 0..<200 where w.source.starts == 0 { try await Task.sleep(for: .milliseconds(1)) }
        await w.video.stop()
        await #expect(throws: (any Error).self) { try await starting.value }
        #expect(w.source.stops >= 1)
        #expect(!FileManager.default.fileExists(atPath: w.url.path))
    }

    /// Check 18: a dictation's words must not come in with the film.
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

    @Test func aPictureHasAtMost1080Lines() {
        #expect(ScreenPlan.pixels(points: CGSize(width: 1728, height: 1117), scale: 2) == CGSize(width: 1670, height: 1080))
        #expect(ScreenPlan.pixels(points: CGSize(width: 1920, height: 1080), scale: 1) == CGSize(width: 1920, height: 1080))
        #expect(ScreenPlan.pixels(points: CGSize(width: 1280, height: 721), scale: 1) == CGSize(width: 1280, height: 720))
    }

    /// Check 4: as a whole application, so a pill or panel that opens later is left out too.
    @Test func theAppLeavesItselfOutAsAnApplication() {
        let plan = ScreenPlan(display: 7, running: [10, 42, 99], own: 42)
        #expect(plan.display == 7)
        #expect(plan.leftOut == [42])
        #expect(plan.windowsKept.isEmpty)
        // Not in macOS' list: nothing may be filmed, as it could not be left out.
        #expect(ScreenPlan(display: 7, running: [10, 99], own: 42).leftOut.isEmpty)
    }
}
