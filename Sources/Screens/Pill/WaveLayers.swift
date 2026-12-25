import AppKit
import Contracts
import Observation
import QuartzCore

/// Where the wave is between two values. A new value puts the wave one bar to the right of its place,
/// from where it glides back until the next one is due.
struct WaveMotion {
    /// The time between values, learned from them.
    private(set) var duration = 1.0 / 30
    private var from = 0.0
    private var start = 0.0
    private var last: Double?

    /// How far right of its resting place the wave is, in bars.
    func offset(at time: Double) -> Double {
        from * (1 - min(max((time - start) / duration, 0), 1))
    }

    /// `learns` is false for values the view made up itself, which say nothing about the rate.
    mutating func push(_ values: Int, at time: Double, learns: Bool = true) {
        let offset = offset(at: time)
        if let last, learns {
            // A long pause says nothing about the rate.
            let gap = (time - last) / Double(values)
            if gap < 0.25 { duration += (max(gap, 1.0 / 60) - duration) * 0.25 }
        }
        last = learns ? time : nil
        from = min(offset + Double(values), 3)
        start = time
    }
}

/// The values behind the bars: a louder one shows as it is, a quieter one comes down in steps.
struct WaveBars {
    /// Three more than are seen, to fill the left edge while the wave glides.
    static let kept = Wave.bars + 3
    private static let fall: Float = 0.72

    private(set) var values = [Float](repeating: 0, count: kept)

    mutating func append(_ new: [Float]) {
        for value in new {
            let softened = (values.last ?? 0) * Self.fall
            values.removeFirst()
            values.append(max(min(max(value, 0), 1), softened < 0.02 ? 0 : softened))
        }
    }

    /// What `new` has that `old` didn't, for a list that drops old values on the left.
    static func added(from old: [Float], to new: [Float]) -> [Float] {
        guard old != new, !new.isEmpty else { return [] }
        for count in 1..<new.count where old.suffix(new.count - count).elementsEqual(new.dropLast(count)) {
            return Array(new.suffix(count))
        }
        return old.isEmpty || new.count == 1 ? new : Array(new.suffix(1))
    }
}

/// The moving wave. Core Animation moves the bars at the screen's own rate, so the app only does
/// something when a value arrives.
final class WaveLayerView: NSView {
    let track = CALayer()
    private let barLayers = (0..<WaveBars.kept).map { _ in CALayer() }
    private let model: AppModel
    private var bars = WaveBars()
    private var motion = WaveMotion()
    private var levels: [Float] = []
    private var following: Task<Void, Never>?
    private var carryingOn: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        super.init(frame: CGRect(x: 0, y: 0, width: Wave.width, height: Wave.tallest))
        wantsLayer = true
        layer?.masksToBounds = true
        track.anchorPoint = .zero
        layer?.addSublayer(track)
        for bar in barLayers {
            bar.backgroundColor = .white
            bar.cornerRadius = Wave.barWidth / 2
            track.addSublayer(bar)
        }
        // What was said before the pill appeared, standing still.
        levels = model.levels
        bars.append(levels)
        draw()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: CGSize { CGSize(width: Wave.width, height: Wave.tallest) }

    /// The bars that are on screen at rest, newest last.
    var heights: [CGFloat] { barLayers.suffix(Wave.bars).map(\.bounds.height) }

    override func viewDidMoveToWindow() {
        following?.cancel()
        following = nil
        carryingOn?.cancel()
        guard window != nil else { return track.removeAllAnimations() }
        following = Task { [weak self, model] in
            for await levels in Observations({ model.levels }) {
                guard let self else { return }
                self.receive(levels)
            }
        }
    }

    private func receive(_ new: [Float]) {
        let added = WaveBars.added(from: levels, to: new)
        levels = new
        carryingOn?.cancel()
        defer { carryOn() }
        if new.isEmpty {
            bars = WaveBars()
            motion = WaveMotion()
            return draw()
        }
        guard !added.isEmpty else { return }
        bars.append(added)
        motion.push(added.count, at: CACurrentMediaTime())
        draw()
    }

    /// 24 equal levels stay the same list when one more equal level comes, so the view hears nothing.
    /// It then goes on with that level until the bars are level too. Any other list changes with every value.
    private func carryOn() {
        guard levels.count == Wave.bars, let level = levels.last, levels.allSatisfy({ $0 == level }) else { return }
        var counted = CACurrentMediaTime()
        carryingOn = Task { [weak self] in
            // Two steps without a value, so that one that is only a little late isn't made up.
            try? await Task.sleep(for: .milliseconds(70))
            while !Task.isCancelled {
                guard let self, self.bars.values.contains(where: { $0 != level }) else { return }
                let due = Int((CACurrentMediaTime() - counted) / self.motion.duration)
                if due > 0 {
                    counted += Double(due) * self.motion.duration
                    self.bars.append(Array(repeating: level, count: min(due, WaveBars.kept)))
                    self.motion.push(due, at: CACurrentMediaTime(), learns: false)
                    self.draw()
                }
                try? await Task.sleep(for: .seconds(self.motion.duration))
            }
        }
    }

    private func draw() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let hidden = WaveBars.kept - Wave.bars
        for (index, (bar, value)) in zip(barLayers, bars.values).enumerated() {
            let height = Wave.height(value)
            bar.frame = CGRect(
                x: CGFloat(index - hidden) * Wave.pitch, y: (Wave.tallest - height) / 2, width: Wave.barWidth,
                height: height)
        }
        track.position = .zero
        track.removeAllAnimations()
        let offset = motion.offset(at: CACurrentMediaTime())
        if offset > 0 {
            let glide = CABasicAnimation(keyPath: "position.x")
            glide.fromValue = offset * Wave.pitch
            glide.toValue = 0
            glide.duration = motion.duration
            glide.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            track.add(glide, forKey: "glide")
        }
        CATransaction.commit()
    }
}
