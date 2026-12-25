import Accelerate

/// Tells speech-like sound from silence, so a quiet recording never reaches the model.
public enum SpeechGate {
    static let block = 1_600  // 100 ms at 16 kHz
    static let clearLevel: Float = -45
    static let clearBlocks = 5

    /// Average (RMS) level in dBFS. Digital silence and an empty slice give -160.
    public static func level(_ s: ArraySlice<Float>) -> Float {
        guard !s.isEmpty else { return -160 }
        return max(-160, 20 * log10(vDSP.rootMeanSquare(s)))
    }

    /// Anything above -45 dBFS, even one 100 ms block. Without it the model isn't asked at all.
    static func hasAnySound(_ s: [Float]) -> Bool {
        stride(from: 0, to: s.count, by: block).contains { level(s[$0..<min($0 + block, s.count)]) > clearLevel }
    }

    /// The level that the loudest tenth of the 100 ms blocks reaches.
    static func loudestTenth(of s: [Float], in parts: [Range<Int>]) -> Float {
        let levels = parts.flatMap { part in
            stride(from: part.lowerBound, to: part.upperBound, by: block).map { level(s[$0..<min($0 + block, part.upperBound)]) }
        }.sorted()
        return levels.isEmpty ? -160 : levels[levels.count * 9 / 10]
    }

    /// Half a second in a row above -45 dBFS.
    public static func hasClearSound(_ s: [Float]) -> Bool {
        var loud = 0
        for start in stride(from: 0, to: s.count - block + 1, by: block) {
            loud = level(s[start..<start + block]) > clearLevel ? loud + 1 : 0
            if loud == clearBlocks { return true }
        }
        return false
    }
}
