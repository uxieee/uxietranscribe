import AppKit
import AVFoundation
import Contracts
import Coordinator
import Platform

/// `--self-test meeting --data <folder> [--step record|kill|after|hour|quit|leave|relaunch|left|threads|starts]`: the whole app with made-up voices for
/// both sides of a meeting. Everything is written into that folder; no key is pressed, nothing is pasted and no
/// document or window of anyone's is touched. Prints counts, times and yes or NO about its own made-up sentences.
@MainActor final class MeetingTest {
    private static let mine = ["The harbour walk starts at nine so bring a warm coat", "Remember to water the plants before the weekend"]
    private static let theirs = ["Seven sailors sing by the old lighthouse", "A short note about the blue bicycle"]
    private static let dictated = "Pineapples ripen slowly on the kitchen windowsill"
    private static let rate = 48_000.0
    private static let leftOutLine = "[left out: you were dictating]"

    private let fed = FedMeeting()
    private let dictation = FedRecorder()
    private let parts: AppParts
    private let data: URL
    private let delegate = AppDelegate()
    private var failures = 0
    private var me: [[Float]] = [], them: [[Float]] = []
    private var secret: [Float] = []

    private init(_ data: URL) {
        self.data = data
        parts = AppParts(
            places: .other(data), recorder: dictation, prepareMicrophone: { _ in }, sendPaste: {},
            pasteboard: NSPasteboard(name: .init("uxietranscribe-meeting-test")), meetingRecorder: fed.recorder)
    }

    static func run() async {
        guard let data = LaunchArgument.value(after: "--data") else {
            print("Use --self-test meeting --data <folder>")
            return
        }
        let step = LaunchArgument.value(after: "--step") ?? "record"
        let test = MeetingTest(URL(filePath: data))
        let timer = Task {
            try? await Task.sleep(for: .seconds(600))
            if !Task.isCancelled {
                print("FAILED: took longer than 10 minutes")
                exit(2)
            }
        }
        await test.run(step)
        timer.cancel()
        print(test.failures == 0 ? "PASSED" : "FAILED: \(test.failures)")
        fflush(stdout)
    }

    private func run(_ step: String) async {
        for sentence in Self.mine { me.append(Self.at48k(await Voice.says(sentence + "."))) }
        for sentence in Self.theirs { them.append(Self.at48k(await Voice.says(sentence + "."))) }
        secret = Self.at48k(await Voice.says(Self.dictated + "."))
        guard !(me + them).contains(where: \.isEmpty), !secret.isEmpty else { return report("made-up speech", false) }
        parts.start(listens: false)
        // The second life of the app that was relaunched: its output goes nowhere, so it writes what it finds.
        if step == "relaunch", meeting != nil { return startedAgain() }
        guard await wait(180, until: { await self.parts.engine.isReady() }) else { return report("model is ready", false) }
        switch step {
        case "record": await record()
        case "kill": await recordAndDie()
        case "after": await afterDying()
        case "hour": await anHour()
        case "quit": await quitAndSleep()
        case "leave": await leave { NSApp.terminate(nil) }
        case "relaunch": await leave { Relaunch.now() }
        case "left": await left()
        case "threads": await threadsOverTime()
        case "starts": await startsDuringAMeeting()
        default: report("a step there is", false)
        }
    }

    // MARK: Steps

    private var meeting: Meeting? { parts.library.meetings.first }

    /// 60 s in real time: me, them, me, them, then a dictation in the middle of my side.
    private func record() async {
        await parts.meetings.start()
        report("recording", parts.meetings.isRecording)
        let before = Usage()
        var dictating: Task<Void, Never>?
        await feed(seconds: 62) { second in
            if second == 48 { before.report("while recording, pill visible, before the dictation") }
            if second == 49 {
                dictating = Task {
                    self.parts.controller.handle(.start)
                    await self.dictation.feed(Self.at16k(self.secret), atRealSpeed: true)
                    self.parts.controller.handle(.stop)
                }
            }
        }
        await dictating?.value
        before.report("while recording, pill visible")
        report("the pill says nothing is wrong", parts.library.live?.notice == nil)
        await parts.meetings.stop(.user)
        let transcribing = Usage()
        let began = ContinuousClock.now
        report("transcribed", await wait(180) { self.meeting?.state == .done })
        transcribing.report("while transcribing")
        print(String(format: "transcript after %.1f s", began.duration(to: .now) / .seconds(1)))
        check()
    }

