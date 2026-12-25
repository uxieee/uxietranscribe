import AVFoundation
import Contracts
import os

enum RecorderError: Error { case noMicrophone, cannotOpen }

/// Where the sound comes from. The real one is `HardwareInput`; tests use a fake.
@MainActor protocol AudioInput: AnyObject {
    /// Called on any thread.
    var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)? { get set }
    var onConfigurationChange: (() -> Void)? { get set }
    /// Gets everything ready without opening the microphone, so `open` is quicker.
    func prepare(_ microphone: Microphone)
    /// Returns at once and does its slow work off the main thread. Everything asked for later, `close` above all,
    /// must take effect after this, however quickly it follows. Calls `failed` later if it won't open.
    func open(_ microphone: Microphone, failed: @escaping @MainActor @Sendable () -> Void)
    /// Returns once sound captured up to now has been delivered.
    func waitForNextBuffer() async
    /// Closes the microphone and stays ready for the next time.
    func close()
    /// Closes the microphone and starts afresh next time. For one that is lost or stuck.
    func discard()
}

/// Records into memory only: samples go straight to `onSamples` and are never written anywhere.
/// The microphone is open only between `start` and `stop`.
///
/// `start` returns at once and the microphone opens in the background. If that fails, or no sound arrives
/// in time, `onInterrupted` is called.
@MainActor public final class Recorder: Recording {
    public var onSamples: (@Sendable ([Float]) -> Void)?
    public var onInterrupted: (() -> Void)?

    private let input: any AudioInput
    private let openingLimit: Duration
    private let resolve: (String?) -> Microphone?
    private let another: (String) -> Microphone?
    private let access: () -> AVAuthorizationStatus
    /// A microphone was asked to be made ready while it wasn't allowed.
    private var wasRefused = false
    /// The last microphone that was given up on.
    private var givenUp: String?
    /// The choice to make ready once the recording ends: it was asked for while one ran.
    private var wantsPreparing: String??
    private let queue = DispatchQueue(label: "uxietranscribe.recorder", qos: .userInteractive)
    /// The microphone in use. Nil when there is no recording, or it was lost.
    private var current: Microphone?
    /// How often the microphone has been reopened in this recording because it changed.
    private var reopenings = 0
    /// A microphone that changes each time it opens would go on forever.
    private static let mostReopenings = 5
    /// Goes up with every opening, so work left over from an earlier one can't touch a newer one.
    private var opening = 0
    private var converter: SampleConverter?
    /// Delivers what is left in the converter. Set until the recording is stopped.
    private var finish: (() async -> Void)?

    /// Working microphones took at most 0.33 s; a sleeping iPhone took 4 s.
    public convenience init(microphoneName: @escaping @MainActor () -> String? = { nil }) {
        self.init(
            input: HardwareInput(), openingLimit: .seconds(2),
            resolve: { uid in MainActor.assumeIsolated { Microphones.resolve(uid, name: microphoneName()) } },
            another: { Microphones.another(than: $0) },
            access: { MainActor.assumeIsolated { Permissions.microphone() } })
    }

    init(
        input: any AudioInput, openingLimit: Duration, resolve: @escaping (String?) -> Microphone?,
        another: @escaping (String) -> Microphone? = { _ in nil },
        access: @escaping () -> AVAuthorizationStatus = { .authorized }
    ) {
        self.input = input
        self.openingLimit = openingLimit
        self.resolve = resolve
        self.another = another
        self.access = access
        input.onConfigurationChange = { [weak self] in self?.configurationChanged() }
    }

    /// Makes the next start quicker. Call at launch, when another microphone is chosen and once access is given.
    /// Doesn't open it. Without access it does nothing: setting a microphone up makes macOS ask for it, which is
    /// for setup to do, after it has said why.
    public func prepare(microphoneUID: String?) {
        guard access() == .authorized else { return wasRefused = true }
        guard current == nil else { return wantsPreparing = .some(microphoneUID) }
        // Nothing from before access was given is used.
        if wasRefused {
            wasRefused = false
            input.discard()
        }
        guard let microphone = resolve(microphoneUID) else { return }
        input.prepare(microphone)
    }

    public func start(microphoneUID: String?) throws -> String {
        try start(resolve(microphoneUID))
    }

    public func startAnother() throws -> String {
        try start(givenUp.flatMap(another))
    }

