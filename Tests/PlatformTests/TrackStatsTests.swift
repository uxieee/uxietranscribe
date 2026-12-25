import AVFoundation
import Testing

@testable import Platform

@Suite struct TrackStatsTests {
    /// `count` buffers of a tenth of a second, back to back from `start`.
    private func add(_ count: Int, from start: Double, to stats: inout TrackStats, peak: Float = 0.5, rate: Double = 48_000) {
        for i in 0..<count {
            stats.add(at: start + Double(i) * 0.1, frames: Int(rate / 10), rate: rate, peak: peak)
        }
    }

    @Test func soundWithoutABreakHasNoGaps() {
        var s = TrackStats()
        add(20, from: 100, to: &s)
        #expect(abs(s.seconds - 2) < 0.001)
        #expect(s.firstAt == 100)
        #expect(s.gaps.isEmpty)
        #expect(abs(s.drift) < 0.001)
        #expect(s.loudest == 0.5)
    }

    @Test func aBreakIsAGapOfItsLength() {
        var s = TrackStats()
        add(10, from: 100, to: &s)
        add(10, from: 101.5, to: &s)
        #expect(s.gaps.count == 1)
        #expect(abs((s.gaps.first ?? 0) - 0.5) < 0.001)
        #expect(abs(s.seconds - 2) < 0.001)
        #expect(abs(s.drift) < 0.001)
    }

    @Test func aNewSampleRateKeepsCounting() {
        var s = TrackStats()
        add(10, from: 100, to: &s)
        add(10, from: 101, to: &s, rate: 24_000)
        #expect(abs(s.seconds - 2) < 0.001)
        #expect(s.gaps.isEmpty)
    }

    /// 100 parts in a million fast: more samples than the clock says.
    @Test func aFastSampleClockShowsAsDrift() {
        var s = TrackStats()
        for i in 0..<36_000 { s.add(at: Double(i) * 0.099_99, frames: 4_800, rate: 48_000, peak: 0) }
        #expect(abs(s.drift - 0.36) < 0.01)
        #expect(s.gaps.isEmpty)
    }

    @Test func aBufferIsReadForItsLoudestSample() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 100))
        buffer.frameLength = 100
        let channels = try #require(buffer.floatChannelData)
        for c in 0..<2 { for i in 0..<100 { channels[c][i] = 0 } }
        channels[1][7] = -0.25
        var s = TrackStats()
        s.add(buffer, at: 5)
        #expect(s.loudest == 0.25)
        #expect(s.firstAt == 5)
    }
}
