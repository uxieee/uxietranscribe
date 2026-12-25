import Contracts
import FluidAudio
import Foundation
import os

public enum ModelStoreError: LocalizedError, Equatable {
    case inUse, downloading

    public var errorDescription: String? {
        switch self {
        case .inUse: "This model is in use. Choose another one first."
        case .downloading: "This model is still downloading. Cancel it first."
        }
    }
}

/// The speech models on disk, all inside `root`.
public actor ModelStore {
    /// Fetches a model into a folder. Replaced in tests.
    typealias Fetch = @Sendable (ModelID, URL, @escaping ProgressHandler) async throws -> Void

    private struct Download {
        let task: Task<Void, Error>
        var cancelled = false
    }

    private let root: URL
    private let speedFile: URL
    private let fetch: Fetch
    private var downloads: [ModelID: Download] = [:]
    /// Downloading, preparing or failed. Without an entry, the disk decides.
    private var passing: [ModelID: ModelStatus] = [:]
    private var damaged: Set<ModelID> = []
    private var listeners: [UUID: AsyncStream<(ModelID, ModelStatus)>.Continuation] = [:]
    private var speeds: [String: [Double]]

    public init(root: URL) {
        self.init(root: root, fetch: Self.fluidAudio)
    }

    init(root: URL, speeds speedFile: URL? = nil, fetch: @escaping Fetch) {
        Network.prepare()
        self.root = root
        self.speedFile = speedFile ?? root.appendingPathComponent("speeds.json")
        self.fetch = fetch
        let saved = try? Data(contentsOf: self.speedFile)
        speeds = saved.flatMap { try? JSONDecoder().decode([String: [Double]].self, from: $0) } ?? [:]
    }

    static let fluidAudio: Fetch = { id, folder, progress in
        _ = try await AsrModels.download(to: folder, version: id.version, progressHandler: progress)
    }

    // MARK: Status

    public func status(_ id: ModelID) -> ModelStatus {
        passing[id] ?? (isOnDisk(id) ? .ready : .absent)
    }

    /// Every file is there, from the pinned commit.
    func isOnDisk(_ id: ModelID) -> Bool {
        // FluidAudio can take a bundle for complete before its large file has started,
        // so an unfinished download also leaves a marker of our own.
        let unfinished = FileManager.default.fileExists(atPath: marker(id).path)
        let commit = try? String(contentsOf: versionFile(id), encoding: .utf8)
        return !unfinished && commit?.trimmingCharacters(in: .whitespacesAndNewlines) == id.commit
            && AsrModels.modelsExist(at: folder(id), version: id.version)
    }

    /// Called by `Engine`, which is the first to notice when a file is damaged.
    func loaded(_ id: ModelID, _ worked: Bool) {
        guard downloads[id] == nil else { return }
        if worked { damaged.remove(id) } else { damaged.insert(id) }
        show(worked ? nil : .failed("This model didn't load. Download it again."), for: id)
    }

    /// Starts with where every model is now, then every change.
    public func updates() -> AsyncStream<(ModelID, ModelStatus)> {
        let (stream, listener) = AsyncStream.makeStream(of: (ModelID, ModelStatus).self)
        let key = UUID()
        listeners[key] = listener
        listener.onTermination = { [weak self] _ in Task { await self?.forget(key) } }
        for id in ModelID.allCases { listener.yield((id, status(id))) }
        return stream
    }

    private func forget(_ key: UUID) { listeners[key] = nil }

    private func show(_ status: ModelStatus?, for id: ModelID) {
        let before = self.status(id)
        passing[id] = status
        if self.status(id) != before { tellListeners(about: id) }
    }

    private func tellListeners(about id: ModelID) {
        let now = status(id)
        for listener in listeners.values { listener.yield((id, now)) }
    }

    // MARK: Download and delete

    /// Returns once the model is ready to load. Calling it again while it runs joins the same download.
    public func download(_ id: ModelID) async throws {
        while let running = downloads[id] {
            guard running.cancelled else { return try await running.task.value }
            _ = await running.task.result
        }
        guard status(id) != .ready else { return }
        show(.downloading(0), for: id)
        let task = Task { try await run(id) }
        downloads[id] = Download(task: task)
        try await task.value
    }

    public func cancel(_ id: ModelID) {
        guard downloads[id]?.cancelled == false else { return }
        downloads[id]?.cancelled = true
        downloads[id]?.task.cancel()
        show(nil, for: id)
    }

    public func delete(_ id: ModelID, inUse: ModelID) throws {
        guard id != inUse else { throw ModelStoreError.inUse }
        guard downloads[id] == nil else { throw ModelStoreError.downloading }
        for url in [folder(id), marker(id)] where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        passing[id] = nil
        damaged.remove(id)
        tellListeners(about: id)
    }

    private func run(_ id: ModelID) async throws {
        defer { downloads[id] = nil }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data().write(to: marker(id))
            if damaged.contains(id), FileManager.default.fileExists(atPath: versionFile(id).path) {
                // Without it, FluidAudio compares every file with the pinned commit and replaces what differs.
                try FileManager.default.removeItem(at: versionFile(id))
            }
            let (steps, feed) = AsyncStream.makeStream(of: DownloadProgress.self, bufferingPolicy: .bufferingNewest(1))
            async let watching: Void = watch(steps, for: id)
            let result: Result<Void, Error>
            Network.allow()
            defer { Network.disallow() }
            do {
                try await fetch(id, folder(id)) { feed.yield($0) }
                result = .success(())
            } catch {
                result = .failure(error)
            }
            feed.finish()
            await watching
            try result.get()
            try Task.checkCancellation()
            try FileManager.default.removeItem(at: marker(id))
            damaged.remove(id)
            show(nil, for: id)
        } catch {
            if Task.isCancelled {
                show(nil, for: id)
                throw CancellationError()
            }
            show(.failed("Download failed. Try again."), for: id)
            throw error
        }
    }

    private func watch(_ steps: AsyncStream<DownloadProgress>, for id: ModelID) async {
        for await step in steps where downloads[id]?.cancelled != true {
            switch step.phase {
            case .downloading(_, let files) where files > 0:
                // FluidAudio gives downloading the first half of its scale, compiling the second.
                show(.downloading(min(1, (step.fractionCompleted * 200).rounded() / 100)), for: id)
            case .compiling:
                show(.preparing, for: id)
            default:
                break
            }
        }
    }

    // MARK: Speed

    /// Durations only, never text.
    public func recordSpeed(_ id: ModelID, audio: Double, took: Double) {
        guard audio > 0, took > 0 else { return }
        speeds[id.rawValue] = ((speeds[id.rawValue] ?? []) + [audio / took]).suffix(20)
        try? JSONEncoder().encode(speeds).write(to: speedFile, options: .atomic)
    }

    /// Times real time, the median of the last 20.
    public func speed(_ id: ModelID) -> Double? {
        guard let sorted = speeds[id.rawValue]?.sorted(), !sorted.isEmpty else { return nil }
        return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
    }

    // MARK: Places

    /// FluidAudio looks for this exact folder name beside the path it is given.
    static func folderName(_ id: ModelID) -> String {
        AsrModels.defaultCacheDirectory(for: id.version).lastPathComponent
    }

    nonisolated func folder(_ id: ModelID) -> URL {
        root.appendingPathComponent(Self.folderName(id), isDirectory: true)
    }

    private func versionFile(_ id: ModelID) -> URL {
        folder(id).appendingPathComponent(".fluidaudio-revision")
    }

    private func marker(_ id: ModelID) -> URL {
        root.appendingPathComponent("\(id.rawValue).unfinished")
    }
}

/// FluidAudio may only use the network while a download the user asked for is running, and only for pinned files.
/// Offline, a load that fails also leaves the files alone, where FluidAudio would delete and re-download them.
enum Network {
    private static let downloads = OSAllocatedUnfairLock(initialState: 0)
    private static let prepared: Void = {
        ModelHub.offlineMode = true
        for id in ModelID.allCases { ModelRegistry.revisionOverrides[id.repository] = id.commit }
    }()

    static func prepare() { _ = prepared }
    static func allow() { change(by: 1) }
    static func disallow() { change(by: -1) }

    private static func change(by step: Int) {
        downloads.withLock {
            $0 += step
            ModelHub.offlineMode = $0 == 0
        }
    }
}
