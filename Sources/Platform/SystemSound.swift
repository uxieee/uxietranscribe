import AVFoundation
import AppKit
import CoreAudio
import os

/// Whether the Mac's sound reaches the app.
public enum Hearing: Sendable {
    case heard
    /// Only this means macOS blocks it.
    case silent
    /// No output device, or the tone or the tap couldn't be made: nothing is known.
    case couldNotTry
}

/// The Mac's sound: every process except this one, through a Core Audio tap. Nothing is muted by it.
///
/// macOS asks for permission the first time. When it is refused nothing fails: the tap just delivers silence.
@MainActor public final class SystemSound {
    public var onBuffer: (@Sendable (AVAudioPCMBuffer, _ hostTime: UInt64) -> Void)?
    private var tap: Tap?

    public init() {}

    public func start() throws {
        guard tap == nil else { return }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [try Self.thisProcess()])
        tap = try Tap(description, onBuffer: onBuffer ?? { _, _ in })
    }

    public func stop() {
        tap?.close()
        tap = nil
    }

    /// Plays a very soft 0.3 s tone and says whether a second, separate tap, on this app only, heard it.
    /// Safe to call while recording: the recording's own tap leaves this app out. The first time, it waits as long as
    /// macOS's question is open, so it is not on the main thread.
    @concurrent public static func canHear() async -> Hearing {
        let tone = OSAllocatedUnfairLock(initialState: false)
        let engine = AVAudioEngine()
        let format = engine.outputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return .couldNotTry }
        nonisolated(unsafe) var phase = 0.0
        let step = 2 * Double.pi * 440 / format.sampleRate
        let source = AVAudioSourceNode(format: format) { @Sendable _, _, frames, list in
            let isOn = tone.withLock { $0 }
            let buffers = UnsafeMutableAudioBufferListPointer(list)
            for i in 0..<Int(frames) {
                let sample = isOn ? Float(sin(phase)) * 0.003 : 0
                phase += step
                for buffer in buffers {
                    let samples = buffer.mData!.assumingMemoryBound(to: Float.self)
                    for channel in 0..<Int(buffer.mNumberChannels) {
                        samples[i * Int(buffer.mNumberChannels) + channel] = sample
                    }
                }
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        // This app only has a process object, which the tap needs, once it plays something.
        guard (try? engine.start()) != nil else { return .couldNotTry }
        defer { engine.stop() }

        let loudest = OSAllocatedUnfairLock(initialState: Float(0))
        guard let own = try? thisProcess(),
            let tap = try? Tap(
                CATapDescription(stereoMixdownOfProcesses: [own]),
                onBuffer: { buffer, _ in
                    let peak = TrackStats.peak(of: buffer)
                    loudest.withLock { $0 = max($0, peak) }
                })
        else { return .couldNotTry }
        defer { tap.close() }
        try? await Task.sleep(for: .milliseconds(100))
        tone.withLock { $0 = true }
        try? await Task.sleep(for: .milliseconds(300))
        tone.withLock { $0 = false }
        try? await Task.sleep(for: .milliseconds(200))
        // Refused means exact zeros; the tone is far above this.
        return loudest.withLock { $0 } > 0.000_1 ? .heard : .silent
    }

    /// The same tap as `start`, made away from the main thread: the first time it waits for macOS's question.
    @concurrent static func tap(_ sound: @escaping SideSound) async throws -> any SideInput {
        // Core Audio knows this app only once it has used audio, and the tap has to leave it out.
        var warmUp: AVAudioEngine?
        if (try? thisProcess()) == nil {
            let engine = AVAudioEngine()
            _ = engine.mainMixerNode
            try engine.start()
            warmUp = engine
        }
        defer { warmUp?.stop() }
        let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [try thisProcess()])
        return try Tap(description) { sound($0, AVAudioTime.seconds(forHostTime: $1)) }
    }

    /// Calls `changed` on the main queue when the Mac's sound goes to another device, for as long as the app runs.
    static func watchOutput(_ changed: @escaping @MainActor @Sendable () -> Void) {
        var address = property(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { _, _ in
            MainActor.assumeIsolated(changed)
        }
    }

    /// Another app has its sound running.
    nonisolated static func othersArePlaying() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = property(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        func number(_ process: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32 {
            var address = property(selector)
            var value: Int32 = 0
            var size = UInt32(MemoryLayout<Int32>.size)
            return AudioObjectGetPropertyData(process, &address, 0, nil, &size, &value) == noErr ? value : 0
        }
        return processes.contains {
            number($0, kAudioProcessPropertyPID) != getpid() && number($0, kAudioProcessPropertyIsRunningOutput) != 0
        }
    }

    nonisolated private static func property(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    public static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }

    /// Core Audio's object for this app, which tap descriptions name processes by.
    nonisolated private static func thisProcess() throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        try AudioError.check(
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object),
            "finding this app's audio object")
        // Unknown until the app has used audio. A tap that can't leave this app out would record its own sounds.
        guard object != kAudioObjectUnknown else { throw AudioError(what: "finding this app's audio object", status: -1) }
        return object
    }

    /// A private tap inside a private aggregate device, which is what can be read. `close` destroys both.
    private final class Tap: SideInput, @unchecked Sendable {
        var changed: (@MainActor () -> Void)?
        var lost: Int { stream?.lost ?? lostBeforeClosing }
        private var lostBeforeClosing = 0
        private var tap = AudioObjectID(kAudioObjectUnknown)
        private var device = AudioObjectID(kAudioObjectUnknown)
        private var stream: DeviceStream?

        init(_ description: CATapDescription, onBuffer: @escaping @Sendable (AVAudioPCMBuffer, UInt64) -> Void) throws {
            description.name = "uxietranscribe"
            description.isPrivate = true
            description.muteBehavior = .unmuted
            try AudioError.check(AudioHardwareCreateProcessTap(description, &tap), "creating the tap")
            do {
                var address = AudioObjectPropertyAddress(
                    mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
                    mElement: kAudioObjectPropertyElementMain)
                var basic = AudioStreamBasicDescription()
                var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                try AudioError.check(
                    AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &basic), "reading the tap's format")
                guard let format = AVAudioFormat(streamDescription: &basic) else { throw RecorderError.cannotOpen }
                let aggregate: [String: Any] = [
                    kAudioAggregateDeviceUIDKey: UUID().uuidString,
                    kAudioAggregateDeviceNameKey: "uxietranscribe",
                    kAudioAggregateDeviceIsPrivateKey: true,
                    kAudioAggregateDeviceTapListKey: [
                        [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
                    ],
                ]
                try AudioError.check(
                    AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device), "creating the device")
                stream = try DeviceStream(device: device, format: format, onBuffer: onBuffer)
            } catch {
                close()
                throw error
            }
        }

        func close() {
            stream?.close()
            lostBeforeClosing = stream?.lost ?? lostBeforeClosing
            stream = nil
            if device != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(device) }
            if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            device = AudioObjectID(kAudioObjectUnknown)
            tap = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
