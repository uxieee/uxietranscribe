import AVFoundation
import AppKit
import CoreAudio
import Platform
import os

/// `--live-levels`: reads a microphone for 20 seconds in two ways at once, the app's recorder and Apple's
/// AVCaptureSession, and prints how loud each second was in both. If the recorder were at fault, they would differ.
/// `--live-levels <part of a name>` picks the microphone; without one it is the Mac's default.
/// Prints levels only and keeps no sound.
@MainActor enum LiveLevels {
    static func run() async {
        defer { NSApp.terminate(nil) }
        let wanted = CommandLine.arguments.drop { $0 != "--live-levels" }.dropFirst().first
        let standard = AVCaptureDevice.default(for: .audio)?.uniqueID
        guard let microphone = Microphones.all().first(where: { wanted.map($0.name.contains) ?? ($0.uid == standard) }),
            let device = AVCaptureDevice(uniqueID: microphone.uid)
        else {
            print("That microphone isn't connected.")
            return
        }
        print("before: \(state(microphone.uid))")

        let ours = Loudest(channels: 1)
        let recorder = Recorder()
        recorder.onSamples = { samples in ours.add(samples, channel: 0) }

        let other = Other()
        let session = AVCaptureSession()
        let output = AVCaptureAudioDataOutput()
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            print("Apple's route won't open.")
            return
        }
        session.addInput(input)
        session.addOutput(output)
        output.setSampleBufferDelegate(other, queue: DispatchQueue(label: "uxietranscribe.other"))
        await Task.detached { [session = Unchecked(session)] in session.value.startRunning() }.value
        guard (try? recorder.start(microphoneUID: microphone.uid)) != nil else {
            print("The recorder won't open.")
            return
        }
        try? await Task.sleep(for: .seconds(1))
        _ = ours.take()
        _ = other.loudest.take()
        print("second · app's recorder · Apple's route, per channel (loudest, dBFS)")
        for second in 1...20 {
            try? await Task.sleep(for: .seconds(1))
            let a = ours.take(), b = other.loudest.take()
            print("\(second) · \(a.joined(separator: " ")) · \(b.joined(separator: " "))")
            fflush(stdout)
        }
        print("during: \(state(microphone.uid))")
        await recorder.stop()
        await Task.detached { [session = Unchecked(session)] in session.value.stopRunning() }.value
        try? await Task.sleep(for: .milliseconds(500))
        print("after: \(state(microphone.uid))")
        fflush(stdout)
    }

    private struct Unchecked<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    /// The loudest sample since last asked, for each channel.
    private final class Loudest: Sendable {
        private let peaks: OSAllocatedUnfairLock<[Float]>
        init(channels: Int) { peaks = OSAllocatedUnfairLock(initialState: Array(repeating: -1, count: channels)) }
        func add(_ samples: some Sequence<Float>, channel: Int) {
            let loudest = samples.reduce(Float(0)) { max($0, abs($1)) }
            peaks.withLock { p in
                while p.count <= channel { p.append(-1) }
                p[channel] = max(p[channel], loudest)
            }
        }
        func take() -> [String] {
            peaks.withLock { p in
                defer { p = p.map { _ in -1 } }
                return p.map { $0 < 0 ? "no samples" : $0 == 0 ? "-inf" : String(format: "%.0f", 20 * log10($0)) }
            }
        }
    }

    private final class Other: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
        let loudest = Loudest(channels: 1)
        func captureOutput(_ o: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from c: AVCaptureConnection) {
            guard let description = buffer.formatDescription,
                let format = Optional(AVAudioFormat(cmAudioFormatDescription: description)),
                let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(buffer.numSamples))
            else { return }
            pcm.frameLength = AVAudioFrameCount(buffer.numSamples)
            guard
                CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    buffer, at: 0, frameCount: Int32(buffer.numSamples), into: pcm.mutableAudioBufferList) == noErr
            else { return }
            let channels = Int(format.channelCount), step = format.isInterleaved ? channels : 1
            for channel in 0..<channels {
                let offset = format.isInterleaved ? channel : 0, plane = format.isInterleaved ? 0 : channel
                let frames = 0..<Int(pcm.frameLength)
                if let d = pcm.floatChannelData {
                    loudest.add(frames.lazy.map { d[plane][$0 * step + offset] }, channel: channel)
                } else if let d = pcm.int16ChannelData {
                    loudest.add(frames.lazy.map { Float(d[plane][$0 * step + offset]) / 32_768 }, channel: channel)
                } else if let d = pcm.int32ChannelData {
                    loudest.add(frames.lazy.map { Float(d[plane][$0 * step + offset]) / 2_147_483_648 }, channel: channel)
                }
            }
        }
    }

    /// The device's own sample rate and channels, and whether any app has it open.
    static func isOpen(_ uid: String) -> Bool { state(uid).hasSuffix("yes") }

    static func state(_ uid: String) -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        var name = uid as CFString
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let system = AudioObjectID(kAudioObjectSystemObject)
        withUnsafePointer(to: &name) {
            _ = AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        address.mSelector = kAudioDevicePropertyDeviceIsRunningSomewhere
        var isOpen = UInt32(0)
        size = 4
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &isOpen)
        address.mSelector = kAudioDevicePropertyStreamFormat
        address.mScope = kAudioObjectPropertyScopeInput
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, &format)
        return "\(Int(format.mSampleRate)) Hz, \(format.mChannelsPerFrame) channel(s), open in some app: \(isOpen == 1 ? "yes" : "no")"
    }
}
