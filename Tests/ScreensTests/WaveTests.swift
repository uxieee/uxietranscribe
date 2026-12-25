import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct WaveTests {
    static let step = 1.0 / 30

    // MARK: Movement, on a made-up clock

    /// Where the newest value sits, in bars right of its resting place, at 144 frames a second.
    /// `arrivals` are the times new values come in.
    static func path(_ arrivals: [Double], until end: Double) -> [(time: Double, head: Double)] {
        var motion = WaveMotion()
        var due = arrivals
        var count = 0.0
        var path: [(Double, Double)] = []
        for frame in 0...Int(end * 144) {
            let time = Double(frame) / 144
            while let next = due.first, next <= time {
                due.removeFirst()
                motion.push(1, at: time)
                count += 1
            }
            // How far the wave has travelled: it only ever goes forward.
            path.append((time, count - motion.offset(at: time)))
        }
        return path
    }

    static func steps(_ path: [(time: Double, head: Double)]) -> [Double] {
        zip(path.dropFirst(), path).map { $0.head - $1.head }
    }

    @Test func theWaveMovesEveryFrameAtASteadyRate() {
        let path = Self.path((1...60).map { Double($0) * Self.step }, until: 2)
        // After the first values, when the rate is known.
        let settled = Self.steps(path.filter { $0.time > 0.5 && $0.time < 1.9 })
        #expect(settled.allSatisfy { $0 > 0.1 && $0 < 0.4 }, "\(settled.min() ?? 0) to \(settled.max() ?? 0)")
    }

    @Test(arguments: [0.1, 1.0 / 30])
    func aLateValueMakesNoJump(interval: Double) {
        var times = (1...20).map { Double($0) * interval }
        times += (1...10).map { times[19] + 0.4 + Double($0) * interval }
        let steps = Self.steps(Self.path(times, until: times.last! + 0.2))
        #expect(steps.allSatisfy { $0 >= -0.000_1 }, "never backwards")
        #expect((steps.max() ?? 0) < 0.45, "\(steps.max() ?? 0)")
    }

    @Test func unevenValuesMakeNoJump() {
        var time = 0.0
        let times = (0..<60).map { index -> Double in
            time += Self.step * [0.4, 1.6, 1.0, 0.7, 1.3][index % 5]
            return time
        }
        let steps = Self.steps(Self.path(times, until: time))
        #expect(steps.allSatisfy { $0 >= -0.000_1 })
        #expect((steps.max() ?? 0) < 0.6, "\(steps.max() ?? 0)")
    }

    @Test func theWaveCrossesThePillInUnderASecond() {
        var motion = WaveMotion()
        for value in 1...30 { motion.push(1, at: Double(value) * Self.step) }
        #expect(motion.duration * Double(Wave.bars) < 1)
    }

    // MARK: Heights

    @Test func itRisesAtOnceAndFallsSoftly() {
        var bars = WaveBars()
        bars.append([0.1])
        bars.append([0.9])
        #expect(bars.values.last == 0.9)
        var fall: [Float] = [0.9]
        for _ in 0..<15 {
            bars.append([0])
            fall.append(bars.values.last!)
        }
        #expect(zip(fall.dropFirst(), fall).allSatisfy { $0 < $1 || $0 == 0 }, "\(fall)")
        #expect(zip(fall.dropFirst(), fall).allSatisfy { $1 - $0 <= 0.3 }, "\(fall)")
        #expect(fall[1] > 0.5)
        #expect(fall.last! < 0.05)
    }

    @Test func newValuesAreFoundInTheList() {
        let old: [Float] = (0..<24).map { Float($0) / 30 }
        #expect(WaveBars.added(from: old, to: Array((old + [0.9]).suffix(24))) == [0.9])
        #expect(WaveBars.added(from: old, to: Array((old + [0.9, 0.8]).suffix(24))) == [0.9, 0.8])
        #expect(WaveBars.added(from: [], to: [0.2]) == [0.2])
        #expect(WaveBars.added(from: [0.2], to: [0.2, 0.2]) == [0.2])
        #expect(WaveBars.added(from: old, to: old) == [])
    }

    // MARK: On screen

    /// Samples what is on screen, frame by frame.
    @Test(.keyWindow) func theBarsGlideOnScreen() async throws {
        let model = AppModel()
        model.levels = Array(repeating: 0.2, count: 24)
        let view = WaveLayerView(model: model)
        let window = NSWindow(
            contentRect: CGRect(x: 200, y: 200, width: Wave.width, height: Wave.tallest), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        await settle()

        let feed = Task {
            var step = 0
            while !Task.isCancelled {
                step += 1
                model.levels = Array((model.levels + [Float(step % 7) / 7]).suffix(24))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        defer { feed.cancel() }
        try await Task.sleep(for: .milliseconds(500))
        var seen: [CGFloat] = []
        for _ in 0..<60 {
            if let x = view.track.presentation()?.position.x { seen.append((x * 10).rounded() / 10) }
            try await Task.sleep(for: .milliseconds(8))
        }
        // One jump per value would show about 5 places in this half second.
        print("WAVE \(Set(seen).count) places in \(seen.count) looks, 100 ms between values: \(seen)")
        #expect(Set(seen).count > 12, "\(seen)")
    }

    @Test func aNewValueShowsItsFullHeightAtOnce() async {
        let model = AppModel()
        model.levels = Array(repeating: 0, count: 24)
        let view = WaveLayerView(model: model)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        await settle()
        #expect(view.heights.max() == Wave.shortest)
        model.levels = Array((model.levels + [1]).suffix(24))
        await eventually { view.heights.last == Wave.tallest }
        #expect(view.heights.last == Wave.tallest)
    }

    /// The app empties the list when a recording starts.
    @Test func anEmptiedListClearsTheWave() async {
        let model = AppModel()
        model.levels = Array(repeating: 1, count: 24)
        let view = WaveLayerView(model: model)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        await settle()
        #expect(view.heights.max() == Wave.tallest)
        model.levels = []
        await eventually { view.heights.max() == Wave.shortest }
        #expect(view.heights.max() == Wave.shortest)
        model.levels = [0.1]
        await eventually { view.heights.last != Wave.shortest }
        #expect(view.heights.last == Wave.height(0.1))
    }

    /// Equal levels stop reaching the view: a list of 24 equal ones doesn't change when another comes.
    /// A good microphone is exactly silent between sentences.
    @Test(arguments: [0, 0.3] as [Float])
    func afterSpeechTheWaveSettlesOnARunOfEqualLevels(quiet: Float) async throws {
        let model = AppModel()
        model.levels = Array(repeating: 0, count: 24)
        let view = WaveLayerView(model: model)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        await settle()
        // As the app does it, 30 times a second.
        var stopped: ContinuousClock.Instant?
        var flatAfter: Duration?
        let flat = Array(repeating: Wave.height(quiet), count: Wave.bars)
        for (step, level) in ((0..<12).map({ $0 % 2 == 0 ? 1 : 0.8 }) + Array(repeating: quiet, count: 40)).enumerated() {
            if step == 12 { stopped = .now }
            if let stopped, flatAfter == nil, view.heights == flat { flatAfter = .now - stopped }
            model.levels = Array((model.levels + [level]).suffix(24))
            try await Task.sleep(for: .milliseconds(33))
        }
        for _ in 0..<300 where view.heights != flat { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view.heights == flat, "\(view.heights)")
        print("FLAT quiet \(quiet): \(flatAfter.map { "\($0)" } ?? "later than 40 values") after the voice stopped")

        // And it takes the voice up again.
        model.levels = Array((model.levels + [0.9]).suffix(24))
        await eventually { view.heights.last == Wave.height(0.9) }
        #expect(view.heights.last == Wave.height(0.9))
    }

    /// A list that isn't all equal changes with every value, so silence from it means a late value.
    @Test func lateValuesMakeUpNoBarsAndABunchShowsInFull() async throws {
        let model = AppModel()
        model.levels = (0..<24).map { Float($0) / 24 }
        let view = WaveLayerView(model: model)
        let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        await settle()
        let before = view.heights
        try await Task.sleep(for: .milliseconds(400))
        #expect(view.heights == before)
        for level in [0.9, 0.5, 0.95] as [Float] {
            model.levels = Array((model.levels + [level]).suffix(24))
        }
        await eventually { view.heights.last == Wave.height(0.95) }
        let shown = view.heights.suffix(4)
        #expect(shown.first == before.last)
        #expect(shown.dropFirst().first == Wave.height(0.9))
        #expect(shown.last == Wave.height(0.95))
        try await Task.sleep(for: .milliseconds(400))
        #expect(view.heights.suffix(4) == shown)
    }

    @Test func theRateIsLearnedFromTheValues() {
        var motion = WaveMotion()
        for value in 1...30 { motion.push(1, at: Double(value) * 0.1) }
        #expect(abs(motion.duration - 0.1) < 0.005, "\(motion.duration)")
    }

    @Test func reduceMotionKeepsTheWaveStill() {
        #expect(!WaveView.moves(recording: true, reduceMotion: true))
        #expect(!WaveView.moves(recording: false, reduceMotion: false))
        #expect(WaveView.moves(recording: true, reduceMotion: false))
    }

    // MARK: The pill

    @Test func thePillIsThereAtOnceAndAtItsFinalSize() {
        let model = AppModel()
        let pill = PillPanel(model: model)
        for state in PillTests.allStates {
            // The middle of five, so one hiccup on a busy Mac doesn't decide.
            var took: [Duration] = []
            for _ in 0..<5 {
                pill.show(.hidden)
                let start = ContinuousClock.now
                pill.show(state == .transcribing ? .ready : state)
                took.append(ContinuousClock.now - start)
            }
            print("SHOW \(state): \(took.sorted()[2]), slowest \(took.max()!)")
            #expect(took.sorted()[2] < .milliseconds(100))
            #expect(pill.window.isVisible)
            #expect(pill.window.alphaValue == 1)
            let size = pill.window.frame.size
            // Wide enough for its content on this display, and not a point more.
            let needed = PillTests.needed(pill.presenter.shown, model, beside: pill.window)
            #expect(needed > 100, "\(state)")
            #expect(size.width >= needed && size.width < needed + 1, "\(state): \(size.width) for \(needed)")
            pill.window.contentView?.layoutSubtreeIfNeeded()
            #expect(size == pill.window.frame.size, "\(state)")
        }
        // A long message and a short one don't share a width.
        pill.show(.message("Stopped after 5 quiet minutes. Saved to History."))
        let long = pill.window.frame.width
        pill.show(.ready)
        #expect(pill.window.frame.width < long - 100)
        pill.show(.hidden)
    }

    @Test func aChangeOfWordsFadesInQuicklyAndTheRedDotDoesNotWait() {
        let pill = PillPanel(model: AppModel())
        func fade() -> CAAnimation? { pill.window.contentView?.layer?.animation(forKey: PillPanel.fadeKey) }
        pill.show(.waitingForSound)
        #expect(fade() == nil, "appearing waits for nothing")
        pill.show(.recording)
        #expect(fade() == nil, "the red dot waits for nothing")
        pill.show(.pasted(words: 3))
        #expect((fade()?.duration ?? 1) <= 0.12)
        // Readable from the first frame.
        #expect(((fade() as? CABasicAnimation)?.fromValue as? Double ?? 0) >= 0.5)
        pill.show(.recording)
        #expect(fade() == nil, "nor after other words")
        pill.show(.hidden)
    }

    @Test func theRecordingPillIsOnlyDotTimerAndWave() throws {
        let model = AppModel()
        let size = PillPanel.size(of: .recording, model: model)
        // 16 + 8 + 12 + about 30 + 12 + 106 + 16.
        let capsule = size.width - 2 * Floating.margin
        #expect(capsule > 190 && capsule < 215, "\(size)")
        #expect(size.height == PillView.height + 2 * Floating.margin)
    }

    @Test func nothingIsLeftToDrawWhenThePillIsHidden() async {
        let model = AppModel()
        let pill = PillPanel(model: model)
        model.levels = [0.5]
        // Through the model: its first value would otherwise arrive during the wait and hide the pill.
        model.pill = .recording
        func waves(_ view: NSView?) -> [WaveLayerView] {
            guard let view else { return [] }
            return (view as? WaveLayerView).map { [$0] } ?? view.subviews.flatMap(waves)
        }
        await eventually { !waves(pill.window.contentView).isEmpty }
        #expect(waves(pill.window.contentView).count == 1)
        model.pill = .hidden
        // It leaves first.
        await eventually { !pill.window.isVisible }
        #expect(!pill.window.isVisible)
        await eventually { waves(pill.window.contentView).isEmpty }
        #expect(waves(pill.window.contentView).isEmpty)
    }
}
