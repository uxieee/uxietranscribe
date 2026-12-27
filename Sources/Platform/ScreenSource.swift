import AVFoundation
import AppKit
import Contracts
import ScreenCaptureKit
import os

extension ScreenVideo {
    /// Films what is chosen, a display or one window, without this app's windows. `zero` is the host time, in seconds,
    /// that is the start of the meeting's sound.
    public convenience init(zero: @escaping @MainActor () -> Double) {
        self.init(
            source: { LiveSource($0, size: $1) }, facts: .real, zero: zero, ticksByItself: true,
            firstPictureWait: .seconds(10))
    }
}

extension ScreenVideo.Facts {
    @MainActor static var real: Self {
        let screen = ScreenState.shared
        return Self(
            hasAccess: { CGPreflightScreenCaptureAccess() },
            isHidden: { screen.isHidden },
            now: { AVAudioTime.seconds(forHostTime: mach_absolute_time()) },
            size: { choice in
                var display = NSScreen.underThePointer
                if case .screen(let id) = choice { display = NSScreen.screens.first { $0.number == id } ?? display }
                return ScreenPlan.pixels(
                    points: display?.frame.size ?? CGSize(width: 1920, height: 1080),
                    scale: display?.backingScaleFactor ?? 1)
            },
            format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    }
}

extension NSScreen {
    static var underThePointer: NSScreen? {
        let mouse = NSEvent.mouseLocation
        return screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? main
    }

    var number: CGDirectDisplayID? { (deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value }
}

/// One stream as macOS films it.
@MainActor final class LiveSource: NSObject, ScreenSource {
    private let choice: FilmChoice?
    private let size: CGSize
    private let queue = DispatchQueue(label: "uxietranscribe.screen", qos: .userInitiated)
    private let sink = OSAllocatedUnfairLock<(@Sendable (ScreenEvent) -> Void)?>(initialState: nil)
    private var stream: SCStream?
    private var screens: (any NSObjectProtocol)?
    /// The window filmed. Nil: a display.
    private var window: CGWindowID?
    /// Told to stop. It may be asked while the stream is still starting, when there is nothing to stop yet.
    private var isStopped = false

    init(_ choice: FilmChoice?, size: CGSize) {
        self.choice = choice
        self.size = size
    }

    func start(_ events: @escaping @Sendable (ScreenEvent) -> Void) async throws {
        do {
            let (filter, display) = try await filter()
            guard !isStopped else { return }
            let configuration = SCStreamConfiguration()
            configuration.width = Int(size.width)
            configuration.height = Int(size.height)
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            configuration.showsCursor = true
            // What is chosen fits the film, whatever its shape, with black around it.
            configuration.scalesToFit = true
            configuration.preservesAspectRatio = true
            configuration.backgroundColor = .black
            configuration.ignoreShadowsSingleWindow = true
            // No sound: what is dictated must not come in with the film.
            configuration.capturesAudio = false
            configuration.captureMicrophone = false
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
            sink.withLock { $0 = events }
            self.stream = stream
            try await stream.startCapture()
            // Told to stop while it was starting: that found nothing running, so it is stopped now.
            if isStopped {
                try? await stream.stopCapture()
                return
            }
            guard let display else { return }
            // Unplugged: this stream is over, and no other display is filmed instead.
            screens = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [sink] _ in
                MainActor.assumeIsolated {
                    if !NSScreen.screens.contains(where: { $0.number == display }) {
                        sink.withLock { $0 }?(.ended(.screenUnplugged))
                    }
                }
            }
        } catch let failure as ScreenFailure {
            throw failure
        } catch {
            throw ScreenFailure(black: Self.why(error))
        }
    }

    func stop() async {
        isStopped = true
        sink.withLock { $0 = nil }
        if let screens { NotificationCenter.default.removeObserver(screens) }
        screens = nil
        let stopping = stream
        stream = nil
        try? await stopping?.stopCapture()
    }

    /// What is filmed, and the display it is, if it is one.
    private func filter() async throws -> (SCContentFilter, display: CGDirectDisplayID?) {
        let content = try await Self.content()
        let display: CGDirectDisplayID?
        switch choice {
        case .window(let id):
            guard let found = content.windows.first(where: { $0.windowID == id }),
                found.owningApplication?.processID != getpid()
            else { throw ScreenFailure(black: .windowClosed) }
            window = id
            return (SCContentFilter(desktopIndependentWindow: found), nil)
        case .screen(let id):
            display = id
        case nil:
            display = NSScreen.underThePointer?.number
        case .stop:
            throw ScreenFailure(black: .failed)
        }
        guard let display, let found = content.displays.first(where: { $0.displayID == display }) else {
            throw ScreenFailure(black: .screenUnplugged)
        }
        let plan = ScreenPlan(display: display, running: content.applications.map(\.processID), own: getpid())
        guard !plan.leftOut.isEmpty else { throw ScreenFailure(black: .failed) }
        let out = content.applications.filter { plan.leftOut.contains($0.processID) }
        return (SCContentFilter(display: found, excludingApplications: out, exceptingWindows: []), display)
    }

    /// Also what has no window on the screen just now: this app must be in the list to be left out, and a window that
    /// is minimised is still there.
    private static func content() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    }

    private static func why(_ error: any Error) -> FilmBlack {
        switch (error as? SCStreamError)?.code {
        case .userStopped: .stoppedByMacOS
        case .userDeclined: .refused
        default: .failed
        }
    }

    /// macOS sends no more pictures of the window: it is out of sight, or closed.
    private func wentAway() async {
        guard window != nil else { return }
        send(await look() == .gone ? .ended(.windowClosed) : .away)
    }

    private func cameBack() {
        if window != nil { send(.back) }
    }

    /// Where macOS can't say, the window is taken to be out of sight, and looked for again.
    func look() async -> ScreenLook {
        guard let window else { return .there }
        guard let content = try? await Self.content() else { return .away }
        guard let found = content.windows.first(where: { $0.windowID == window }) else { return .gone }
        return found.isOnScreen ? .there : .away
    }

    private func send(_ event: ScreenEvent) { sink.withLock { $0 }?(event) }
}

extension LiveSource: SCStreamOutput, SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        guard type == .screen, let info = (attachments as? [[SCStreamFrameInfo: Any]])?.first,
            let status = info[.status] as? Int
        else { return }
        // A window that is out of sight already as its stream starts.
        if SCFrameStatus(rawValue: status) == .suspended { Task { @MainActor in await self.wentAway() } }
        // Only a new picture: macOS also says when nothing changed.
        guard SCFrameStatus(rawValue: status) == .complete, let picture = sample.imageBuffer else { return }
        let scale = info[.scaleFactor] as? Double ?? 1
        let content = info[.contentRect]
            .flatMap { CGRect(dictionaryRepresentation: $0 as! CFDictionary) }
            .map { $0.applying(CGAffineTransform(scaleX: scale, y: scale)) }
        sink.withLock { $0 }?(.picture(picture, at: sample.presentationTimeStamp.seconds, content: content))
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        Task { @MainActor in self.send(.ended(Self.why(error))) }
    }

    nonisolated func streamDidBecomeInactive(_ stream: SCStream) {
        Task { @MainActor in await self.wentAway() }
    }

    nonisolated func streamDidBecomeActive(_ stream: SCStream) {
        Task { @MainActor in self.cameBack() }
    }
}
