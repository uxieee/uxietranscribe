import AVFoundation
import AudioToolbox
import os

/// The real microphone, through CoreAudio's own input unit (AUHAL).
///
/// Not AVAudioEngine: that combines the microphone with the speakers in a temporary device and reports a
/// configuration change after every stop, which undid the preparation and made some starts fail.
@MainActor final class HardwareInput: AudioInput {
    var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    var onConfigurationChange: (() -> Void)?
    private var session: InputSession?

    func prepare(_ microphone: Microphone) { session(for: microphone).prepare() }

    func open(_ microphone: Microphone, failed: @escaping @MainActor @Sendable () -> Void) {
        session(for: microphone).open(deliver: onBuffer ?? { _ in }) {
            DispatchQueue.main.async { MainActor.assumeIsolated { failed() } }
        }
    }

    func waitForNextBuffer() async {
        guard let session else { return }
        let before = session.buffersSeen
        // Normally about 10 ms. The limit is for a microphone that has stopped sending.
        for _ in 0..<50 where session.buffersSeen == before {
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    func close() { session?.close() }

    func discard() {
        session?.close()
        session = nil
    }

    private func session(for microphone: Microphone) -> InputSession {
        if let session, session.microphone == microphone { return session }
        discard()
        let session = InputSession(microphone) { [weak self] session in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.session === session else { return }
                    self.onConfigurationChange?()
                }
            }
        }
        self.session = session
        return session
    }
}

/// One microphone, kept ready between recordings but closed.
/// Everything slow happens on a queue of its own, so one stuck microphone never blocks another.
/// `open` and `close` join that queue before they return, so they always happen in the order they were asked for:
/// one that is closed while still opening closes as soon as it has opened.
private final class InputSession: @unchecked Sendable {
    let microphone: Microphone
    private let onChange: @Sendable (InputSession) -> Void
    private let queue = DispatchQueue(label: "uxietranscribe.microphone", qos: .userInteractive)

    private struct Shared {
        var deliver: (@Sendable (AVAudioPCMBuffer) -> Void)?
        var buffersSeen = 0
    }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    var buffersSeen: Int { shared.withLock { $0.buffersSeen } }

    // Used only on `queue`.
    private var unit: InputUnit?
    /// Which unit is the current one, so a late report about an older one is ignored.
    private var made = 0

    init(_ microphone: Microphone, onChange: @escaping @Sendable (InputSession) -> Void) {
        self.microphone = microphone
        self.onChange = onChange
    }

    func prepare() {
        queue.async { [self] in if unit == nil { unit = try? build() } }
    }

    func open(deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void, failed: @escaping @Sendable () -> Void) {
        shared.withLock { $0.deliver = deliver }
        queue.async { [self] in
            do { try start() } catch { failed() }
        }
    }

    func close() {
        shared.withLock { $0.deliver = nil }
        queue.async { [self] in unit?.stop() }
    }

    private func start() throws {
        if let ready = unit {
            if (try? ready.start()) != nil { return }
            // What was prepared may be out of date, so try once more from the beginning.
            unit = nil
        }
        let fresh = try build()
        unit = fresh
        try fresh.start()
    }

    private func build() throws -> InputUnit {
        guard let device = Microphones.deviceID(microphone.uid) else { throw RecorderError.noMicrophone }
        made += 1
        let this = made
        return try InputUnit(device: device, changesOn: queue) { [weak self] buffer in
            guard let self, let deliver = shared.withLock({ $0.deliver }) else { return }
            deliver(buffer)
            shared.withLock { $0.buffersSeen += 1 }
        } changed: { [weak self] in
            // One change is often reported more than once.
            guard let self, made == this, unit != nil else { return }
            // Its format or connection is no longer what the unit was made for.
            unit = nil
            onChange(self)
        }
    }
}

/// A CoreAudio input unit set up for one device. Setting it up doesn't open the microphone; starting it does.
private final class InputUnit: @unchecked Sendable {
    private let unit: AudioUnit
    private let device: AudioDeviceID
    private let format: AVAudioFormat
    private let deliver: @Sendable (AVAudioPCMBuffer) -> Void
    private let queue: DispatchQueue
    private var listener: AudioObjectPropertyListenerBlock?

    private static let watched: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
        (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput),
    ]

    init(
        device: AudioDeviceID, changesOn queue: DispatchQueue, deliver: @escaping @Sendable (AVAudioPCMBuffer) -> Void,
        changed: @escaping @Sendable () -> Void
    ) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
            AudioComponentInstanceNew(component, &made) == noErr, let unit = made
        else { throw RecorderError.cannotOpen }

        do {
            // Bus 1 is the microphone, bus 0 the speakers.
            try Self.set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1))
            try Self.set(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0))
            try Self.set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, device)

            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(
                AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size))
            // The unit can't change the sample rate, so keep the microphone's. Two channels are plenty for speech.
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                let format = AVAudioFormat(
                    standardFormatWithSampleRate: hardware.mSampleRate, channels: min(hardware.mChannelsPerFrame, 2))
            else { throw RecorderError.cannotOpen }
            try Self.set(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format.streamDescription.pointee)
            self.format = format
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        self.unit = unit
        self.device = device
        self.deliver = deliver
        self.queue = queue

        let callback = AURenderCallbackStruct(
            inputProc: { context, flags, time, _, frames, _ in
                Unmanaged<InputUnit>.fromOpaque(context).takeUnretainedValue().receive(flags, time, frames)
            }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.set(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, callback)
        try Self.check(AudioUnitInitialize(unit))

        let listener: AudioObjectPropertyListenerBlock = { _, _ in changed() }
        self.listener = listener
        for (selector, scope) in Self.watched {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(device, &address, queue, listener)
        }
    }

    deinit {
        if let listener {
            for (selector, scope) in Self.watched {
                var address = AudioObjectPropertyAddress(
                    mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
                AudioObjectRemovePropertyListenerBlock(device, &address, queue, listener)
            }
        }
        // Stopping waits for a callback that is still running, so it can't outlive this object.
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    func start() throws { try Self.check(AudioOutputUnitStart(unit)) }
    func stop() { AudioOutputUnitStop(unit) }

    /// Runs on the audio thread.
    private func receive(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>, _ frames: UInt32
    ) -> OSStatus {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return noErr }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, time, 1, frames, buffer.mutableAudioBufferList)
        if status == noErr { deliver(buffer) }
        return status
    }

    private static func set<T: BitwiseCopyable>(
        _ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: AudioUnitElement, _ value: T
    ) throws {
        var value = value
        try check(AudioUnitSetProperty(unit, property, scope, bus, &value, UInt32(MemoryLayout<T>.size)))
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw RecorderError.cannotOpen }
    }
}
