import AVFoundation

/// What arrived on one side of a recording and when, from each buffer's own time.
public struct TrackStats: Sendable {
    /// A buffer this much later than the one before it ended is a gap, in seconds.
    private static let smallestGap = 0.05

    /// Of sound, counted in samples.
    public private(set) var seconds = 0.0
    public private(set) var loudest: Float = 0
    /// Host time of the first buffer, in seconds.
    public private(set) var firstAt: Double?
    public private(set) var gaps: [Double] = []
    private var end = 0.0

    public init() {}

    /// How much more sound there is than time it was recorded in: above 0, the device's clock runs fast.
    public var drift: Double {
        guard let firstAt else { return 0 }
        return seconds - (end - firstAt - gaps.reduce(0, +))
    }

    public mutating func add(at time: Double, frames: Int, rate: Double, peak: Float) {
        let length = Double(frames) / rate
        if firstAt == nil {
            firstAt = time
        } else if time - end > Self.smallestGap {
            gaps.append(time - end)
        }
        end = time + length
        seconds += length
        loudest = max(loudest, peak)
    }

    public mutating func add(_ buffer: AVAudioPCMBuffer, at time: Double) {
        add(at: time, frames: Int(buffer.frameLength), rate: buffer.format.sampleRate, peak: Self.peak(of: buffer))
    }

    /// The loudest sample, 0...1. Only for the float formats that taps and microphones send.
    public static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData else { return 0 }
        let channels = Int(buffer.format.channelCount), step = buffer.stride
        var peak: Float = 0
        for c in 0..<channels {
            let samples = buffer.format.isInterleaved ? data[0] + c : data[c]
            for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[i * step])) }
        }
        return peak
    }
}
