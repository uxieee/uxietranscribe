import AppKit
import Contracts
import Platform

/// `--self-test handover`: counts every text from the dictation to another process, without a window, a key press or
/// anyone's clipboard. The other process stands in for the app in front and reads a private clipboard.
/// The microphone opens for the next recording at the very moment a text goes out, as in the worst real case.
@MainActor final class Handover {
    private let folder = URL.temporaryDirectory.appending(path: "uxietranscribe-self-test-\(UUID().uuidString)")
    private let board = NSPasteboard(name: .init("uxietranscribe-handover-\(UUID().uuidString)"))
    private let recorder = FedRecorder()
    private let reader = Process()
    private let toReader = Pipe(), fromReader = Pipe()
    private var parts: AppParts!
    private var sent = 0
    private var replies: [(characters: Int, milliseconds: Double)] = []
    private var whenSent: () -> Void = {}
    private var isSilent = false

    func run() async {
        defer {
            reader.terminate()
            board.releaseGlobally()
            SelfTest.cleanUp(folder)
            fflush(stdout)
        }
        let sound = await Voice.says(SelfTest.phrase)
        parts = AppParts(
            places: .other(folder), recorder: recorder, prepareMicrophone: { _ in },
            sendPaste: { [unowned self] in
                sent += 1
                if !isSilent { toReader.fileHandleForWriting.write(Data("read\n".utf8)) }
                whenSent()
            }, pasteboard: board)
        parts.start(listens: false)
        reader.executableURL = Bundle.main.executableURL
        reader.arguments = ["--read-clipboard", board.name.rawValue]
        reader.standardInput = toReader
        reader.standardOutput = fromReader
        fromReader.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let text = String(decoding: handle.availableData, as: UTF8.self)
            Task { @MainActor in
                for line in text.split(separator: "\n") {
                    let cells = line.split(separator: ",")
                    if cells.count == 2, let n = Int(cells[0]), let ms = Double(cells[1]) { self?.replies.append((n, ms)) }
                }
            }
        }
        guard !sound.isEmpty, (try? reader.run()) != nil, await wait(60, until: { await self.parts.engine.isReady() }) else {
            return print("FAILED: could not start")
        }

        let watch = MainThreadWatch()
        var control = 0.0
        for _ in 0..<30 {
            watch.begin()
            try? await Task.sleep(for: .milliseconds(700))
            control = max(control, watch.end())
        }
        print(String(format: "control, nothing pasted, 30 times 0.7 s: longest main thread wait %.0f ms, %d over 100 ms", control, watch.over))
        await rounds(40, "next recording starts at the paste", sound) { [unowned self] in
            recorder.usesMicrophone = true
            DispatchQueue.main.async { MainActor.assumeIsolated { self.parts.controller.handle(.start) } }
        }
        await rounds(10, "main thread held for 1 s at the paste, on purpose", sound) { Thread.sleep(forTimeInterval: 1) }
        await nobodyReads(3, sound)
    }

    /// The other process is told nothing, as when no text field is selected.
    private func nobodyReads(_ count: Int, _ sound: [Float]) async {
        var saidSo = 0, tooEarly = 0
        let savedBefore = saved
        isSilent = true
        for _ in 0..<count {
            recorder.usesMicrophone = false
            parts.controller.handle(.start)
            await recorder.feed(sound, atRealSpeed: false)
            parts.controller.handle(.stop)
            let began = ContinuousClock.now
            if await wait(8, until: { self.parts.model.pill == .message("Nowhere to paste. Copied, so press ⌘V.") }) { saidSo += 1 }
            if began.duration(to: .now) < .seconds(3) { tooEarly += 1 }
            try? await Task.sleep(for: .seconds(3.3))
        }
        isSilent = false
        print("nobody reads: \(count) dictated, \(saved - savedBefore) saved, \(saidSo) said \"Nowhere to paste. Copied, so press ⌘V.\", \(tooEarly) before 3 s")
    }

    private func rounds(_ count: Int, _ name: String, _ sound: [Float], whenSent: @escaping () -> Void) async {
        let watch = MainThreadWatch()
        let (sentBefore, savedBefore, repliesBefore) = (sent, saved, replies.count)
        var longest = 0.0
        // The whole round, also when no text is waiting.
        let whole = MainThreadWatch()
        var pauses: [String] = []
        // Only while the text is waiting to be read.
        self.whenSent = {
            watch.begin()
            whenSent()
        }
        for round in 1...count {
            let answered = replies.count
            whole.begin()
            recorder.usesMicrophone = false
            parts.controller.handle(.start)
            await recorder.feed(sound, atRealSpeed: false)
            parts.controller.handle(.stop)
            _ = await wait(15) { self.replies.count > answered }
            longest = max(longest, watch.end())
            try? await Task.sleep(for: .milliseconds(300))
            parts.controller.handle(.discard)
            try? await Task.sleep(for: .milliseconds(500))
            let pause = whole.end()
            if pause > 100 { pauses.append("round \(round): \(Int(pause)) ms") }
        }
        self.whenSent = {}
        _ = await wait(5) { self.saved - savedBefore >= count }
        let new = replies.dropFirst(repliesBefore)
        print("\(name): \(count) dictated, \(sent - sentBefore) sent, \(new.filter { $0.characters > 0 }.count) arrived with text, \(saved - savedBefore) saved")
        print(
            String(
                format: "  while a text waited: longest main thread wait %.0f ms, %d over 100 ms; the other process waited %.0f ms at most", longest,
                watch.over, new.map(\.milliseconds).max() ?? 0))
        print("  pauses over 100 ms at any moment: \(pauses.isEmpty ? "none" : pauses.joined(separator: ", "))")
        fflush(stdout)
    }

    private var saved: Int { (try? parts.store?.report(now: Date()).lastSevenDays.reduce(0) { $0 + $1.dictations }) ?? 0 }

    private func wait(_ seconds: Double, until done: () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await done()
    }
}

/// `--read-clipboard <name>`: the other process. Prints how many characters it got and how long that took, never the text.
enum ClipboardReader {
    static func run(_ name: String) {
        Thread.detachNewThread {
            let board = NSPasteboard(name: .init(name))
            while readLine() != nil {
                let began = ContinuousClock.now
                let count = board.string(forType: .string)?.count ?? 0
                print("\(count),\(began.duration(to: .now) / .milliseconds(1))")
                fflush(stdout)
            }
            exit(0)
        }
    }
}
