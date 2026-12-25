import AVFoundation
import Testing
import os

@testable import Platform

/// A tenth of a second of a tone, as a device would send it.
private func tone(rate: Double = 48_000, channels: AVAudioChannelCount = 1, seconds: Double = 0.1) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels)!
    let frames = AVAudioFrameCount(rate * seconds)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for c in 0..<Int(channels) {
        for i in 0..<Int(frames) { buffer.floatChannelData![c][i] = Float(sin(Double(i) * 2 * .pi * 440 / rate)) * 0.3 }
    }
    return buffer
}

/// Everything in the file, mono.
private func samples(of url: URL) throws -> (samples: [Float], rate: Double) {
    let file = try AVAudioFile(forReading: url)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    return (Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))), file.processingFormat.sampleRate)
}

/// When the first sound after `from` is heard, in seconds into the file. Reads only a stretch around it, so a long
/// file can be asked.
private func onset(in url: URL, after from: Double, within: Double = 10) throws -> Double? {
    let file = try AVAudioFile(forReading: url)
    let rate = file.processingFormat.sampleRate
    file.framePosition = AVAudioFramePosition(from * rate)
    let count = min(AVAudioFrameCount(within * rate), AVAudioFrameCount(max(0, file.length - file.framePosition)))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(count, 1)))
    try file.read(into: buffer, frameCount: count)
    let heard = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
    return heard.firstIndex { abs($0) > 0.1 }.map { from + Double($0) / rate }
}

