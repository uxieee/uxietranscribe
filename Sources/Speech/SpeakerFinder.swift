import Contracts
import CoreML
import FluidAudio
import Foundation

/// Who was heard when, as the model names them.
struct HeardSpeakers: Sendable {
    var spans: [(label: String, start: Double, end: Double)]
}

/// The speaker model. Replaced in tests.
protocol VoicePipeline: Sendable {
    /// What the model hears in up to 10 s of sound.
    func part(_ samples: [Float]) async throws -> any Sendable
    /// Puts the voices of all the parts into speakers. `starts` is where each part begins, in seconds.
    func speakers(_ parts: [any Sendable], starts: [Double]) async throws -> HeardSpeakers
    /// The voice in up to 10 s of one person's speech.
    func embed(_ samples: [Float]) async throws -> [Float]
}

/// Finds who speaks when in a recording. The sound and the voices stay in memory. Every dictation goes first.
public actor SpeakerFinder: SpeakerFinding {
    private static let window = 10 * 16_000
    private static let shortestVoice = 10.0
    /// More than this of one voice adds nothing.
    private static let longestVoice = 300 * 16_000

    /// Each window starts this far after the one before, the step the model was made for, so every moment is heard five times.
    private let step: Int
    private let pipeline: @Sendable () async throws -> any VoicePipeline
    private var isDictating = false
    private var running: [UUID: @Sendable () -> Void] = [:]

    public init(models: SpeakerModels) {
        self.init(models: models, step: 2 * 16_000)
    }

    init(models: SpeakerModels, step: Int) {
        let loaded = LoadedPipeline(models: models)
        self.init(pipeline: { try await loaded.get() }, step: step)
    }

    init(pipeline: @escaping @Sendable () async throws -> any VoicePipeline, step: Int = 2 * 16_000) {
        self.pipeline = pipeline
        self.step = step
    }

    /// A window is being heard right now.
    var isWorking: Bool { !running.isEmpty }

    /// While on, nothing runs: the window being heard stops, and is heard again afterwards.
    public func setDictating(_ on: Bool) {
        isDictating = on
        if on { for stop in running.values { stop() } }
    }

    public func find(in url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> FoundSpeakers {
        try await waitForDictation()
        let pipeline = try await pipeline()
        let reader = try await MediaReader(url: url)
        var parts: [any Sendable] = []
        var starts: [Double] = []
        var held: [Float] = []  // from `start` on
        var start = 0
        var reported = 0.0
        var isAtEnd = false

        while !isAtEnd {
            try await waitForDictation()
            let piece: [Float]?
            do {
                piece = try await reader.next()
            } catch is MediaError where start + held.count > 0 {
                // A file that is cut off or damaged ends where it can no longer be read.
                try Task.checkCancellation()
                piece = nil
            }
            if let piece {
                held += piece
            } else {
                isAtEnd = true
            }
            // At the end, the rest is heard unless the window before already covered all of it.
            while held.count >= Self.window || (isAtEnd && held.count > (start == 0 ? 0 : Self.window - step)) {
                let sound = Array(held.prefix(Self.window))
                if sound.contains(where: { $0 != 0 }) {
                    parts.append(try await giveWay { try await pipeline.part(sound) })
                    starts.append(Double(start) / 16_000)
                }
                let passed = min(step, held.count)
                held.removeFirst(passed)
                start += passed
                // Below 1 until the voices are put into speakers.
                let done = min(0.9, Double(start) / max(1, reader.seconds * 16_000))
                if done > reported {
                    reported = done
                    progress(done)
                }
            }
        }
        try await waitForDictation()
        var found = FoundSpeakers(spans: [])
        if !parts.isEmpty {
            found = Self.numbered(try await pipeline.speakers(parts, starts: starts))
        }
        try Task.checkCancellation()
        progress(1)
        return found
    }

    public func voice(in url: URL, spans: [SpeakerSpan]) async throws -> VoiceNumbers? {
        try await waitForDictation()
        let pipeline = try await pipeline()
        let wanted = spans.map { (from: Self.sample($0.start), to: Self.sample($0.end)) }
            .filter { $0.to > $0.from }
            .sorted { $0.from < $1.from }
        guard let last = wanted.map(\.to).max() else { return nil }
        let reader = try await MediaReader(url: url)
        var sounds = [[Float]](repeating: [], count: wanted.count)
        var (position, kept) = (0, 0)
        while position < last, kept < Self.longestVoice {
            try await waitForDictation()
            let next: [Float]?
            do {
                next = try await reader.next()
            } catch is MediaError where position > 0 {
                try Task.checkCancellation()
                next = nil
            }
            guard let piece = next else { break }
            for (i, span) in wanted.enumerated() {
                let from = max(span.from, position)
                let to = min(span.to, position + piece.count, from + Self.longestVoice - kept)
                guard to > from else { continue }
                sounds[i] += piece[from - position..<to - position]
                kept += to - from
            }
            position += piece.count
        }
        let seconds = Double(kept) / 16_000
        guard seconds >= Self.shortestVoice else { return nil }

        var sum: [Float] = []
        var weight: Float = 0
        for sound in sounds {
            for from in stride(from: 0, to: sound.count, by: Self.window) {
                let piece = Array(sound[from..<min(from + Self.window, sound.count)])
                // A scrap at the end of a stretch says little about a voice.
                guard piece.count >= 8_000 else { continue }
                let numbers = try await giveWay { try await pipeline.embed(piece) }
                if sum.isEmpty { sum = [Float](repeating: 0, count: numbers.count) }
                for j in sum.indices { sum[j] += numbers[j] * Float(piece.count) }
                weight += Float(piece.count)
            }
        }
        guard weight > 0 else { return nil }
        return VoiceNumbers(numbers: sum.map { $0 / weight }, seconds: seconds)
    }

    /// Runs `work`, and again from the start when a dictation stopped it.
    private func giveWay<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        while true {
            try await waitForDictation()
            let id = UUID()
            let task = Task(priority: .utility) { try await work() }
            running[id] = { task.cancel() }
            let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
            running[id] = nil
            try Task.checkCancellation()
            switch result {
            case .success(let value): return value
            case .failure(let error): if !task.isCancelled { throw error }
            }
        }
    }

    private func waitForDictation() async throws {
        try Task.checkCancellation()
        while isDictating { try await Task.sleep(for: .milliseconds(20)) }
    }

    private static func sample(_ seconds: Double) -> Int {
        Int((min(max(0, seconds), 48 * 3_600) * 16_000).rounded())
    }

    /// Speakers get the numbers 1, 2, 3 in the order they first speak. One speaker's stretches that touch are joined.
    private static func numbered(_ heard: HeardSpeakers) -> FoundSpeakers {
        var numbers: [String: Int] = [:]
        var spans: [SpeakerSpan] = []
        var latest: [Int: Int] = [:]  // speaker to its last span
        for span in heard.spans.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            let speaker = numbers[span.label] ?? numbers.count + 1
            numbers[span.label] = speaker
            if let i = latest[speaker], span.start <= spans[i].end {
                spans[i] = SpeakerSpan(speaker: speaker, start: spans[i].start, end: max(spans[i].end, span.end))
            } else {
                latest[speaker] = spans.count
                spans.append(SpeakerSpan(speaker: speaker, start: span.start, end: span.end))
            }
        }
        return FoundSpeakers(spans: spans)
    }
}

