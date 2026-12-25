import AVFoundation
import AppKit
import ScreenCaptureKit
import os

extension ScreenVideo {
    /// Films the display under the pointer, without this app's windows. `zero` is the host time, in seconds, that is
    /// the start of the meeting's sound.
    public convenience init(zero: @escaping @MainActor () -> Double) {
        self.init(source: DisplaySource(), facts: .real, zero: zero, ticksByItself: true, firstPictureWait: .seconds(10))
    }
}

extension ScreenVideo.Facts {
    @MainActor static var real: Self {
        let screen = ScreenState.shared
        return Self(
            hasAccess: { CGPreflightScreenCaptureAccess() },
            isHidden: { screen.isHidden },
            now: { AVAudioTime.seconds(forHostTime: mach_absolute_time()) })
    }
}

/// Pictures as macOS films them: of the display under the pointer when it starts, and of no other afterwards.
@MainActor final class DisplaySource: NSObject, ScreenSource {
    /// What is filmed, and the display it stands for, if it is one.
    typealias Choice = @MainActor () async throws -> (SCContentFilter, display: CGDirectDisplayID?)

    private struct NothingToFilm: Error {}
    private struct Sinks: Sendable {
        let picture: @Sendable (CVPixelBuffer, Double) -> Void
        let ended: @Sendable () -> Void
    }

    private let choose: Choice
    private let queue = DispatchQueue(label: "uxietranscribe.screen", qos: .userInitiated)
    private let sinks = OSAllocatedUnfairLock<Sinks?>(initialState: nil)
    private var stream: SCStream?
    private var screens: (any NSObjectProtocol)?

    init(choose: @escaping Choice = DisplaySource.underThePointer) {
        self.choose = choose
    }

    static func underThePointer() async throws -> (SCContentFilter, display: CGDirectDisplayID?) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        guard let id = screen.flatMap(Self.display) else { throw NothingToFilm() }
        // Also what has no window on the screen just now: this app must be in the list to be left out.
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let plan = ScreenPlan(display: id, running: content.applications.map(\.processID), own: getpid())
        guard let display = content.displays.first(where: { $0.displayID == plan.display }), !plan.leftOut.isEmpty
        else { throw NothingToFilm() }
        let out = content.applications.filter { plan.leftOut.contains($0.processID) }
        return (SCContentFilter(display: display, excludingApplications: out, exceptingWindows: []), plan.display)
    }

    private static func display(of screen: NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    func start(
        picture: @escaping @Sendable (CVPixelBuffer, Double) -> Void, ended: @escaping @Sendable () -> Void
    ) async throws {
        let (filter, display) = try await choose()
        let size = ScreenPlan.pixels(points: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.showsCursor = true
        // No sound: what is dictated must not come in with the film.
        configuration.capturesAudio = false
        configuration.captureMicrophone = false
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        sinks.withLock { $0 = Sinks(picture: picture, ended: ended) }
        self.stream = stream
        try await stream.startCapture()
        guard let display else { return }
        // Unplugged: this film is over, and no other display is filmed instead.
        screens = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [sinks] _ in
            MainActor.assumeIsolated {
                if !NSScreen.screens.contains(where: { Self.display(of: $0) == display }) { sinks.withLock { $0 }?.ended() }
            }
        }
    }

    func stop() async {
        sinks.withLock { $0 = nil }
        if let screens { NotificationCenter.default.removeObserver(screens) }
        screens = nil
        let stopping = stream
        stream = nil
        try? await stopping?.stopCapture()
    }
}

extension DisplaySource: SCStreamOutput, SCStreamDelegate {
    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
        // Only a new picture: macOS also says when nothing changed.
        guard type == .screen, let info = (attachments as? [[SCStreamFrameInfo: Any]])?.first,
            let status = info[.status] as? Int, SCFrameStatus(rawValue: status) == .complete,
            let picture = sample.imageBuffer
        else { return }
        sinks.withLock { $0 }?.picture(picture, sample.presentationTimeStamp.seconds)
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: any Error) {
        sinks.withLock { $0 }?.ended()
    }
}
