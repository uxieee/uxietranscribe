import Contracts
import FluidAudio
import Foundation
import Network
import Testing
import os

@testable import Speech

/// The download itself is faked here; EngineLiveTests does the real one.
/// One at a time, because FluidAudio's offline switch counts for the whole process.
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ModelStoreTests {
    @Test func theCatalogListsEveryModel() {
        #expect(ModelCatalog.all.map(\.id) == [.ultra, .phonon2, .v3, .v2, .redux])
        #expect(ModelCatalog.all.map(\.downloadMB) == [630, 360, 480, 460, 220])
        // Published, and only where the figure is from the same table as the rest: v2's isn't.
        #expect(ModelCatalog.all.map(\.cleanErrorPercent) == [2.13, 2.47, 2.27, nil, 2.71])
        // Each note says why someone would choose the model.
        #expect(
            ModelCatalog.all.map(\.note) == [
                "Best to start with", "Small, fewer mistakes than Redux", "What Ultra was made from",
                "Made for English", "Smallest, but slower",
            ])
    }

    /// The commits these two were measured at.
    @Test func theNewModelsComeFromTheirOwnPinnedRepositories() {
        #expect(ModelID.v2.repository == "FluidInference/parakeet-tdt-0.6b-v2-coreml")
        #expect(ModelID.v2.commit == "ee09c569f73759e6d44c9bd16766f477b2b36d39")
        #expect(ModelID.redux.repository == "FluidInference/parakeet-redux-coreml")
        #expect(ModelID.redux.commit == "8c5ef97a29cd120dc76b354b3f22b7fec3b486f9")
    }

    @Test(arguments: [ModelID.v2, .redux])
    func aNewModelIsDownloadedAndDeleted(_ id: ModelID) async throws {
        try await withFolder { root in
            let store = ModelStore(root: root) { id, folder, _ in try writeModel(id, at: folder) }
            try await store.download(id)
            #expect(await store.status(id) == .ready)
            #expect(await ModelStore(root: root).status(id) == .ready)
            try await store.delete(id, inUse: .ultra)
            #expect(await store.status(id) == .absent)
            #expect(!FileManager.default.fileExists(atPath: store.folder(id).path))
        }
    }

    @Test func nothingDownloadedIsAbsent() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root)
            for id in ModelID.allCases { #expect(await store.status(id) == .absent) }
        }
    }

    @Test func finishedDownloadIsReadyAlsoAfterRestart() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root) { id, folder, _ in try writeModel(id, at: folder) }
            try await store.download(.ultra)
            #expect(await store.status(.ultra) == .ready)
            #expect(await store.status(.v3) == .absent)
            #expect(await ModelStore(root: root).status(.ultra) == .ready)
        }
    }

    @Test func cancelledDownloadIsAbsentAndCanBeRetried() async throws {
        try await withFolder { root in
            let attempts = Counter()
            let store = ModelStore(root: root) { id, folder, _ in
                // Every file is there, but the first attempt never gets to the end.
                try writeModel(id, at: folder)
                if await attempts.next() == 1 { try await Task.sleep(for: .seconds(60)) }
            }
            let download = Task { try await store.download(.ultra) }
            try await waitUntil("the download to start") { await attempts.count > 0 }
            await store.cancel(.ultra)
            #expect(await store.status(.ultra) == .absent)
            await #expect(throws: CancellationError.self) { try await download.value }
            #expect(await store.status(.ultra) == .absent)
            #expect(await ModelStore(root: root).status(.ultra) == .absent, "a leftover folder must not look ready")

            try await store.download(.ultra)
            #expect(await store.status(.ultra) == .ready)
        }
    }

    @Test func retryRightAfterCancelWaitsForTheOldDownload() async throws {
        try await withFolder { root in
            let attempts = Counter()
            let store = ModelStore(root: root) { id, folder, _ in
                if await attempts.next() == 1 { try await Task.sleep(for: .seconds(60)) }
                try writeModel(id, at: folder)
            }
            let first = Task { try await store.download(.ultra) }
            try await waitUntil("the download to start") { await attempts.count > 0 }
            await store.cancel(.ultra)
            try await store.download(.ultra)
            #expect(await store.status(.ultra) == .ready)
            _ = await first.result
            #expect(await store.status(.ultra) == .ready)
        }
    }

    @Test func partlyDownloadedFolderIsAbsent() async throws {
        try await withFolder { root in
            let folder = root.appendingPathComponent(ModelStore.folderName(.ultra))
            try writeModel(.ultra, at: folder)
            let weights = folder.appendingPathComponent("Encoder.mlmodelc/weights")
            try FileManager.default.moveItem(
                at: weights.appendingPathComponent("weight.bin"),
                to: weights.appendingPathComponent("weight.bin.partial"))
            #expect(await ModelStore(root: root).status(.ultra) == .absent)
        }
    }

    @Test func failedDownloadSaysSoAndCanBeRetried() async throws {
        try await withFolder { root in
            let attempts = Counter()
            let store = ModelStore(root: root) { id, folder, _ in
                if await attempts.next() == 1 { throw URLError(.notConnectedToInternet) }
                try writeModel(id, at: folder)
            }
            await #expect(throws: URLError.self) { try await store.download(.v3) }
            guard case .failed = await store.status(.v3) else {
                Issue.record("expected failed")
                return
            }
            try await store.download(.v3)
            #expect(await store.status(.v3) == .ready)
        }
    }

    @Test func twoCallsShareOneDownload() async throws {
        try await withFolder { root in
            let attempts = Counter()
            let store = ModelStore(root: root) { id, folder, _ in
                _ = await attempts.next()
                try await Task.sleep(for: .milliseconds(50))
                try writeModel(id, at: folder)
            }
            async let a: Void = store.download(.ultra)
            async let b: Void = store.download(.ultra)
            _ = try await (a, b)
            #expect(await attempts.count == 1)
        }
    }

    @Test func updatesShowProgressThenPreparingThenReady() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root) { id, folder, progress in
                // FluidAudio gives the download the first half of its scale.
                progress(DownloadProgress(fractionCompleted: 0.25, phase: .downloading(completedFiles: 1, totalFiles: 4)))
                try await Task.sleep(for: .milliseconds(50))
                progress(DownloadProgress(fractionCompleted: 0.5, phase: .compiling(modelName: "Encoder")))
                try await Task.sleep(for: .milliseconds(50))
                // A file that is already there reports "downloading, 0 of 0". It isn't a download.
                progress(DownloadProgress(fractionCompleted: 0.5, phase: .downloading(completedFiles: 0, totalFiles: 0)))
                try await Task.sleep(for: .milliseconds(50))
                try writeModel(id, at: folder)
            }
            let updates = await store.updates()
            try await store.download(.ultra)
            var seen: [ModelStatus] = []
            for await (id, status) in updates where id == .ultra {
                seen.append(status)
                if status == .ready { break }
            }
            #expect(seen == [.absent, .downloading(0), .downloading(0.5), .preparing, .ready])
        }
    }

    @Test func modelInUseCannotBeDeleted() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root) { id, folder, _ in try writeModel(id, at: folder) }
            try await store.download(.ultra)
            await #expect(throws: ModelStoreError.inUse) { try await store.delete(.ultra, inUse: .ultra) }
            #expect(await store.status(.ultra) == .ready)
        }
    }

    @Test func otherModelCanBeDeleted() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root) { id, folder, _ in try writeModel(id, at: folder) }
            try await store.download(.ultra)
            try await store.download(.v3)
            try await store.delete(.v3, inUse: .ultra)
            #expect(await store.status(.v3) == .absent)
            #expect(await store.status(.ultra) == .ready)
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(ModelStore.folderName(.v3)).path))
        }
    }

    @Test func speedIsTheMedianOfTheLastTwentyAndSurvivesARestart() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root)
            #expect(await store.speed(.ultra) == nil)
            for _ in 0..<10 { await store.recordSpeed(.ultra, audio: 10, took: 10) }
            for n in 1...20 { await store.recordSpeed(.ultra, audio: Double(n) * 10, took: 1) }
            #expect(await store.speed(.ultra) == 105)
            #expect(await store.speed(.v3) == nil)
            #expect(await ModelStore(root: root).speed(.ultra) == 105)
        }
    }

    @Test func engineWithoutAModelIsNotReadyAndNeverDownloads() async throws {
        try await withFolder { root in
            let engine = Engine(store: ModelStore(root: root))
            #expect(await !engine.isReady())
            await #expect(throws: EngineError.notDownloaded) { try await engine.load(.ultra) }
            await #expect(throws: EngineError.noModel) { _ = try await engine.transcribe([0], reuse: nil) }
            let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
            #expect(files.isEmpty)
        }
    }

    @Test func everyModelIsPinnedToAnExactCommit() async {
        _ = ModelStore(root: URL(filePath: "/nowhere"))
        for id in ModelID.allCases {
            #expect(id.commit.count == 40 && id.commit.allSatisfy(\.isHexDigit))
            #expect(ModelRegistry.revisionOverrides[id.repository] == id.commit)
        }
    }

    @Test func filesFromAnotherCommitAreNotReady() async throws {
        try await withFolder { root in
            let store = ModelStore(root: root) { id, folder, _ in try writeModel(id, at: folder) }
            try await store.download(.ultra)
            try Data("main".utf8).write(to: store.folder(.ultra).appendingPathComponent(".fluidaudio-revision"))
            #expect(await store.status(.ultra) == .absent)
            try await store.download(.ultra)
            #expect(await store.status(.ultra) == .ready)
        }
    }

    @Test(.disabled(if: isLive, "real downloads switch the network on"))
    func networkIsOnOnlyWhileADownloadRuns() async throws {
        try await withFolder { root in
            let offline = Counter()
            let store = ModelStore(root: root) { id, folder, _ in
                if ModelHub.offlineMode { _ = await offline.next() }
                if id == .v3 { throw URLError(.timedOut) }
                try await Task.sleep(for: .milliseconds(id == .ultra ? 100 : 10))
                if ModelHub.offlineMode { _ = await offline.next() }
                try writeModel(id, at: folder)
            }
            #expect(ModelHub.offlineMode)
            async let slow: Void = store.download(.ultra)
            async let quick: Void = store.download(.phonon2)
            async let failing: Void? = try? store.download(.v3)
            _ = try await (slow, quick, failing)
            #expect(await offline.count == 0)
            #expect(ModelHub.offlineMode)
        }
    }

    @Test(.disabled(if: isLive, "it points FluidAudio at another server"), arguments: ModelID.allCases)
    func failedLoadKeepsEveryFileAndStaysOffline(_ id: ModelID) async throws {
        let server = try await FakeServer.start()
        let realServer = ModelRegistry.baseURL
        ModelRegistry.baseURL = "http://127.0.0.1:\(server.port)"
        defer {
            ModelRegistry.baseURL = realServer
            server.stop()
        }
        try await withFolder { root in
            // The files are all there, but Core ML can't read them.
            let store = ModelStore(root: root) { id, folder, _ in try writeModel(id, at: folder) }
            try await store.download(id)
            let before = files(in: root)
            await #expect(throws: (any Error).self) { try await Engine(store: store).load(id) }
            #expect(files(in: root) == before)
            #expect(server.visits == 0)
            guard case .failed = await store.status(id) else {
                Issue.record("a model that can't load must not look ready")
                return
            }
            try await store.download(id)
            #expect(await store.status(id) == .ready)

            // A file is missing.
            try FileManager.default.removeItem(at: store.folder(id).appendingPathComponent("Decoder.mlmodelc"))
            let left = files(in: root)
            await #expect(throws: EngineError.notDownloaded) { try await Engine(store: store).load(id) }
            #expect(files(in: root) == left)
            #expect(server.visits == 0)
            try await store.download(id)
            #expect(await store.status(id) == .ready)
        }
    }

    @Test func downloadAfterAFailedLoadChecksEveryFileAgain() async throws {
        try await withFolder { root in
            let checked = Counter()
            let store = ModelStore(root: root) { id, folder, _ in
                // Without its version file, FluidAudio compares every file with the pinned commit.
                let version = folder.appendingPathComponent(".fluidaudio-revision")
                if !FileManager.default.fileExists(atPath: version.path) { _ = await checked.next() }
                try writeModel(id, at: folder)
            }
            try await store.download(.ultra)
            await #expect(throws: (any Error).self) { try await Engine(store: store).load(.ultra) }
            try await store.download(.ultra)
            #expect(await checked.count == 2)
        }
    }

    @Test func speedsCanBeKeptSomewhereElse() async throws {
        try await withFolder { root in
            let speeds = root.appendingPathComponent("elsewhere.json")
            let store = ModelStore(root: root, speeds: speeds, fetch: { _, _, _ in })
            await store.recordSpeed(.ultra, audio: 10, took: 1)
            #expect(files(in: root) == ["elsewhere.json"])
        }
    }

    @Test func wakingWithoutAModelDoesNothing() async throws {
        try await withFolder { root in
            let engine = Engine(store: ModelStore(root: root))
            await engine.wake()
            #expect(await !engine.isReady())
            #expect(files(in: root).isEmpty)
        }
    }

    @Test func shortAudioIsPaddedToOneSecond() {
        #expect(Engine.padded([1, 1, 1]) == [1, 1, 1] + [Float](repeating: 0, count: 15_997))
        #expect(Engine.padded([Float](repeating: 1, count: 16_001)).count == 16_001)
    }
}