/// The model, read from disk the first time it is needed and kept.
private actor LoadedPipeline {
    private let models: SpeakerModels
    private var pipeline: CommunityPipeline?

    init(models: SpeakerModels) {
        self.models = models
    }

    func get() async throws -> any VoicePipeline {
        guard await models.status() == .ready else {
            pipeline = nil
            throw EngineError.notDownloaded
        }
        if let pipeline { return pipeline }
        let loaded = try await CommunityPipeline.load(from: models.folder)
        pipeline = loaded
        return loaded
    }
}

/// FluidAudio's offline speaker pipeline. The models are read here and handed over, because the library's own
/// loader downloads what it misses into a folder of its own.
private final class CommunityPipeline: VoicePipeline, @unchecked Sendable {
    private let manager = OfflineDiarizerManager()

    private init(models: OfflineDiarizerModels) {
        manager.initialize(models: models)
    }

    /// Reading a model blocks, so it runs outside any actor.
    @concurrent static func load(from folder: URL) async throws -> CommunityPipeline {
        func model(_ name: String, _ units: MLComputeUnits) throws -> MLModel {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            configuration.allowLowPrecisionAccumulationOnGPU = true
            return try MLModel(contentsOf: folder.appendingPathComponent(name), configuration: configuration)
        }
        let start = Date()
        return CommunityPipeline(
            models: OfflineDiarizerModels(
                segmentationModel: try model(ModelNames.OfflineDiarizer.segmentationPath, .all),
                fbankModel: try model(ModelNames.OfflineDiarizer.fbankPath, .cpuOnly),
                embeddingModel: try model(ModelNames.OfflineDiarizer.embeddingPath, .all),
                pldaRhoModel: try model(ModelNames.OfflineDiarizer.pldaRhoPath, .all),
                pldaPsi: try psi(folder.appendingPathComponent(SpeakerModels.parameters)),
                compilationDuration: Date().timeIntervalSince(start)))
    }

    /// One table of numbers from the parameters file, stored as base64 floats.
    private static func psi(_ url: URL) throws -> [Double] {
        struct Parameters: Decodable {
            struct Tensor: Decodable { let data_base64: String }
            let tensors: [String: Tensor]
        }
        let parameters = try JSONDecoder().decode(Parameters.self, from: Data(contentsOf: url))
        guard let encoded = parameters.tensors["psi"]?.data_base64,
            let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters), !data.isEmpty
        else { throw EngineError.notDownloaded }
        return data.withUnsafeBytes { bytes in
            (0..<data.count / 4).map { Double(bytes.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self)) }
        }
    }

    func part(_ samples: [Float]) async throws -> any Sendable {
        try await manager.prepareWindow(audio: samples)
    }

    func speakers(_ parts: [any Sendable], starts: [Double]) async throws -> HeardSpeakers {
        let features = try DiarizationFeatures.concatenating(parts.map { $0 as! DiarizationFeatures }, startTimes: starts)
        // Nobody to put into speakers.
        guard features.embeddingCount > 0 else { return HeardSpeakers(spans: []) }
        let result = try manager.cluster(
            PreparedDiarization(features: features, audioSource: ArrayAudioSampleSource(samples: [])))
        return HeardSpeakers(
            spans: result.segments.map {
                ($0.speakerId, Double($0.startTimeSeconds), Double($0.endTimeSeconds))
            })
    }

    func embed(_ samples: [Float]) async throws -> [Float] {
        let numbers = try await manager.embedSpans(
            audioSource: ArrayAudioSampleSource(samples: samples), spans: [0..<Double(samples.count) / 16_000])
        return numbers[0]
    }
}