private func silence(seconds: Double = 0.1) -> AVAudioPCMBuffer {
    let buffer = tone(seconds: seconds)
    memset(buffer.floatChannelData![0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
    return buffer
}

/// The loudest sample between two times.
private func loudest(_ track: (samples: [Float], rate: Double), from: Double, to: Double) -> Float {
    let a = min(Int(from * track.rate), track.samples.count), b = min(Int(to * track.rate), track.samples.count)
    return track.samples[a..<b].reduce(0) { max($0, abs($1)) }
}

@Suite struct TimelineTests {
    /// 2 hours of tenths of a second from a device whose clock is off by 100 parts in a million.
    @Test(arguments: [1.000_1, 0.999_9]) func theTimelineCorrectsASlowClock(clock: Double) {
        var line = Timeline()
        var end = 0.0
        for i in 0..<72_000 {
            let time = Double(i) * 0.1 * clock
            _ = line.place(at: time, count: 4_800)
            end = time + 0.1
        }
        #expect(abs(Double(line.written) / 48_000 - end) < 0.2)
    }

    @Test func aGapIsFilledAndAnOverlapIsCut() {
        var line = Timeline()
        #expect(line.place(at: 0, count: 4_800) == (0, 0))
        #expect(line.place(at: 0.6, count: 4_800) == (24_000, 0))
        #expect(line.place(at: 0.65, count: 4_800) == (0, 2_400))
        // 10 ms off is not worth a click in the sound.
        #expect(line.place(at: 0.76, count: 4_800) == (0, 0))
        #expect(line.written == 40_800)
    }
}

@Suite struct TrackWriterTests {
    private let folder: URL

    init() throws {
        folder = URL.temporaryDirectory.appending(path: "uxie-track-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// What a crash or a power cut leaves: never closed, and with its end missing.
    @Test func aFileCutOffMidwayStillOpens() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov"), crashed = folder.appending(path: "crashed.mov")
        let writer = try TrackWriter(url: url, startedAt: 1_000)
        for i in 0..<300 { writer.append(tone(), at: 1_000 + Double(i) * 0.1) }
        await writer.flush()
        var bytes = try Data(contentsOf: url)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(100))
            let now = try Data(contentsOf: url)
            if now.count == bytes.count, !now.isEmpty { break }
            bytes = now
        }
        try bytes.dropLast(3_000).write(to: crashed)

        let found = try samples(of: crashed)
        let seconds = Double(found.samples.count) / found.rate
        // 30 s of sound had been handed over when the file was cut.
        let missing = 30 - seconds
        print("cut off: \(String(format: "%.1f", missing)) s missing of 30, counted from the cut (limit 10)")
        #expect(missing <= 10, "\(missing) s are missing")
        #expect(loudest(found, from: 1, to: 19) > 0.2)
        _ = await writer.finish()
    }

    /// A full disk, say. It is told once, and the length given is what the file holds.
    @Test func aFileThatCanNoLongerBeWrittenSaysSo() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov")
        let told = OSAllocatedUnfairLock(initialState: 0)
        let writer = try TrackWriter(url: url, startedAt: 0) { told.withLock { $0 += 1 } }
        for i in 0..<120 { writer.append(tone(), at: Double(i) * 0.1) }
        writer.breakDisk()
        for i in 120..<200 { writer.append(tone(), at: Double(i) * 0.1) }
        let seconds = await writer.finish()
        #expect(told.withLock { $0 } == 1 && writer.hasFailed)
        let track = try samples(of: url)
        #expect(abs(seconds - Double(track.samples.count) / track.rate) < 0.1)
        #expect(seconds > 9 && seconds < 12.5, "\(seconds) s")
    }

    @Test func aGapBecomesSilence() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "them.mov")
        let writer = try TrackWriter(url: url, startedAt: 50)
        for i in 0..<10 { writer.append(tone(), at: 50 + Double(i) * 0.1) }
        for i in 30..<40 { writer.append(tone(), at: 50 + Double(i) * 0.1) }
        let seconds = await writer.finish()
        #expect(abs(seconds - 4) < 0.05)
        let track = try samples(of: url)
        #expect(abs(Double(track.samples.count) / track.rate - 4) < 0.1)
        #expect(loudest(track, from: 0.2, to: 0.8) > 0.2)
        #expect(loudest(track, from: 1.2, to: 2.8) < 0.01)
        #expect(loudest(track, from: 3.2, to: 3.8) > 0.2)
        // A hole the file writer closed up would bring the later sound forward.
        let back = try #require(try onset(in: url, after: 2))
        #expect(abs(back - 3) < 0.05, "heard again at \(back) s")
    }

    @Test func aLongGapKeepsItsLength() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "them.mov")
        let writer = try TrackWriter(url: url, startedAt: 0)
        writer.append(tone(), at: 0)
        writer.append(tone(), at: 600)
        #expect(abs(await writer.finish() - 600.1) < 0.05)
        let back = try #require(try onset(in: url, after: 595))
        #expect(abs(back - 600) < 0.05, "heard again at \(back) s")
    }

    /// 10 minutes from a device whose clock is off by 1,000 parts in a million: 0.6 s if nothing corrected it. The
    /// plan's 100 parts over 2 hours takes 8 minutes to write; `theTimelineCorrectsASlowClock` covers those numbers.
    @Test(arguments: [1.001, 0.999]) func aSlowClockIsCorrected(clock: Double) async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov")
        let writer = try TrackWriter(url: url, startedAt: 0)
        let quiet = silence(), mark = tone()
        for i in 0..<5_999 { writer.append(quiet, at: Double(i) * 0.1 * clock) }
        let at = 5_999 * 0.1 * clock
        writer.append(mark, at: at)
        _ = await writer.finish()
        let heard = try #require(try onset(in: url, after: 595))
        #expect(abs(heard - at) < 0.2, "the last sound is at \(heard) s, \(at) s after the start")
    }

    /// Both tracks begin at the same time, so one whose device woke late begins with silence.
    @Test func aSideThatBeginsLateBeginsWithSilence() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov")
        let writer = try TrackWriter(url: url, startedAt: 10)
        for i in 0..<10 { writer.append(tone(), at: 11 + Double(i) * 0.1) }
        #expect(abs(await writer.finish() - 2) < 0.05)
        let track = try samples(of: url)
        #expect(loudest(track, from: 0, to: 0.8) < 0.01)
        #expect(loudest(track, from: 1.2, to: 1.8) > 0.2)
    }

    @Test func aNewSampleRateContinues() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov")
        let writer = try TrackWriter(url: url, startedAt: 0)
        for i in 0..<10 { writer.append(tone(), at: Double(i) * 0.1) }
        for i in 10..<20 { writer.append(tone(rate: 24_000), at: Double(i) * 0.1) }
        for i in 20..<30 { writer.append(tone(rate: 44_100, channels: 2), at: Double(i) * 0.1) }
        #expect(abs(await writer.finish() - 3) < 0.05)
        let track = try samples(of: url)
        #expect(track.rate == 48_000)
        #expect(loudest(track, from: 1.2, to: 1.8) > 0.2)
        #expect(loudest(track, from: 2.2, to: 2.8) > 0.2)
    }

    /// While dictating.
    @Test func leftOutSoundIsSilentInTheFile() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov")
        let writer = try TrackWriter(url: url, startedAt: 0)
        for i in 0..<30 {
            if i == 10 { writer.leaveOut(true) }
            if i == 20 { writer.leaveOut(false) }
            writer.append(tone(), at: Double(i) * 0.1)
        }
        #expect(abs(await writer.finish() - 3) < 0.05)
        let track = try samples(of: url)
        #expect(loudest(track, from: 0.2, to: 0.8) > 0.2)
        #expect(loudest(track, from: 1.2, to: 1.8) < 0.01)
        #expect(loudest(track, from: 2.2, to: 2.8) > 0.2)
    }

    /// The Mac's sound can peak above full scale (+3 dB seen). It is made quieter, never cut off flat.
    @Test func loudSoundIsNotDistorted() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "them.mov")
        let writer = try TrackWriter(url: url, startedAt: 0)
        for i in 0..<20 {
            let loud = tone()
            for n in 0..<Int(loud.frameLength) { loud.floatChannelData![0][n] *= 1.41 / 0.3 }
            writer.append(loud, at: Double(i) * 0.1)
        }
        _ = await writer.finish()
        let track = try samples(of: url)
        let middle = track.samples[24_000..<72_000]
        let peak = middle.reduce(0) { max($0, abs($1)) }
        #expect(peak <= 1, "peaks at \(peak)")
        #expect(peak > 0.8, "made needlessly quiet: \(peak)")
        // A sine spends a fifth of its time near its peak; one cut off flat at 1, about half.
        let near = Double(middle.filter { abs($0) > 0.95 * peak }.count) / Double(middle.count)
        #expect(near < 0.3, "\(near) of the time at the peak")
    }

    /// Writing that stalls for 3 s loses no sound.
    @Test func aSlowDiskLosesNothing() async throws {
        defer { cleanUp() }
        let url = folder.appending(path: "me.mov")
        let writer = try TrackWriter(url: url, startedAt: 0)
        writer.stall(seconds: 3)
        for i in 0..<50 { writer.append(tone(), at: Double(i) * 0.1) }
        #expect(abs(await writer.finish() - 5) < 0.05)
        #expect(writer.gaps == 0)
        let track = try samples(of: url)
        for second in 0..<5 { #expect(loudest(track, from: Double(second) + 0.1, to: Double(second) + 0.9) > 0.2) }
    }

    /// Sound macOS never delivered is counted; a side that only begins late has not lost anything.
    @Test func gapsAreCounted() async throws {
        defer { cleanUp() }
        let writer = try TrackWriter(url: folder.appending(path: "me.mov"), startedAt: 0)
        for start in [1.0, 1.1, 1.4, 1.5, 3.0] { writer.append(tone(), at: start) }
        // 30 ms is filled but not worth counting.
        writer.append(tone(), at: 3.13)
        _ = await writer.finish()
        #expect(writer.gaps == 2)
    }

    /// T33 check 2: two hours from two devices whose clocks run 100 parts in a million apart from the Mac's, one fast
    /// and one slow. Takes minutes, so only with `UXIE_LONG=1`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UXIE_LONG"] != nil))
    func twoHoursWithClocksApart() async throws {
        defer { cleanUp() }
        func memory() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return Int(info.phys_footprint) / 1_000_000
        }
        let clocks = [("me", 1.000_1), ("them", 0.999_9)]
        let writers = try clocks.map { try TrackWriter(url: folder.appending(path: "\($0.0).mov"), startedAt: 0) }
        let quiet = silence(), mark = tone()
        // A short sound every 10 s, so the encoder has something to encode, and one at the very end.
        for i in 0..<72_000 {
            for (n, (_, clock)) in clocks.enumerated() {
                writers[n].append(i % 100 < 30 || i == 71_999 ? mark : quiet, at: Double(i) * 0.1 * clock)
            }
            // A minute at a time, so what waits to be written stays small.
            if i % 600 == 599 {
                for writer in writers { await writer.flush() }
                if i % 6_000 == 5_999 { print("\((i + 1) / 600) min · memory \(memory()) MB") }
            }
        }
        var lengths: [Double] = []
        for (n, (name, clock)) in clocks.enumerated() {
            lengths.append(await writers[n].finish())
            let url = folder.appending(path: "\(name).mov")
            let at = 71_999 * 0.1 * clock
            let heard = try #require(try onset(in: url, after: at - 1, within: 3))
            let size = try #require(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
            print(String(
                format: "%@: the last sound, %.2f s after the start, is at %.2f s · %.2f s long · %.1f MB an hour",
                name, at, heard, lengths[n], Double(size) / 1e6 / 2))
            #expect(abs(heard - at) < 0.2)
        }
        print(String(format: "the tracks differ by %.2f s in length, the clocks by %.2f s", abs(lengths[0] - lengths[1]), 7_200 * 0.000_2))
    }
}