private let isLive = ProcessInfo.processInfo.environment["UXIE_LIVE"] == "1"

private func files(in root: URL) -> [String] {
    (FileManager.default.subpaths(atPath: root.path) ?? []).sorted()
}

/// Stands in for Hugging Face and counts who calls.
private final class FakeServer: Sendable {
    private let listener: NWListener
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var visits: Int { count.withLock { $0 } }
    var port: UInt16 { listener.port!.rawValue }

    private init() throws { listener = try NWListener(using: .tcp, on: .any) }

    static func start() async throws -> FakeServer {
        let server = try FakeServer()
        server.listener.newConnectionHandler = { [count = server.count] in
            count.withLock { $0 += 1 }
            $0.cancel()
        }
        let (states, feed) = AsyncStream.makeStream(of: NWListener.State.self)
        server.listener.stateUpdateHandler = { feed.yield($0) }
        server.listener.start(queue: .global())
        for await state in states where state != .setup { break }
        return server
    }

    func stop() { listener.cancel() }
}

private actor Counter {
    private(set) var count = 0
    func next() -> Int {
        count += 1
        return count
    }
}

private func withFolder(_ body: (URL) async throws -> Void) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("uxie-models-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try await body(root)
}

/// The files FluidAudio looks for, with nothing useful in them.
private func writeModel(_ id: ModelID, at folder: URL) throws {
    let encoder = id == .v3 ? ParakeetEncoderPrecision.int8.encoderFileName : "Encoder.mlmodelc"
    let joint = id == .v2 ? "JointDecision.mlmodelc" : "JointDecisionv3.mlmodelc"
    for name in ["Preprocessor.mlmodelc", encoder, "Decoder.mlmodelc", joint] {
        let bundle = folder.appendingPathComponent(name)
        let weights = bundle.appendingPathComponent("weights")
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
        for file in ["coremldata.bin", "model.mil", "weights/weight.bin"] {
            try Data("{}".utf8).write(to: bundle.appendingPathComponent(file))
        }
    }
    try Data("{}".utf8).write(to: folder.appendingPathComponent("parakeet_vocab.json"))
    try Data("\(id.commit)\n".utf8).write(to: folder.appendingPathComponent(".fluidaudio-revision"))
}
