import AppKit
import Platform
import os

/// `--measure-mic`: how long each connected microphone takes from `start()` to its first samples,
/// and how much of that holds the main thread.
/// Keeps timings only; the sound itself is dropped at once.
@MainActor enum MicrophoneMeasure {
    static func run() async {
        guard Permissions.microphone() == .authorized else {
            print("Microphone permission is missing.")
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--quick-stops") {
            await checkQuickStops()
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--first-sound") {
            await checkTheFirstSound()
            NSApp.terminate(nil)
            return
        }
        if CommandLine.arguments.contains("--sound-only") {
            await checkTheSound()
            NSApp.terminate(nil)
            return
        }
        printLoad()
        for microphone in Microphones.all() {
            var times: [Double] = []
            var held: [Double] = []
            var failures = 0
            let recorder = Recorder()
            recorder.prepare(microphoneUID: microphone.uid)
            try? await Task.sleep(for: .milliseconds(500))
            // One that never opens would only make the others wait.
            for _ in 0..<20 where failures < 3 {
                if let run = await firstSamples(recorder, microphone) {
                    times.append(run.first)
                    held.append(run.held)
                } else {
                    failures += 1
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
            let kind = microphone.isBluetooth ? " (Bluetooth)" : ""
            print("\(microphone.name)\(kind): \(times.count) runs, \(failures) failed")
            print("  first samples: \(summary(times))")
            print("  main thread held by start(): \(summary(held))")
            fflush(stdout)
        }
        printLoad()
        await showTheIndicator()
        NSApp.terminate(nil)
    }

    /// Stops each microphone right after starting it, 20 times with nothing prepared and 20 times prepared,
    /// then asks macOS whether any app still has it open.
    private static func checkQuickStops() async {
        for microphone in Microphones.all() {
            print("\(microphone.name), before: \(LiveLevels.state(microphone.uid))")
            var leftOpen = 0
            for round in 0..<40 {
                let recorder = Recorder()
                if round >= 20 { recorder.prepare(microphoneUID: microphone.uid) }
                _ = try? recorder.start(microphoneUID: microphone.uid)
                if round % 2 == 1 { try? await Task.sleep(for: .milliseconds(round)) }
                await recorder.stop()
                try? await Task.sleep(for: .milliseconds(300))
                if LiveLevels.isOpen(microphone.uid) { leftOpen += 1 }
                withExtendedLifetime(recorder) {}
            }
            print("  still open 0.3 s after a quick stop: \(leftOpen) of 40")
            print("  after: \(LiveLevels.state(microphone.uid))")
            fflush(stdout)
        }
    }

    /// A microphone may send silence for a while after it opens, which would cut off first words.
    /// Opens each microphone 6 times and prints when samples and real sound began,
    /// and the loudness of each tenth of a second. Nothing is kept.
    private static func checkTheFirstSound() async {
        for microphone in Microphones.all() {
            print(microphone.name)
            let recorder = Recorder()
            recorder.prepare(microphoneUID: microphone.uid)
            for _ in 0..<6 {
                try? await Task.sleep(for: .seconds(1))
                let began = ContinuousClock.now
                let arrived = OSAllocatedUnfairLock(initialState: (first: Double?.none, sound: Double?.none, count: 0, peaks: [Float]()))
                recorder.onSamples = { samples in
                    let ms = began.duration(to: .now) / .milliseconds(1)
                    arrived.withLock { a in
                        if a.first == nil { a.first = ms }
                        for x in samples {
                            if a.count % 1600 == 0 { a.peaks.append(0) }
                            a.peaks[a.peaks.count - 1] = max(a.peaks[a.peaks.count - 1], abs(x))
                            a.count += 1
                        }
                        // -80 dBFS: far below a quiet room, far above digital silence.
                        if a.sound == nil, samples.contains(where: { abs($0) > 0.0001 }) { a.sound = ms }
                    }
                }
                _ = try? recorder.start(microphoneUID: microphone.uid)
                try? await Task.sleep(for: .milliseconds(1600))
                await recorder.stop()
                let a = arrived.withLock { $0 }
                let levels = a.peaks.prefix(15).map { $0 > 0 ? String(Int(20 * log10($0))) : "-inf" }.joined(separator: " ")
                print("  samples after \(a.first.map { "\(Int($0)) ms" } ?? "never"), sound after \(a.sound.map { "\(Int($0)) ms" } ?? "never") · dBFS per 0.1 s: \(levels)")
                fflush(stdout)
            }
        }
    }

    /// Two seconds from each microphone: how many samples a second, and how loud the loudest was. Nothing is kept.
    private static func checkTheSound() async {
        for microphone in Microphones.all() {
            let heard = OSAllocatedUnfairLock(initialState: (count: 0, loudest: Float(0)))
            let recorder = Recorder()
            recorder.onSamples = { samples in
                let loudest = samples.reduce(0) { max($0, abs($1)) }
                heard.withLock { $0 = ($0.count + samples.count, max($0.loudest, loudest)) }
            }
            let began = ContinuousClock.now
            _ = try? recorder.start(microphoneUID: microphone.uid)
            while heard.withLock({ $0.count }) == 0, began.duration(to: .now) < .seconds(3) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let first = ContinuousClock.now
            let before = heard.withLock { $0.count }
            try? await Task.sleep(for: .seconds(2))
            let after = heard.withLock { $0 }
            let rate = Double(after.count - before) / (first.duration(to: .now) / .seconds(1))
            await recorder.stop()
            let level = after.loudest > 0 ? String(format: "%.0f dBFS", 20 * log10(after.loudest)) : "silent"
            print(String(format: "%@: %.0f samples a second, loudest %@", microphone.name, rate, level))
            fflush(stdout)
        }
    }

    /// Closed, open, closed again, five seconds each, so the microphone indicator can be checked.
    private static func showTheIndicator() async {
        let recorder = Recorder()
        recorder.prepare(microphoneUID: nil)
        for state in ["ready, closed", "open", "ready again, closed"] {
            if state == "open" { _ = try? recorder.start(microphoneUID: nil) } else { await recorder.stop() }
            print("indicator: \(state)")
            fflush(stdout)
            try? await Task.sleep(for: .seconds(5))
        }
    }

    private static func printLoad() {
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        print(String(format: "load average over the last minute: %.1f", load[0]))
    }

    private static func summary(_ times: [Double]) -> String {
        let sorted = times.sorted()
        guard let slowest = sorted.last else { return "none" }
        return String(format: "median %.0f ms, slowest %.0f ms", sorted[sorted.count / 2], slowest)
    }

    private static func firstSamples(
        _ recorder: Recorder, _ microphone: Microphone
    ) async -> (first: Double, held: Double)? {
        let first = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
        let began = ContinuousClock.now
        recorder.onInterrupted = {
            let after = Int(began.duration(to: .now) / .milliseconds(1))
            print("  (interrupted after \(after) ms, sound had arrived: \(first.withLock { $0 } != nil))")
        }
        recorder.onSamples = { _ in first.withLock { $0 = $0 ?? .now } }
        guard let name = try? recorder.start(microphoneUID: microphone.uid), name == microphone.name else { return nil }
        let held = began.duration(to: .now) / .milliseconds(1)
        while first.withLock({ $0 }) == nil, began.duration(to: .now) < .seconds(3) {
            try? await Task.sleep(for: .milliseconds(5))
        }
        await recorder.stop()
        return first.withLock { $0 }.map { (began.duration(to: $0) / .milliseconds(1), held) }
    }
}