    private func check() {
        guard let meeting else { return report("there is a meeting", false) }
        print(String(format: "meeting of %.1f s, %d turns: %@", meeting.seconds, meeting.turns.count, meeting.turns.map(\.side.rawValue).joined(separator: " ")))
        // The dictation's place is a line of its own on my side.
        let spoken = meeting.turns.filter { $0.text != Self.leftOutLine }
        report("turns are me, them, me, them", spoken.map(\.side) == [.me, .them, .me, .them])
        let expected = [Self.mine[0], Self.theirs[0], Self.mine[1], Self.theirs[1]]
        for (n, turn) in spoken.prefix(4).enumerated() {
            let want = Self.words(expected[n]), got = Self.words(turn.text)
            print("turn \(n + 1): starts at \(Int(turn.start)) s, \(want.filter(got.contains).count) of \(want.count) words")
        }
        // Made-up voices only, so what was not expected can be shown.
        for turn in spoken.dropFirst(4) { print("extra turn: \(turn.side.rawValue) at \(Int(turn.start)) s, \"\(turn.text)\"") }
        let all = Self.words(meeting.turns.map(\.text).joined(separator: " "))
        report("no dictated word is in the meeting", !all.contains("pineapples") && !all.contains("windowsill"))
        print("left out: \(meeting.leftOut.map { "\(Int($0.start)) to \(Int($0.end.rounded(.up))) s" }.joined(separator: ", "))")
        report("the dictation is marked", meeting.leftOut.count == 1 && meeting.turns.contains { $0.text == Self.leftOutLine })
        report("the dictation was delivered", parts.model.recent.first.map { Self.words($0.text).contains("pineapples") } == true)
        report("no side missing", meeting.missing.isEmpty)
        print("gaps: \(meeting.gaps.values.reduce(0, +)), not written: \(meeting.notWritten.count)")
    }

    /// Dies in the middle, as a force-quit would. `after` then looks at what is left.
    private func recordAndDie() async {
        await parts.meetings.start()
        await feed(seconds: 34) { _ in }
        print("force-quit after 34 s of sound")
        fflush(stdout)
        kill(getpid(), SIGKILL)
    }

    private func afterDying() async {
        report("the meeting is there at the next start", meeting != nil)
        report("transcribed by itself", await wait(180) { self.meeting?.state == .done })
        guard let meeting else { return }
        print(String(format: "%.1f s of 34 are there, %d turns: %@", meeting.seconds, meeting.turns.count, meeting.turns.map(\.side.rawValue).joined(separator: " ")))
        report("at most 10 s are missing", meeting.seconds >= 24)
        report("marked as cut off", meeting.stopReason == .crash)
    }

    /// 60 minutes of meeting, fed as fast as it is taken, then timed until its text is there.
    private func anHour() async {
        await parts.meetings.start()
        let quiet = [Float](repeating: 0, count: Int(Self.rate))
        for minute in 0..<60 {
            for second in 0..<60 {
                let at = Double(minute * 60 + second)
                // A sentence from one side or the other every 6 s.
                let part = second % 6
                let spoken = second / 6 % 2 == 0 ? me[minute % 2] : them[minute % 2]
                let slice = { (voice: [Float]) -> [Float] in
                    let from = part * Int(Self.rate)
                    guard from < voice.count else { return quiet }
                    let piece = Array(voice[from..<min(from + Int(Self.rate), voice.count)])
                    return piece + quiet.dropLast(piece.count)
                }
                let isMine = second / 6 % 2 == 0
                fed.deliver(me: isMine ? slice(spoken) : quiet, them: isMine ? quiet : slice(spoken), at: at)
            }
            try? await Task.sleep(for: .milliseconds(400))
        }
        await parts.meetings.stop(.user)
        let began = ContinuousClock.now
        let usage = Usage()
        report("transcribed", await wait(400) { self.meeting?.state == .done })
        let took = began.duration(to: .now) / .seconds(1)
        usage.report("while transcribing the hour")
        print(String(format: "%.0f s of meeting, %d turns, transcribed in %.0f s", meeting?.seconds ?? 0, meeting?.turns.count ?? 0, took))
        report("within 3 minutes", took <= 180)
    }

