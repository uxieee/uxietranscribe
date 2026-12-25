import AppKit
import Contracts

/// `--stop-time <rounds>`: how long from stopping a dictation until its text is pasted, or saved where nothing can be
/// pasted (with the screen locked nothing is, and the time is up to saving it), with made-up speech of 4 and
/// 13 seconds fed at real speed into a private clipboard. No window, no key, no microphone. Prints milliseconds only.
///
/// It is on its own so the same file can be built into an older commit and the two compared.
@MainActor enum StopTime {
    static func run() async {
        defer { NSApp.terminate(nil) }
        guard let rounds = LaunchArgument.value(after: "--stop-time").flatMap(Int.init), rounds > 0 else { return }
        let folder = URL.temporaryDirectory.appending(path: "uxietranscribe-stop-time-\(UUID().uuidString)")
        let board = NSPasteboard(name: .init("uxietranscribe-stop-time-\(UUID().uuidString)"))
        defer {
            board.releaseGlobally()
            SelfTest.cleanUp(folder)
        }
        let sentence = "The quick brown fox jumps over the lazy dog while seven sailors sing by the harbour. "
        let short = await Voice.says("The quick brown fox jumps over the lazy dog by the harbour.")
        let long = await Voice.says(sentence + sentence + sentence)
        guard !short.isEmpty, !long.isEmpty else { return say("no made-up speech") }

        let recorder = FedRecorder()
        var pasted: ContinuousClock.Instant?
        let parts = AppParts(
            places: .other(folder), recorder: recorder, prepareMicrophone: { _ in },
            sendPaste: { pasted = .now }, pasteboard: board)
        parts.start(listens: false)
        for _ in 0..<600 {
            if await parts.engine.isReady() { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard await parts.engine.isReady() else { return say("the model didn't load") }

        for (name, sound) in [("short", short), ("long", long)] {
            var times: [Double] = []
            var savedOnly = 0
            for _ in 0..<rounds {
                pasted = nil
                let last = parts.model.recent.first?.id
                var done: ContinuousClock.Instant?
                parts.controller.handle(.start)
                await recorder.feed(sound, atRealSpeed: true)
                let stopped = ContinuousClock.now
                parts.controller.handle(.stop)
                for _ in 0..<5_000 where done == nil {
                    done = pasted ?? (parts.model.recent.first?.id == last ? nil : .now)
                    if done == nil { try? await Task.sleep(for: .milliseconds(1)) }
                }
                if pasted == nil, done != nil { savedOnly += 1 }
                if let done { times.append(stopped.duration(to: done) / .milliseconds(1)) }
                // Nobody reads the private clipboard; this lets the app give up on it before the next one.
                try? await Task.sleep(for: .seconds(3.5))
            }
            let sorted = times.sorted()
            guard !sorted.isEmpty else { return say("\(name): no text arrived") }
            var load = [Double](repeating: 0, count: 3)
            getloadavg(&load, 3)
            say(
                String(
                    format: "%@ (%.1f s): %d of %d arrived (%d saved, not pasted), median %.0f ms, slowest 5%% from %.0f ms, load %.0f", name,
                    Double(sound.count) / 16_000, sorted.count, rounds, savedOnly, sorted[sorted.count / 2],
                    sorted[min(sorted.count - 1, sorted.count * 95 / 100)], load[0]))
        }
    }

    private static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }
}
