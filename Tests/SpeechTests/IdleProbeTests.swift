import Contracts
import FluidAudio
import Foundation
import Testing

@testable import Speech

private let environment = ProcessInfo.processInfo.environment

/// How slow is a pass after the app has been idle, and why? Prints numbers only. Run one at a time with
/// UXIE_IDLE="5,30,60" (seconds). UXIE_PRIME="none,100,2000" runs each idle time once per entry: a number starts one
/// silent pass and measures a pass that many milliseconds later, like a dictation that stops then. UXIE_AUDIO is the length of the measured dictation (9 s).
@Suite(.serialized, .timeLimit(.minutes(20)), .enabled(if: environment["UXIE_IDLE"] != nil))
struct IdleProbeTests {
    @Test func passAfterIdling() async throws {
        AppLogger.minimumLevel = .warning
        AppLogger.mirrorsToConsole = false
        let models = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("uxietranscribe/Models")
        let engine = Engine(store: ModelStore(root: models, speeds: URL(filePath: "/dev/null"), fetch: { _, _, _ in }))
        try await engine.load(.ultra)
        let long = try await Voice.say(
            "Good morning everyone. Today I would like to talk about the garden behind the old library. "
                + "The roses need more water in the summer, and the benches should be painted before the end of the month.")
        let sound = Array(long.prefix(Int(environment["UXIE_AUDIO"] ?? "9")! * 16_000))

        // The app calls from its main actor, so "high" is the closest to what it does.
        let priority: TaskPriority = environment["UXIE_HIGH"] != nil ? .userInitiated : .medium
        try await Task(priority: priority) { try await measure(engine, sound, long) }.value
    }

    /// The built fix, as the app uses it: sound arrives as it is spoken, and the time is from stop to text.
    /// UXIE_SESSION="2,10" is the lengths in seconds. "off" is a session that never runs a silent pass.
    private func throughSessions(_ engine: Engine, _ sentences: [Float], idle: Int) async throws {
        for length in environment["UXIE_SESSION"]!.split(separator: ",").map({ Int($0)! }) {
          var sound: [Float] = []
          while sound.count < length * 16_000 { sound += sentences }
          sound.removeLast(sound.count - length * 16_000)
          for wakes in ["off", "on"] {
            try await Task.sleep(for: .seconds(idle))
            let before = Memory.now()
            let session: any SpeechSession =
                wakes == "on"
                ? await engine.makeSession()
                : LiveSession(transcribe: { try await engine.transcribe($0, reuse: $1) }, mode: Engine.joinMode)
            let start = ContinuousClock.now
            for (n, from) in stride(from: 0, to: sound.count, by: 1_600).enumerated() {
                await session.append(Array(sound[from..<min(from + 1_600, sound.count)]))
                try await Task.sleep(until: start + .milliseconds(100 * (n + 1)), clock: .continuous)
            }
            let paged = Memory.now()
            let stop = ContinuousClock.now
            _ = await session.finish()
            let took = (ContinuousClock.now - stop) / .milliseconds(1)
            var warm: [Double] = []
            for _ in 0..<5 {
                let from = ContinuousClock.now
                _ = try await engine.transcribe(Array(sentences.prefix(9 * 16_000)), reuse: nil)
                warm.append((ContinuousClock.now - from) / .milliseconds(1))
            }
            var load = [0.0, 0, 0]
            getloadavg(&load, 3)
            print(
                String(
                    format: "SESSION,%d,audio,%d,wakes,%@,stop,%.0f,warm9s,%.0f,resident,%.0f,pageins,%d,%d,load,%.0f",
                    idle, length, wakes, took, warm.sorted()[2], before.resident, paged.pageins - before.pageins,
                    Memory.now().pageins - paged.pageins, load[0]))
          }
        }
    }

    private func measure(_ engine: Engine, _ sound: [Float], _ sentences: [Float]) async throws {
        for _ in 0..<3 { _ = try await engine.transcribe(sound, reuse: nil) }

        func ms(_ body: () async throws -> Void) async rethrows -> Double {
            let start = ContinuousClock.now
            try await body()
            return (ContinuousClock.now - start) / .milliseconds(1)
        }
        let modes = (environment["UXIE_PRIME"] ?? "none").split(separator: ",").map { String($0) }
        for seconds in environment["UXIE_IDLE"]!.split(separator: ",").map({ Int($0)! }) {
          if environment["UXIE_SESSION"] != nil {
              try await throughSessions(engine, sentences, idle: seconds)
              continue
          }
          for mode in modes {
            let primeLead = Int(mode)
            try await Task.sleep(for: .seconds(seconds))
            let before = Memory.now()
            var primer: Task<Double, Error>?
            if let lead = primeLead {
                primer = Task {
                    try await ms { _ = try await engine.transcribe([Float](repeating: 0, count: 16_000), reuse: nil) }
                }
                try await Task.sleep(for: .milliseconds(lead))
            }
            let between = Memory.now()
            let first = try await ms { _ = try await engine.transcribe(sound, reuse: nil) }
            let prime = try await primer?.value ?? 0
            let after = Memory.now()
            var warm: [Double] = []
            for _ in 0..<5 { warm.append(try await ms { _ = try await engine.transcribe(sound, reuse: nil) }) }
            var load = [0.0, 0, 0]
            getloadavg(&load, 3)
            print(
                String(
                    format: "IDLE,%d,lead,%@,prime,%.0f,first,%.0f,warm,%.0f,resident,%.0f,compressed,%.0f,pageins,%d,%d,load,%.0f",
                    seconds, mode, prime, first, warm.sorted()[2], before.resident, before.compressed,
                    between.pageins - before.pageins, after.pageins - between.pageins, load[0]))
          }
        }
    }
}

/// What macOS has done with this process's memory. MB, and pages read back from disk or the compressor.
private struct Memory {
    var resident = 0.0, compressed = 0.0, pageins = 0

    static func now() -> Memory {
        var vm = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        var events = task_events_info_data_t()
        var number = mach_msg_type_number_t(MemoryLayout<task_events_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &events) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(number)) {
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &number)
            }
        }
        return Memory(
            resident: Double(vm.resident_size) / 1_048_576, compressed: Double(vm.compressed) / 1_048_576,
            pageins: Int(events.pageins))
    }
}
