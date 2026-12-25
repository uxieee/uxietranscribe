import Contracts
import Foundation
import Testing
import os

@testable import Speech

/// The download without the network: each item asked for becomes a small file.
private final class FakeHub: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (asked: [String](), fails: false, takes: Duration.zero))

    var asked: [String] { state.withLock { $0.asked } }
    func fail(_ on: Bool) { state.withLock { $0.fails = on } }
    func take(_ time: Duration) { state.withLock { $0.takes = time } }

    var fetch: SpeakerModels.Fetch {
        { item, folder in
            let (fails, takes) = self.state.withLock {
                $0.asked.append(item)
                return ($0.fails, $0.takes)
            }
            try await Task.sleep(for: takes)
            if fails { throw URLError(.notConnectedToInternet) }
            let url = folder.appendingPathComponent(item)
            if item.hasSuffix(".mlmodelc") {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                try Data([1]).write(to: url.appendingPathComponent("coremldata.bin"))
            } else {
                try Data([1]).write(to: url)
            }
        }
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct SpeakerModelsTests {
    private func withModels(_ body: (SpeakerModels, FakeHub, URL) async throws -> Void) async throws {
        try await withMediaFolder { root in
            let hub = FakeHub()
            try await body(SpeakerModels(root: root, fetch: hub.fetch), hub, root)
        }
    }

    @Test func onlyTheFiveItemsAreFetched() async throws {
        try await withModels { models, hub, root in
            #expect(await models.status() == .absent)
            try await models.download()
            #expect(hub.asked.sorted() == [
                "Embedding.mlmodelc", "FBank.mlmodelc", "PldaRho.mlmodelc", "Segmentation.mlmodelc",
                "plda-parameters.json",
            ])
            #expect(await models.status() == .ready)
            #expect(models.folder.lastPathComponent == "speaker-diarization")
            #expect(models.folder.deletingLastPathComponent().path == root.path)
            try await models.download()
            #expect(hub.asked.count == 5, "a second download of a ready model fetches nothing")
        }
    }

    @Test func thePinnedRevisionIsTheApprovedOne() {
        #expect(SpeakerModels.commit == "df2625ac79a7ac6b65ad868fee6d80f320da4232")
    }

    @Test func aFailedDownloadIsNotReady() async throws {
        try await withModels { models, hub, _ in
            hub.fail(true)
            await #expect(throws: URLError.self) { try await models.download() }
            #expect(await models.status() == .failed("Download failed. Try again."))
            hub.fail(false)
            try await models.download()
            #expect(await models.status() == .ready)
        }
    }

    @Test func aCancelledDownloadIsAbsent() async throws {
        try await withModels { models, hub, _ in
            hub.take(.seconds(20))
            let work = Task { try await models.download() }
            while hub.asked.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
            await models.cancel()
            await #expect(throws: CancellationError.self) { try await work.value }
            #expect(await models.status() == .absent)
        }
    }

    /// A file that went missing, or a download from another revision, must not be loaded.
    @Test func aMissingItemOrAnotherRevisionIsNotReady() async throws {
        try await withModels { models, _, _ in
            try await models.download()
            try FileManager.default.removeItem(at: models.folder.appendingPathComponent("FBank.mlmodelc"))
            #expect(await models.status() == .absent)
            try await models.download()
            try Data("main".utf8).write(to: models.folder.appendingPathComponent(".fluidaudio-revision"))
            #expect(await models.status() == .absent)
        }
    }

    @Test func deleteRemovesOnlyItsOwnFolder() async throws {
        try await withModels { models, _, root in
            let other = root.appendingPathComponent("parakeet-ultra")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try await models.download()
            try await models.delete()
            #expect(await models.status() == .absent)
            #expect(!FileManager.default.fileExists(atPath: models.folder.path))
            #expect(FileManager.default.fileExists(atPath: other.path))
        }
    }

    @Test func listenersHearEveryChange() async throws {
        try await withModels { models, _, _ in
            let updates = await models.updates()
            var iterator = updates.makeAsyncIterator()
            #expect(await iterator.next() == .absent)
            try await models.download()
            var last = await iterator.next()
            while last != .ready, last != nil { last = await iterator.next() }
            #expect(last == .ready)
        }
    }
}