    private func start(_ microphone: Microphone?) throws -> String {
        guard let microphone else { throw RecorderError.noMicrophone }
        let converter = SampleConverter(deliver: onSamples ?? { _ in })
        finish = { [queue] in
            await withCheckedContinuation { done in
                queue.async {
                    converter.finish()
                    done.resume()
                }
            }
        }
        reopenings = 0
        open(microphone, into: converter)
        return microphone.name
    }

    public func stop() async {
        guard let finish else { return }
        self.finish = nil
        if current != nil {
            let stopping = opening
            await input.waitForNextBuffer()
            if opening == stopping {
                current = nil
                input.onBuffer = nil
                input.close()
            }
        }
        await finish()
        if current == nil, let uid = wantsPreparing {
            wantsPreparing = nil
            prepare(microphoneUID: uid)
        }
    }

    private func open(_ microphone: Microphone, into converter: SampleConverter) {
        let heard = OSAllocatedUnfairLock(initialState: false)
        input.onBuffer = { [queue] buffer in
            heard.withLock { $0 = true }
            // The buffer is handed over whole and never touched again by the sender.
            nonisolated(unsafe) let buffer = buffer
            queue.async { converter.append(buffer) }
        }
        current = microphone
        self.converter = converter
        opening += 1
        let this = opening
        // Straight away, not in a Task: a stop could overtake a Task and leave the microphone open.
        input.open(microphone) { [weak self] in self?.lost(this) }
        Task {
            try? await Task.sleep(for: openingLimit)
            if !heard.withLock({ $0 }) { lost(this) }
        }
    }

    private func lost(_ which: Int) {
        guard which == opening, let lost = current else { return }
        givenUp = lost.uid
        current = nil
        input.onBuffer = nil
        input.discard()
        // While stopping there is nothing left to interrupt.
        if finish != nil { onInterrupted?() }
    }

    private func configurationChanged() {
        // Never reopen while stopping: the stop would miss the new opening and leave the microphone open.
        guard finish != nil, let microphone = current, let converter else { return }
        // Still connected: only its format changed, so carry on with the same one.
        if reopenings < Self.mostReopenings, resolve(microphone.uid)?.uid == microphone.uid {
            reopenings += 1
            open(microphone, into: converter)
        } else {
            lost(opening)
        }
    }
}

/// Turns whatever a device sends into mono at one rate, 16 kHz for dictation. Used from one queue only.
final class SampleConverter: @unchecked Sendable {
    private let output: AVAudioFormat

    private let deliver: @Sendable ([Float]) -> Void
    private var converter: AVAudioConverter?

    init(rate: Double = 16_000, deliver: @escaping @Sendable ([Float]) -> Void) {
        output = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        self.deliver = deliver
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0, let mono = Self.mono(buffer) else { return }
        if converter?.inputFormat != mono.format {
            finish()
            converter = AVAudioConverter(from: mono.format, to: output)
        }
        convert(mono)
    }

    /// Delivers the last few samples the converter is holding back.
    func finish() {
        convert(nil)
        converter = nil
    }

    private func convert(_ buffer: AVAudioPCMBuffer?) {
        guard let converter else { return }
        let frames = Double(buffer?.frameLength ?? 0) * output.sampleRate / converter.inputFormat.sampleRate
        nonisolated(unsafe) var pending = buffer
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(frames) + 1024) else { return }
            let status = converter.convert(to: out, error: nil) { _, status in
                defer { pending = nil }
                status.pointee = pending != nil ? .haveData : buffer == nil ? .endOfStream : .noDataNow
                return pending
            }
            if out.frameLength > 0, let samples = out.floatChannelData?[0] {
                deliver(Array(UnsafeBufferPointer(start: samples, count: Int(out.frameLength))))
            }
            guard status == .haveData else { return }
        }
    }

    /// The average of all channels.
    private static func mono(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let source = buffer.floatChannelData,
            let format = AVAudioFormat(standardFormatWithSampleRate: buffer.format.sampleRate, channels: 1),
            let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
            let target = mono.floatChannelData?[0]
        else { return nil }
        mono.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        let isInterleaved = buffer.format.isInterleaved
        for i in 0..<Int(buffer.frameLength) {
            var sum: Float = 0
            for c in 0..<channels { sum += isInterleaved ? source[0][i * channels + c] : source[c][i] }
            target[i] = sum / Float(channels)
        }
        return mono
    }
}
