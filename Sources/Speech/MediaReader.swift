import AVFoundation
import Contracts

/// The sound of a video or audio file, as 16 kHz mono, a piece at a time. Only reads the file.
public final class MediaReader {
    /// How long the file says it is.
    public let seconds: Double
    private let source: Source
    private let thread: ReadingThread
    private let limit: Duration

    /// A file that doesn't answer for a minute, on a drive that sleeps or is gone, counts as one that can't be opened.
    public convenience init(url: URL) async throws {
        try await self.init(url: url, limit: .seconds(60))
    }

    init(url: URL, limit: Duration) async throws {
        let thread = ReadingThread()
        (source, seconds) = try await Self.within(limit, on: thread) { try await Source.open(url) }
        self.thread = thread
        self.limit = limit
    }

    /// The next piece, or nil at the end.
    public func next() async throws -> [Float]? {
        try await Self.within(limit, on: thread) { [source] in try await source.next() }
    }

    /// Runs `work` on `thread`, and stops waiting for it after `limit` or when cancelled. Work that is stuck stays
    /// behind on its own thread.
    static func within<T: Sendable>(
        _ limit: Duration, on thread: ReadingThread, _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let (answers, answer) = AsyncThrowingStream.makeStream(of: T.self)
        let job = Task(executorPreference: thread) {
            do {
                answer.yield(try await work())
                answer.finish()
            } catch {
                answer.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(for: limit)
            answer.finish(throwing: MediaError.cannotOpen)
        }
        defer {
            timer.cancel()
            job.cancel()
        }
        var iterator = answers.makeAsyncIterator()
        guard let value = try await iterator.next() else { throw CancellationError() }
        return value
    }
}

/// Opening and reading a file block their thread until macOS has decoded it, and the decoding needs threads of
/// Swift's shared pool. On that pool, enough readers at once would wait forever, so each has a thread of its own.
final class ReadingThread: TaskExecutor {
    private let queue = DispatchQueue(label: "uxietranscribe.media-reader")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }
}

/// Touched only on its reader's thread, one call at a time.
private final class Source: @unchecked Sendable {
    private let reader: AVAssetReader
    private let provider: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>

    private init(asset: AVAsset, tracks: [AVAssetTrack]) throws {
        // Several tracks are mixed into one.
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: tracks,
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
        reader = try AVAssetReader(asset: asset)
        provider = reader.outputProvider(for: output)
        try reader.start()
    }

    deinit { reader.cancelReading() }

    static func open(_ url: URL) async throws -> (Source, seconds: Double) {
        guard FileManager.default.fileExists(atPath: url.path) else { throw MediaError.missing }
        try firstByte(of: url)
        do {
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let (duration, isReadable) = try await asset.load(.duration, .isReadable)
            guard isReadable else { throw MediaError.cannotOpen }
            guard !tracks.isEmpty else { throw MediaError.noSound }
            return (try Source(asset: asset, tracks: tracks), duration.seconds)
        } catch MediaError.noSound {
            throw MediaError.noSound
        } catch {
            throw MediaError.cannotOpen
        }
    }

    /// While macOS opens a file that doesn't answer, every other file read in the app waits behind it. So a drive
    /// that sleeps is woken here first, on this reader's thread alone, and a pipe never gets to macOS.
    private static func firstByte(of url: URL) throws {
        guard (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        else { throw MediaError.cannotOpen }
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            _ = try file.read(upToCount: 1)
        } catch {
            throw MediaError.cannotOpen
        }
    }

    func next() async throws -> [Float]? {
        do {
            guard let buffer = try await provider.next() else { return nil }
            return try buffer.withUnsafeSampleBuffer { sample in
                guard let block = CMSampleBufferGetDataBuffer(sample) else { return [] }
                let bytes = CMBlockBufferGetDataLength(block)
                var samples = [Float](repeating: 0, count: bytes / MemoryLayout<Float>.size)
                let status = samples.withUnsafeMutableBytes {
                    CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
                }
                guard status == kCMBlockBufferNoErr else { throw MediaError.cannotOpen }
                return samples
            }
        } catch {
            throw MediaError.cannotOpen
        }
    }
}
