import Synchronization

/// Room, reserved beforehand, between the audio callback and whatever takes the sound from there. One writer, the
/// callback, and one reader. Writing never waits, allocates or touches the disk.
final class AudioRing: @unchecked Sendable {
    private struct Piece {
        var hostTime: UInt64
        var frames: Int
    }

    private static let pieces = 8_192
    private let capacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private let headers: UnsafeMutablePointer<Piece>
    /// Where the reader puts one piece in a row, also reserved beforehand.
    private let whole: UnsafeMutablePointer<Float>
    // Totals since the start; only their difference and remainder matter.
    private let written = Atomic<Int>(0), read = Atomic<Int>(0)
    private let added = Atomic<Int>(0), taken = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    /// `capacity` is in samples.
    init(capacity: Int) {
        self.capacity = capacity
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
        whole = .allocate(capacity: capacity)
        whole.initialize(repeating: 0, count: capacity)
        headers = .allocate(capacity: Self.pieces)
        headers.initialize(repeating: Piece(hostTime: 0, frames: 0), count: Self.pieces)
    }

    deinit {
        samples.deallocate()
        whole.deallocate()
        headers.deallocate()
    }

    /// Samples that found no room.
    var lost: Int { dropped.load(ordering: .relaxed) }

    /// From the callback. `sample` gives the mono sample at each position. False when there is no room.
    @discardableResult
    func write(frames: Int, hostTime: UInt64, sample: (Int) -> Float) -> Bool {
        let start = written.load(ordering: .relaxed), count = added.load(ordering: .relaxed)
        guard frames <= capacity - (start - read.load(ordering: .acquiring)),
            count - taken.load(ordering: .acquiring) < Self.pieces
        else {
            dropped.add(frames, ordering: .relaxed)
            return false
        }
        for i in 0..<frames { samples[(start + i) % capacity] = sample(i) }
        headers[count % Self.pieces] = Piece(hostTime: hostTime, frames: frames)
        written.store(start + frames, ordering: .relaxed)
        added.store(count + 1, ordering: .releasing)
        return true
    }

    /// From the reader: every piece waiting, oldest first. The samples are good only until `body` returns.
    func drain(_ body: (UnsafeBufferPointer<Float>, _ hostTime: UInt64) -> Void) {
        while taken.load(ordering: .relaxed) < added.load(ordering: .acquiring) {
            let count = taken.load(ordering: .relaxed)
            let piece = headers[count % Self.pieces]
            let start = read.load(ordering: .relaxed)
            let first = min(piece.frames, capacity - start % capacity)
            whole.update(from: samples + start % capacity, count: first)
            (whole + first).update(from: samples, count: piece.frames - first)
            read.store(start + piece.frames, ordering: .releasing)
            taken.store(count + 1, ordering: .releasing)
            body(UnsafeBufferPointer(start: whole, count: piece.frames), piece.hostTime)
        }
    }
}
