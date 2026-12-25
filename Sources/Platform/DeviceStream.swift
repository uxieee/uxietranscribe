import AVFoundation
import CoreAudio

struct AudioError: Error, CustomStringConvertible {
    let what: String
    let status: OSStatus
    var description: String { "\(what) failed (\(status))" }

    static func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw AudioError(what: what, status: status) }
    }
}

/// The input of one Core Audio device, buffer by buffer, mono, each with the host time of its first sample.
///
/// The audio callback only copies into room reserved beforehand; the buffers are made and handed over on a queue of
/// this stream's own, which may be held up for 10 s without losing anything.
final class DeviceStream: @unchecked Sendable {
    private let device: AudioObjectID
    private var proc: AudioDeviceIOProcID?
    private let ring: AudioRing
    private let queue = DispatchQueue(label: "uxietranscribe.stream", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    private let format: AVAudioFormat
    private let onBuffer: @Sendable (AVAudioPCMBuffer, _ hostTime: UInt64) -> Void

    init(
        device: AudioObjectID, format: AVAudioFormat,
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer, _ hostTime: UInt64) -> Void
    ) throws {
        self.device = device
        self.onBuffer = onBuffer
        let source = format.streamDescription.pointee
        guard source.mFormatID == kAudioFormatLinearPCM, source.mFormatFlags & kAudioFormatFlagIsFloat != 0,
            source.mBitsPerChannel == 32, let mono = AVAudioFormat(standardFormatWithSampleRate: source.mSampleRate, channels: 1)
        else { throw RecorderError.cannotOpen }
        self.format = mono
        let ring = AudioRing(capacity: Int(source.mSampleRate * 10))
        self.ring = ring
        timer = DispatchSource.makeTimerSource(queue: queue)
        // No queue: the block runs on the audio thread itself, which other work can't hold up.
        try AudioError.check(
            AudioDeviceCreateIOProcIDWithBlock(&proc, device, nil) { _, input, time, _, _ in
                Self.copy(input, into: ring, at: time.pointee.mHostTime)
            }, "creating the reader")
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.hand() }
        timer.resume()
        do {
            try AudioError.check(AudioDeviceStart(device, proc), "starting the device")
        } catch {
            close()
            throw error
        }
    }

    /// Samples the callback found no room for.
    var lost: Int { ring.lost }

    /// Hands over what is left. Nothing arrives after this returns.
    func close() {
        guard let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        self.proc = nil
        timer.cancel()
        queue.sync { hand() }
    }

    private func hand() {
        ring.drain { samples, hostTime in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
            buffer.frameLength = AVAudioFrameCount(samples.count)
            buffer.floatChannelData![0].update(from: samples.baseAddress!, count: samples.count)
            onBuffer(buffer, hostTime)
        }
    }

    /// Mixes every channel into one. Runs on the audio thread.
    private static func copy(_ list: UnsafePointer<AudioBufferList>, into ring: AudioRing, at hostTime: UInt64) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, first.mNumberChannels > 0 else { return }
        let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * Int(first.mNumberChannels))
        guard frames > 0 else { return }
        var channels = 0
        for buffer in buffers { channels += Int(buffer.mNumberChannels) }
        ring.write(frames: frames, hostTime: hostTime) { frame in
            var sum: Float = 0
            for buffer in buffers {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let width = Int(buffer.mNumberChannels)
                for channel in 0..<width { sum += data[frame * width + channel] }
            }
            return sum / Float(channels)
        }
    }
}

/// One microphone, read with its own input unit, apart from the one dictation uses.
public final class MicrophoneStream {
    private let stream: DeviceStream
    private let device: AudioDeviceID
    private var listener: AudioObjectPropertyListenerBlock?

    public init(uid: String, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, _ hostTime: UInt64) -> Void) throws {
        guard let device = Microphones.deviceID(uid) else { throw RecorderError.noMicrophone }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat, mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var description = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try AudioError.check(
            AudioObjectGetPropertyData(device, &address, 0, nil, &size, &description), "reading the microphone's format")
        guard let format = AVAudioFormat(streamDescription: &description) else { throw RecorderError.cannotOpen }
        self.device = device
        stream = try DeviceStream(device: device, format: format, onBuffer: onBuffer)
    }

    public func stop() { stream.close() }

    var lost: Int { stream.lost }

    /// Calls `changed` on the main queue when the microphone's rate changes: the stream has to be made again.
    public func watch(_ changed: @escaping @MainActor @Sendable () -> Void) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in MainActor.assumeIsolated(changed) }
        AudioObjectAddPropertyListenerBlock(device, &address, .main, listener)
        self.listener = listener
    }

    deinit {
        guard let listener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectRemovePropertyListenerBlock(device, &address, .main, listener)
    }
}