    private func quitAndSleep() async {
        // Sleep, as macOS announces it, to this app only.
        await parts.meetings.start()
        await feed(seconds: 8) { _ in }
        let center = NSWorkspace.shared.notificationCenter
        center.post(name: NSWorkspace.willSleepNotification, object: NSWorkspace.shared)
        report("sleep stops the meeting and keeps it", await wait(10) { self.meeting?.stopReason == .sleep })
        center.post(name: NSWorkspace.didWakeNotification, object: NSWorkspace.shared)
        report("transcribed after waking", await wait(120) { self.meeting?.state == .done })

        await parts.meetings.start()
        await feed(seconds: 8) { _ in }
        parts.controller.handle(.start)
        await dictation.feed(Self.at16k(secret), atRealSpeed: true)
        var hasQuit = false
        var waitsAgain = true
        let began = ContinuousClock.now
        // Once saved the app asks itself to quit again, and that second time has to go through.
        let waits = parts.saveBeforeQuitting {
            hasQuit = true
            waitsAgain = self.parts.saveBeforeQuitting {}
        }
        report("a quit waits for the dictation and the meeting", waits)
        report("and then goes", await wait(6) { hasQuit })
        report("the second Quit goes through", !waitsAgain)
        print(String(format: "quit after %.2f s", began.duration(to: .now) / .seconds(1)))
        report("the meeting is kept, stopped by the quit", meeting?.stopReason == .quit)
        report("the dictation is saved", await wait(3) { self.parts.model.recent.first.map { Self.words($0.text).contains("pineapples") } == true })
    }

    /// Records a meeting and a dictation, then quits or relaunches the way the app does it, through its own delegate.
    /// The app has to be gone within seconds; `left` then looks at what it saved.
    private func leave(_ go: () -> Void) async {
        delegate.parts = parts
        NSApp.delegate = delegate
        await parts.meetings.start()
        await feed(seconds: 8) { _ in }
        parts.controller.handle(.start)
        await dictation.feed(Self.at16k(secret), atRealSpeed: true)
        print("leaving while a dictation and a meeting record")
        fflush(stdout)
        go()
        try? await Task.sleep(for: .seconds(8))
        report("the app is gone within 8 s", false)
        fflush(stdout)
        exit(1)
    }

    private func left() async {
        report("the meeting is kept, stopped by the quit", meeting?.stopReason == .quit)
        report("the dictation is saved", parts.model.recent.first.map { Self.words($0.text).contains("pineapples") } == true)
        report("the meeting gets its text", await wait(180) { self.meeting?.state == .done })
    }

    private func startedAgain() {
        let found = "started again: yes\nmeeting stopped by the quit: \(meeting?.stopReason == .quit ? "yes" : "NO")\n"
        try? Data(found.utf8).write(to: data.appending(path: "relaunched.txt"))
        print(found)
    }

    /// A meeting of just under 5 minutes, with the number of the app's threads every 10 s and whether the display is
    /// off. The Meetings page is open, long enough to scroll. It changes no setting: the display goes off when it would
    /// anyway, so start it on a Mac that has been left alone for a while, with the display still on.
    private func threadsOverTime() async {
        for n in 1...40 {
            let turns = (0..<60).map { Turn(side: $0 % 2 == 0 ? .me : .them, start: Double($0 * 6), text: Self.mine[$0 % 2]) }
            parts.library.meetings.append(
                Meeting(
                    id: UUID(), name: "Made-up meeting \(n)", startedAt: Date(timeIntervalSinceNow: Double(-n) * 3600), seconds: 360,
                    hasVideo: false, missing: [], stopReason: .user, state: .done, turns: turns, peaksMe: [], peaksThem: [],
                    leftOut: [], triedByItself: false))
        }
        parts.show(.meetings)
        await parts.meetings.start()
        var counts: [(threads: Int, isDark: Bool)] = []
        await feed(seconds: 290) { second in
            guard second % 10 == 0 else { return }
            let now = (threads: Self.threadCount(), isDark: CGDisplayIsAsleep(CGMainDisplayID()) != 0)
            counts.append(now)
            print("at \(second) s: \(now.threads) threads, display \(now.isDark ? "off" : "on")")
            fflush(stdout)
        }
        await parts.meetings.stop(.user)
        let dark = counts.filter(\.isDark).map(\.threads)
        report("read with the display off", !dark.isEmpty)
        // Level: the last readings are no higher than the early ones, give or take what the system's own pools do.
        let early = counts.dropFirst(3).prefix(6).map(\.threads).max() ?? 0, late = counts.suffix(6).map(\.threads).max() ?? .max
        print("most threads early \(early), at the end \(late)")
        report("the number of threads stays level", late <= early + 4)
    }

