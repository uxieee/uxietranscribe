import Contracts
import FluidAudio
import Foundation

public enum EngineError: Error, Equatable {
    /// The model isn't on this Mac. Loading doesn't download it.
    case notDownloaded
    /// Nothing has been loaded yet.
    case noModel
}

/// Turns sound into text with one loaded model.
public actor Engine {
    private struct Loaded {
        let id: ModelID
        let manager: AsrManager
        /// For files and meetings. One window at a time, so a dictation waits for one window at most.
        let long: AsrManager
    }

    private let store: ModelStore
    private var loaded: Loaded?
    private var wanted = 0
    private var loading: Task<Void, Error>?
    private var gate = WarmGate()

    public init(store: ModelStore) {
        self.store = store
    }

    /// Loads and warms a model. The one before it keeps working until this one is ready.
    /// When two loads overlap, the later call wins.
    public func load(_ id: ModelID) async throws {
        wanted += 1
        let turn = wanted
        guard loaded?.id != id else { return }
        let task = Task { try await prepare(id, turn: turn) }
        loading = task
        defer { if turn == wanted { loading = nil } }
        try await task.value
    }

    private func prepare(_ id: ModelID, turn: Int) async throws {
        guard await store.isOnDisk(id) else { throw EngineError.notDownloaded }
        do {
            let models = try await Self.read(id, from: store.folder(id))
            let manager = AsrManager(models: models)
            let long = AsrManager(config: ASRConfig(parallelChunkConcurrency: 1), models: models)
            _ = try await Self.run(manager, [Float](repeating: 0, count: 16_000), reuse: nil)
            if turn == wanted { loaded = Loaded(id: id, manager: manager, long: long) }
        } catch {
            await store.loaded(id, false)
            throw error
        }
        await store.loaded(id, true)
    }

    /// Reading a model blocks for up to minutes, so it runs outside the actor and the old model keeps answering.
    @concurrent private static func read(_ id: ModelID, from folder: URL) async throws -> AsrModels {
        switch id {
        case .ultra, .v3, .v2, .redux:
            try AsrModels.loadLocal(from: folder, version: id.version)
        case .phonon2:
            // Only this call loads its three window sizes, which make short clips faster. It has network code,
            // but `ModelStore` keeps FluidAudio offline unless a download is running.
            try await AsrModels.downloadAndLoad(to: folder, version: id.version)
        }
    }

    public func isReady() -> Bool { loaded != nil }

    /// 16 kHz mono in, text out. The sound stays in memory. Waits when the first model is still loading.
    public func transcribe(_ samples: [Float], reuse: BatchWindowReuseContext?) async throws -> String {
        while loaded == nil, let loading { try await loading.value }
        guard let loaded else { throw EngineError.noModel }
        gate.realPassStarted()
        defer { gate.realPassEnded(at: .now) }
        let start = ContinuousClock.now
        let text = try await Self.run(loaded.manager, Self.padded(samples), reuse: reuse)
        // With reuse, part of the work was done earlier, so the time says nothing about speed.
        if reuse == nil {
            let took = (ContinuousClock.now - start) / .seconds(1)
            await store.recordSpeed(loaded.id, audio: Double(samples.count) / 16_000, took: took)
        }
        return text
    }

    /// The model that files and meetings are transcribed with now.
    var model: ModelID? { loaded?.id }

    /// The words and when they were said, in seconds from the start of `samples`. Records no speed.
    /// Cancelling stops it after the window it is on.
    func transcribeTimed(_ samples: [Float], reuse: BatchWindowReuseContext?) async throws -> [TimedWord] {
        while loaded == nil, let loading { try await loading.value }
        guard let loaded else { throw EngineError.noModel }
        var state = TdtDecoderState.make()
        let result = try await loaded.long.transcribe(
            Self.padded(samples), decoderState: &state, language: .english, reuse: reuse)
        return Self.words(result.text, timings: result.tokenTimings, seconds: Double(samples.count) / 16_000)
    }

    /// A model that gives no times gets its words spread evenly. No time goes past the end of the sound.
    static func words(_ text: String, timings: [TokenTiming]?, seconds: Double) -> [TimedWord] {
        if let timings, !timings.isEmpty {
            return buildWordTimings(from: timings).map {
                TimedWord(text: $0.word, start: min($0.startTime, seconds), end: min($0.endTime, seconds))
            }
        }
        let words = text.split(whereSeparator: \.isWhitespace)
        let each = seconds / Double(max(1, words.count))
        return words.enumerated().map {
            TimedWord(text: String($1), start: Double($0) * each, end: Double($0 + 1) * each)
        }
    }

    /// One silent pass that nobody waits for: no speed is recorded and nothing comes back.
    func wake() async {
        guard let loaded, gate.claim(at: .now) else { return }
        defer { gate.warmEnded() }
        _ = try? await Self.run(loaded.manager, [Float](repeating: 0, count: 16_000), reuse: nil)
    }

    private static func run(
        _ manager: AsrManager, _ samples: [Float], reuse: BatchWindowReuseContext?
    ) async throws -> String {
        var state = TdtDecoderState.make()
        return try await manager.transcribe(samples, decoderState: &state, language: .english, reuse: reuse).text
    }

    /// FluidAudio refuses very short sound, so anything under a second gets silence after it.
    static func padded(_ samples: [Float]) -> [Float] {
        samples + [Float](repeating: 0, count: max(0, 16_000 - samples.count))
    }
}

extension Engine: SpeechEngine {
    static let joinMode = JoinMode.pauses

    public func makeSession() -> any SpeechSession {
        LiveSession(
            transcribe: { try await self.transcribe($0, reuse: $1) }, segmenter: PauseSegmenter(mode: Self.joinMode),
            wake: { await self.wake() })
    }
}
