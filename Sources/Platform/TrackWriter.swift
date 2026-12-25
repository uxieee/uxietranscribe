import AVFoundation
import CoreMedia
import os

/// Where the next piece of sound goes in a track, so that it sits at its own time.
struct Timeline {
    static let rate = 48_000.0
    /// Less than this off is left as it is: correcting it would be heard.
    private static let tolerated = Int(rate / 50)

    /// Samples in the track so far.
    private(set) var written = 0

    /// For `count` samples heard `time` seconds after the start: how much silence goes before them,
    /// and how many of them to drop because the track is already there.
    mutating func place(at time: Double, count: Int) -> (silence: Int, skip: Int) {
        let behind = Int((time * Self.rate).rounded()) - written
        let silence = behind > Self.tolerated ? behind : 0
        let skip = behind < -Self.tolerated ? min(-behind, count) : 0
        written += silence + count - skip
        return (silence, skip)
    }
}

/// One side of a meeting, written to disk as it arrives: AAC, mono, 48 kHz, in fragments of 5 s, so a file that was
/// never closed still opens. Gaps become silence, and a clock that runs fast or slow is corrected.
final class TrackWriter: @unchecked Sendable {
    private static let fragment = 5.0
    private let log = Logger(subsystem: "com.xanderroque.uxietranscribe", category: "meeting")

    private let queue = DispatchQueue(label: "uxietranscribe.track", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.SampleBufferReceiver
    private let format: CMAudioFormatDescription
    private let startedAt: Double
    // Everything below is used on the queue only.
    private var timeline = Timeline()
    private var converter: SampleConverter!
    private let converted = OSAllocatedUnfairLock(initialState: [Float]())
    private var isLeftOut = false
    private var isClosed = false
    /// How much the sound is turned down for now, so that it is never cut off.
    private var gain: Float = 1
    private let lost = OSAllocatedUnfairLock(initialState: 0)
    private let failed = OSAllocatedUnfairLock(initialState: false)
    private let onFailure: (@Sendable () -> Void)?
    private let url: URL
    private var isBroken = false

    /// Sound stopped reaching the file.
    var hasFailed: Bool { failed.withLock { $0 } }

    /// Gaps of more than 50 ms in what arrived, filled with silence.
    var gaps: Int { lost.withLock { $0 } }

    /// `startedAt` is the host time, in seconds, that is the start of the track. Both sides of a meeting share it.
    /// `onFailure` is called once, on any thread, if the file can no longer be written.
    init(url: URL, startedAt: Double, onFailure: (@Sendable () -> Void)? = nil) throws {
        self.url = url
        self.onFailure = onFailure
        self.startedAt = startedAt
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: Self.fragment, preferredTimescale: 600)
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Timeline.rate, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000,
            ])
        input.expectsMediaDataInRealTime = true
        receiver = writer.inputReceiver(for: input)
        format = AVAudioFormat(standardFormatWithSampleRate: Timeline.rate, channels: 1)!.formatDescription
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        converter = SampleConverter(rate: Timeline.rate) { [converted] samples in converted.withLock { $0 += samples } }
    }

    /// `time` is the host time of the buffer's first sample, in seconds. The buffer must not change afterwards.
    func append(_ buffer: AVAudioPCMBuffer, at time: Double) {
        nonisolated(unsafe) let buffer = buffer
        queue.async { [self] in
            guard !isClosed else { return }
            converter.append(buffer)
            let samples = converted.withLock { samples in
                defer { samples = [] }
                return samples
            }
            place(samples, at: time - startedAt)
        }
    }

    /// While on, silence is written instead of what arrives.
    func leaveOut(_ on: Bool) {
        queue.async { [self] in isLeftOut = on }
    }

    /// For tests: the disk is slow.
    func stall(seconds: Double) {
        queue.async { usleep(useconds_t(seconds * 1_000_000)) }
    }

    /// For tests: nothing can be written from here on, as on a full disk.
    func breakDisk() {
        queue.async { [self] in isBroken = true }
    }

    /// Returns once everything appended so far is with the file writer.
    func flush() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    /// Closes the file and says how long the track is, in seconds: never longer than what the file holds.
    func finish() async -> Double {
        let length = await withCheckedContinuation { done in
            queue.async { [self] in
                guard !isClosed else { return done.resume(returning: Double(timeline.written) / Timeline.rate) }
                converter.finish()
                let rest = converted.withLock { $0 }
                if !rest.isEmpty { place(rest, at: Double(timeline.written) / Timeline.rate) }
                isClosed = true
                if writer.status == .writing { receiver.finish() } else { fail("The writer had stopped.") }
                done.resume(returning: Double(timeline.written) / Timeline.rate)
            }
        }
        if writer.status == .writing { await writer.finishWriting() }
        if writer.status != .completed { fail("The file couldn't be closed.") }
        guard hasFailed else { return length }
        let file = try? AVAudioFile(forReading: url)
        return file.map { Double($0.length) / $0.processingFormat.sampleRate } ?? 0
    }

    private func place(_ samples: [Float], at time: Double) {
        guard !samples.isEmpty, !hasFailed else { return }
        let before = timeline.written
        var (silence, skip) = timeline.place(at: time, count: samples.count)
        if before > 0, silence > Int(Timeline.rate / 20) { lost.withLock { $0 += 1 } }
        var position = before
        // A second at a time: a gap can be hours long, after sleep.
        while silence > 0 {
            let count = min(silence, Int(Timeline.rate))
            write([Float](repeating: 0, count: count), at: position)
            position += count
            silence -= count
        }
        let kept = Array(samples.dropFirst(skip))
        if !kept.isEmpty { write(isLeftOut ? [Float](repeating: 0, count: kept.count) : turnedDown(kept), at: position) }
    }

    /// Sound near or above full scale, which the Mac's own sound can be, is turned down at once and comes back slowly.
    private func turnedDown(_ samples: [Float]) -> [Float] {
        let peak = samples.reduce(0) { max($0, abs($1)) }
        // Under full scale, as the AAC encoder overshoots by up to 17% on a few samples at any level.
        let most: Float = peak > 0.84 ? 0.84 / peak : 1
        // Back to full in about 5 s.
        gain = min(most, gain + Float(Double(samples.count) / Timeline.rate) / 5)
        return gain < 1 ? samples.map { $0 * gain } : samples
    }

    private func fail(_ why: String) {
        guard failed.withLock({ old in defer { old = true }; return !old }) else { return }
        log.error("Sound couldn't be written: \(why, privacy: .public)")
        onFailure?()
    }

    private func write(_ samples: [Float], at position: Int) {
        guard !hasFailed else { return }
        if isBroken { return fail("Told to by a test.") }
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: bytes, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { return }
        _ = samples.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count,
            presentationTimeStamp: CMTime(value: CMTimeValue(position), timescale: CMTimeScale(Timeline.rate)),
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample else { return }
        nonisolated(unsafe) let ready = sample
        // The writer says "not now" when it is fed faster than it encodes. This queue is the only thing that waits.
        do {
            for _ in 0..<30_000 {
                if try receiver.appendImmediately(CMReadySampleBuffer(unsafeBuffer: ready)) { return }
                usleep(1_000)
            }
            fail("The writer took no sound for 30 seconds.")
        } catch {
            fail(error.localizedDescription)
        }
    }
}
