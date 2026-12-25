import Testing

@testable import Platform

@Suite struct AudioRingTests {
    private func write(_ ring: AudioRing, _ value: Float, frames: Int, at time: UInt64) -> Bool {
        ring.write(frames: frames, hostTime: time) { _ in value }
    }

    @Test func whatIsWrittenComesOutInOrderWithItsTime() {
        let ring = AudioRing(capacity: 1_000)
        #expect(write(ring, 0.25, frames: 400, at: 1))
        #expect(write(ring, 0.5, frames: 400, at: 2))
        var found: [(UInt64, [Float])] = []
        ring.drain { found.append(($1, Array($0))) }
        #expect(found.map(\.0) == [1, 2])
        #expect(found.map { $0.1.count } == [400, 400])
        #expect(found[1].1.allSatisfy { $0 == 0.5 })
        // Round the end and on again.
        for i in 0..<10 {
            #expect(write(ring, Float(i), frames: 400, at: UInt64(i)))
            var heard: [Float] = []
            ring.drain { samples, _ in heard += samples }
            #expect(heard == [Float](repeating: Float(i), count: 400))
        }
    }

    /// The reader may be held up for seconds: nothing is lost while there is room, and what is lost is counted.
    @Test func aReaderThatStallsLosesNothingWhileThereIsRoom() {
        // 10 s at 48 kHz, as the recorder reserves; 5 s arrive in buffers of 512 with nobody reading.
        let ring = AudioRing(capacity: 480_000)
        for i in 0..<469 { #expect(write(ring, 1, frames: 512, at: UInt64(i))) }
        var frames = 0
        ring.drain { samples, _ in frames += samples.count }
        #expect(frames == 469 * 512)
        #expect(ring.lost == 0)
        for _ in 0..<937 { #expect(write(ring, 1, frames: 512, at: 0)) }
        #expect(!write(ring, 1, frames: 512, at: 0))
        #expect(ring.lost == 512)
    }
}
