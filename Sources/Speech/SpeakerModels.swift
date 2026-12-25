import Contracts
import FluidAudio
import Foundation

/// The speaker model on disk: five items of one pinned commit, in their own folder inside the app's Models folder.
public actor SpeakerModels {
    /// Puts one item of the repository into the folder. Replaced in tests.
    typealias Fetch = @Sendable (_ item: String, _ folder: URL) async throws -> Void

    /// The exact Hugging Face commit of the model that was checked.
    static let commit = "df2625ac79a7ac6b65ad868fee6d80f320da4232"
    static let repository = Repo.diarizer.remotePath
    static let parameters = ModelNames.OfflineDiarizer.pldaParameters
    static let items = [
        ModelNames.OfflineDiarizer.segmentationPath, ModelNames.OfflineDiarizer.fbankPath,
        ModelNames.OfflineDiarizer.embeddingPath, ModelNames.OfflineDiarizer.pldaRhoPath, parameters,
    ]

    public nonisolated let folder: URL
    private let fetch: Fetch
    private var running: Task<Void, Error>?
    /// Downloading or failed. Without one, the disk decides.
    private var passing: ModelStatus?
    private var listeners: [UUID: AsyncStream<ModelStatus>.Continuation] = [:]

    public init(root: URL) {
        self.init(root: root, fetch: Self.huggingFace)
    }

    init(root: URL, fetch: @escaping Fetch) {
        Network.prepare()
        folder = root.appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
        self.fetch = fetch
    }

    /// The library's whole-repository download also takes other small files at the top of it, so each of the five
    /// is asked for by name.
    static let huggingFace: Fetch = { item, folder in
        if item.hasSuffix(".mlmodelc") {
            try await ModelHub.download(.diarizer, subdirectory: item, to: folder)
        } else {
            let url = try ModelRegistry.resolveModel(repository, item, revision: commit)
            let data = try await ModelHub.fetchFile(from: url, description: item)
            try data.write(to: folder.appendingPathComponent(item), options: .atomic)
        }
    }

    public func status() -> ModelStatus {
        passing ?? (isOnDisk ? .ready : .absent)
    }

    /// The version file is written last, so a download that stopped early has none.
    private var isOnDisk: Bool {
        let version = try? String(contentsOf: versionFile, encoding: .utf8)
        return version == Self.commit
            && Self.items.allSatisfy { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }
    }

    private var versionFile: URL { folder.appendingPathComponent(".fluidaudio-revision") }

    /// Starts with where the model is now, then every change.
    public func updates() -> AsyncStream<ModelStatus> {
        let (stream, listener) = AsyncStream.makeStream(of: ModelStatus.self)
        let key = UUID()
        listeners[key] = listener
        listener.onTermination = { [weak self] _ in Task { await self?.forget(key) } }
        listener.yield(status())
        return stream
    }

    private func forget(_ key: UUID) { listeners[key] = nil }

    private func show(_ status: ModelStatus?) {
        passing = status
        let now = self.status()
        for listener in listeners.values { listener.yield(now) }
    }

    /// Returns once the model is there. Calling it again while it runs joins the same download.
    public func download() async throws {
        if let running { return try await running.value }
        guard status() != .ready else { return }
        show(.downloading(0))
        let task = Task { try await run() }
        running = task
        try await task.value
    }

    public func cancel() {
        running?.cancel()
    }

    public func delete() throws {
        guard running == nil else { throw ModelStoreError.downloading }
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
        show(nil)
    }

    private func run() async throws {
        defer { running = nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: versionFile.path) {
                try FileManager.default.removeItem(at: versionFile)
            }
            Network.allow()
            defer { Network.disallow() }
            for (done, item) in Self.items.enumerated() {
                try Task.checkCancellation()
                try await fetch(item, folder)
                show(.downloading(Double(done + 1) / Double(Self.items.count)))
            }
            try Task.checkCancellation()
            try Data(Self.commit.utf8).write(to: versionFile, options: .atomic)
            show(nil)
        } catch {
            if Task.isCancelled {
                show(nil)
                throw CancellationError()
            }
            show(.failed("Download failed. Try again."))
            throw error
        }
    }
}