    /// Ten dictations while a meeting records: from the shortcut's action until the recorder records, which is inside
    /// that one call. The recorder is the stand-in, so the time a real microphone takes to open is not in it.
    private func startsDuringAMeeting() async {
        await parts.meetings.start()
        await feed(seconds: 3) { _ in }
        var times: [Double] = []
        for _ in 0..<10 {
            let began = ContinuousClock.now
            parts.controller.handle(.start)
            times.append(began.duration(to: .now) / .milliseconds(1))
            await dictation.feed(Self.at16k(secret), atRealSpeed: true)
            parts.controller.handle(.stop)
            try? await Task.sleep(for: .seconds(1))
        }
        report("the meeting is still recording", parts.meetings.isRecording)
        await parts.meetings.stop(.user)
        var load = [Double](repeating: 0, count: 3)
        getloadavg(&load, 3)
        print("milliseconds: \(times.map { String(format: "%.1f", $0) }.joined(separator: " ")), load of the Mac \(Int(load[0]))")
        report("each starts within 150 ms", times.allSatisfy { $0 <= 150 })
    }

    private static func threadCount() -> Int {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let threads else { return -1 }
        for i in 0..<Int(count) { mach_port_deallocate(mach_task_self_, threads[i]) }
        vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.stride))
        return Int(count)
    }

    // MARK: Sound

    /// Both sides in real time: my sentences at 2 and 30 s, theirs at 15 and 43 s, silence between.
    private func feed(seconds: Int, each: (Int) -> Void) async {
        let step = Int(Self.rate / 10)
        func track(_ voices: [(Int, [Float])]) -> [Float] {
            var all = [Float](repeating: 0, count: seconds * Int(Self.rate))
            for (at, voice) in voices {
                let from = at * Int(Self.rate)
                for (i, sample) in voice.enumerated() where from + i < all.count { all[from + i] = sample }
            }
            return all
        }
        let mineTrack = track([(2, me[0]), (30, me[1]), (50, secret)])
        let theirTrack = track([(15, them[0]), (41, them[1])])
        let began = ContinuousClock.now
        for n in 0..<seconds * 10 {
            if n % 10 == 0 { each(n / 10) }
            try? await Task.sleep(until: began + .milliseconds((n + 1) * 100), clock: .continuous)
            let range = n * step..<(n + 1) * step
            fed.deliver(me: Array(mineTrack[range]), them: Array(theirTrack[range]), at: Double(n) / 10)
        }
    }

    private static func at48k(_ samples: [Float]) -> [Float] {
        samples.indices.flatMap { i in
            let next = i + 1 < samples.count ? samples[i + 1] : samples[i]
            return [samples[i], (2 * samples[i] + next) / 3, (samples[i] + 2 * next) / 3]
        }
    }

    private static func at16k(_ samples: [Float]) -> [Float] {
        stride(from: 0, to: samples.count, by: 3).map { samples[$0] }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "harbour", with: "harbor")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The app's own processor time, memory and energy since this was made.
    private struct Usage {
        private let began = ContinuousClock.now
        private let start = Usage.now()

        private static func now() -> (cpu: Double, energy: Double, memory: Double) {
            var info = rusage_info_v6()
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0) }
            }
            var time = mach_timebase_info()
            mach_timebase_info(&time)
            let ticks = Double(info.ri_user_time + info.ri_system_time)
            return (ticks * Double(time.numer) / Double(time.denom) / 1e9, Double(info.ri_energy_nj) / 1e9, Double(info.ri_phys_footprint) / 1e6)
        }

        func report(_ when: String) {
            let end = Usage.now(), took = began.duration(to: .now) / .seconds(1)
            var load = [Double](repeating: 0, count: 3)
            getloadavg(&load, 3)
            print(
                String(
                    format: "%@, over %.0f s: processor %.1f%% of one core, memory %.0f MB, energy %.2f W, load of the Mac %.0f",
                    when, took, (end.cpu - start.cpu) / took * 100, end.memory, (end.energy - start.energy) / took, load[0]))
            fflush(stdout)
        }
    }

    private func wait(_ seconds: Double, until done: () async -> Bool) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return await done()
    }

    private func report(_ check: String, _ ok: Bool) {
        if !ok { failures += 1 }
        print("\(check): \(ok ? "yes" : "NO")")
        fflush(stdout)
    }
}
