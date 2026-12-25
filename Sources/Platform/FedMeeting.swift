import AVFoundation
import Contracts

/// Made-up sound for a meeting, in place of the microphone and the Mac's sound: for the app's own check, which
/// records, saves and transcribes it like any other. Nothing is heard or played.
@MainActor public final class FedMeeting {
    /// The app's recorder, with these devices.
    public private(set) var recorder: MeetingRecorder!
    private var me: SideSound?
    private var them: SideSound?
    private var startedAt = 0.0

    private final class Input: SideInput, @unchecked Sendable {
        var changed: (@MainActor () -> Void)?
        var lost: Int { 0 }
        func close() {}
    }

    public init() {
        recorder = MeetingRecorder(
            devices: .init(
                microphone: { _ in Microphone(uid: "made-up", name: "Made-up microphone", isBluetooth: false) },
                openMicrophone: { [unowned self] _, sound in
                    startedAt = Self.now
                    me = sound
                    return Input()
                },
                another: { _ in nil },
                openSystem: { [unowned self] sound in
                    them = sound
                    return Input()
                },
                watch: { _, _ in }, othersPlaying: { false }, now: { Self.now }),
            ticksByItself: true)
    }

    private static var now: Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

    /// What both sides deliver `seconds` after the start, at 48 kHz. Both must be given something, silence included,
    /// as real devices do.
    public func deliver(me mine: [Float], them theirs: [Float], at seconds: Double) {
        me?(Self.buffer(mine), startedAt + seconds)
        them?(Self.buffer(theirs), startedAt + seconds)
    }

    private static func buffer(_ samples: [Float]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))!
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        return buffer
    }
}
