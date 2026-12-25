import Foundation

/// Generated 16 kHz mono sound. `level` is the average (RMS) level in dBFS.
enum TestSound {
    static func silence(seconds: Double) -> [Float] {
        [Float](repeating: 0, count: Int(seconds * 16_000))
    }

    static func tone(seconds: Double, level: Float, frequency: Double = 440) -> [Float] {
        let peak = pow(10, level / 20) * Float(2).squareRoot()
        return (0..<Int(seconds * 16_000)).map {
            peak * Float(sin(2 * .pi * frequency * Double($0) / 16_000))
        }
    }

    static func noise(seconds: Double, level: Float) -> [Float] {
        var seed: UInt64 = 42
        let raw = (0..<Int(seconds * 16_000)).map { _ -> Float in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Float(seed >> 40) / Float(1 << 23) - 1
        }
        let rms = (raw.reduce(0) { $0 + $1 * $1 } / Float(raw.count)).squareRoot()
        let gain = pow(10, level / 20) / rms
        return raw.map { $0 * gain }
    }
}

struct TookTooLong: Error, CustomStringConvertible {
    let description: String
}

/// Waits for something another task does. Gives up after ten seconds, and at once when the test is cancelled.
nonisolated(nonsending) func waitUntil(_ what: String, _ isTrue: () async -> Bool) async throws {
    let limit = ContinuousClock.now + .seconds(10)
    while await !isTrue() {
        guard ContinuousClock.now < limit else { throw TookTooLong(description: "waited 10 s for \(what)") }
        try await Task.sleep(for: .milliseconds(1))
    }
}
