#if MEETING_CHECK
import AVFoundation
import AppKit
import Contracts
import Platform
import os

/// `--meeting-check <seconds> --data <folder>`, only in a build made with `scripts/build-app.sh --meeting-check`: records
/// a meeting with the app's own recorder and prints how loud each side was, how long each track came out, the gaps,
/// the size and the memory used. A third of the way through it makes a short dictation recording itself, with no key, and prints how quickly it started. The recording is deleted
/// at the end, also when the check is stopped.
@MainActor enum MeetingCheck {
    static func run() async {
        defer { NSApp.terminate(nil) }
        guard let seconds = LaunchArgument.value(after: "--meeting-check").flatMap(Int.init), seconds > 0,
            let data = LaunchArgument.value(after: "--data")
        else { return say("Usage: --meeting-check <seconds> --data <folder>") }
        // A new folder each time, for this user only. Creating it fails if anything is already at that path.
        let folder = URL(filePath: data).appending(path: "meeting-check-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: URL(filePath: data), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            return say("The data folder can't be written.")
        }
        let stopped = deleteWhenStopped(folder)
        defer {
            stopped.forEach { $0.cancel() }
            try? FileManager.default.removeItem(at: folder)
            say("recording deleted: \(FileManager.default.fileExists(atPath: folder.path) ? "NO" : "yes")")
        }

        // The first time, this is what brings up macOS's question.
        say("asking whether the Mac can be heard")
        say("can hear the Mac, before: \(await SystemSound.canHear())")
        say("microphone: \(Microphones.resolve(nil)?.name ?? "none")")

        let recorder = MeetingRecorder()
        var levels = (me: Float(-160), them: Float(-160))
        recorder.onLevels = { levels = (max(levels.me, $0), max(levels.them, $1)) }
        recorder.onSideLost = { say("lost: \($0)") }
        recorder.onSideBack = { say("back: \($0)") }
        let began = ContinuousClock.now
        let sides = await recorder.start(in: folder, microphoneUID: nil)
        guard !sides.isEmpty else { return say("Nothing to record.") }
        let dictation = Dictating()
        say("recording \(sides.map(\.rawValue).sorted().joined(separator: " and ")) for \(seconds) s")

        let every = seconds > 120 ? 30 : 1
        var startMemory = 0
        for second in 1...seconds {
            try? await Task.sleep(until: began + .seconds(second), clock: .continuous)
            if second == min(60, seconds) { startMemory = memory() }
            if second % every == 0 {
                var load = [Double](repeating: 0, count: 3)
                getloadavg(&load, 3)
                say(
                    "\(second) s · me \(Int(levels.me)) dB · them \(Int(levels.them)) dB · memory \(memory()) MB · "
                        + "load \(Int(load[0]))")
                levels = (-160, -160)
            }
            if second == max(1, seconds / 3) { dictation.start() }
            if second == max(1, seconds / 3) + 3 { await dictation.close() }
        }

        let ran = began.duration(to: .now) / .seconds(1)
        let length = await recorder.stop()
        say(String(format: "recorded %.2f s in %.2f s", length, ran))
        for side in [Side.me, .them] {
            let url = folder.appending(path: "\(side.rawValue).mov")
            guard let file = try? AVAudioFile(forReading: url),
                let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else {
                say("\(side.rawValue): no file")
                continue
            }
            let inFile = Double(file.length) / file.processingFormat.sampleRate
            say(
                String(
                    format: "%@: %.2f s in the file · %d gaps over 50 ms · %.1f MB, %.0f MB an hour", side.rawValue,
                    inFile, recorder.gaps[side] ?? 0, Double(bytes) / 1e6, Double(bytes) / 1e6 * 3_600 / inFile))
        }
        say("samples the app lost: \(recorder.lost)")
        say("memory \(startMemory) MB after a minute, \(memory()) MB at the end")
        say("can hear the Mac, after: \(await SystemSound.canHear())")
    }

    /// Ctrl-C and `kill` end the process without running `defer`.
    private static func deleteWhenStopped(_ folder: URL) -> [any DispatchSourceSignal] {
        [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                try? FileManager.default.removeItem(at: folder)
                exit(1)
            }
            source.resume()
            return source
        }
    }

    private static func say(_ line: String) {
        print(line)
        fflush(stdout)
    }

    private static func memory() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint) / 1_000_000 : -1
    }

    /// A dictation recording while both sides are being recorded, started by the check itself.
    @MainActor private final class Dictating {
        private let recorder = Recorder()

        init() { recorder.prepare(microphoneUID: nil) }

        func start() {
            let began = ContinuousClock.now
            let heard = OSAllocatedUnfairLock(initialState: false)
            recorder.onSamples = { [weak self] _ in
                guard heard.withLock({ first in defer { first = true }; return !first }) else { return }
                self?.say("dictation started in \(Int(began.duration(to: .now) / .milliseconds(1))) ms")
            }
            do { try recorder.start(microphoneUID: nil) } catch { say("dictation couldn't start") }
        }

        func close() async {
            await recorder.stop()
        }

        private nonisolated func say(_ line: String) {
            print(line)
            fflush(stdout)
        }
    }
}
#endif
