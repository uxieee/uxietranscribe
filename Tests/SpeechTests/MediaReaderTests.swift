import AVFoundation
import Contracts
import Foundation
import Testing

@testable import Speech

@Suite(.serialized, .timeLimit(.minutes(2)))
struct MediaReaderTests {
    @Test(arguments: ["wav", "m4a", "mp4", "mov"])
    func readsMp4MovM4aAndWav(_ kind: String) async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("tone.\(kind)")
            try await MediaFile.write(TestSound.tone(seconds: 3, level: -20), to: url)
            let reader = try await MediaReader(url: url)
            #expect(abs(reader.seconds - 3) < 0.2, "\(reader.seconds)")
            let sound = try await reader.all()
            #expect(abs(Double(sound.count) / 16_000 - 3) < 0.2, "\(sound.count)")
            #expect(abs(SpeechGate.level(sound[16_000..<32_000]) - -20) < 1)
        }
    }

    @Test func readsMp3() async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("fox.mp3")
            try #require(Data(base64Encoded: foxMP3, options: .ignoreUnknownCharacters)).write(to: url)
            let sound = try await MediaReader(url: url).all()
            #expect(sound.count > 8_000 && SpeechGate.hasClearSound(sound))
        }
    }

    /// More readers than the Mac has cores, all reading at once.
    @Test func manyFilesAtOnceAllFinish() async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("tone.wav")
            try await MediaFile.write(TestSound.tone(seconds: 60, level: -20), to: url)
            let counts = try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 1...32 { group.addTask { try await MediaReader(url: url).all().count } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(counts == Array(repeating: 60 * 16_000, count: 32))
        }
    }

    /// Like a drive that sleeps or is gone: the read blocks its thread and never comes back in time.
    @Test func aReadThatNeverAnswersIsGivenUp() async throws {
        let stuck = DispatchSemaphore(value: 0)
        defer { stuck.signal() }
        let start = ContinuousClock.now
        await #expect(throws: MediaError.cannotOpen) {
            try await MediaReader.within(.milliseconds(200), on: ReadingThread()) { wait(for: stuck) }
        }
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func cancellingEndsAReadThatNeverAnswers() async throws {
        let stuck = DispatchSemaphore(value: 0)
        defer { stuck.signal() }
        let reading = Task {
            try await MediaReader.within(.seconds(60), on: ReadingThread()) { wait(for: stuck) }
        }
        try await Task.sleep(for: .milliseconds(50))
        let start = ContinuousClock.now
        reading.cancel()
        await #expect(throws: CancellationError.self) { try await reading.value }
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    /// A pipe that nobody writes to is a file that never answers. macOS would hold up every other file behind it.
    @Test func aFileThatNeverAnswersHoldsNothingUp() async throws {
        try await withMediaFolder { folder in
            let stuck = folder.appendingPathComponent("stuck.wav")
            #expect(mkfifo(stuck.path, 0o600) == 0)
            let good = folder.appendingPathComponent("good.wav")
            try await MediaFile.write(TestSound.tone(seconds: 3, level: -20), to: good)
            let start = ContinuousClock.now
            await #expect(throws: MediaError.cannotOpen) { _ = try await MediaReader(url: stuck, limit: .seconds(5)) }
            #expect(try await MediaReader(url: good, limit: .seconds(5)).all().count == 48_000)
            #expect(ContinuousClock.now - start < .seconds(4))
        }
    }

    @Test func aSilentVideoHasNoSound() async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("picture.mp4")
            try await MediaFile.writePictureOnly(to: url)
            await #expect(throws: MediaError.noSound) { _ = try await MediaReader(url: url) }
        }
    }

    @Test func aBrokenFileCannotBeOpened() async throws {
        try await withMediaFolder { folder in
            let url = folder.appendingPathComponent("broken.mp4")
            try Data((0..<4_000).map { UInt8(truncatingIfNeeded: $0 * 31) }).write(to: url)
            await #expect(throws: MediaError.cannotOpen) { _ = try await MediaReader(url: url) }
        }
    }

    @Test func aMissingFileIsMissing() async throws {
        let url = URL(filePath: "/nowhere/\(UUID().uuidString).mp4")
        await #expect(throws: MediaError.missing) { _ = try await MediaReader(url: url) }
    }
}

private func wait(for semaphore: DispatchSemaphore) {
    semaphore.wait()
}

extension MediaReader {
    func all() async throws -> [Float] {
        var all: [Float] = []
        while let piece = try await next() { all += piece }
        return all
    }
}

nonisolated(nonsending) func withMediaFolder(_ body: (URL) async throws -> Void) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("uxie-media-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    try await body(folder)
}

/// Media files made from generated sound.
enum MediaFile {
    static func write(_ sound: [Float], to url: URL) async throws {
        switch url.pathExtension {
        case "wav":
            try writeAudio(sound, to: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16])
        case "m4a":
            try writeAudio(sound, to: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC])
        default:
            let source = url.deletingPathExtension().appendingPathExtension("source.m4a")
            try writeAudio(sound, to: source, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC])
            let export = try #require(
                AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough))
            try await export.export(to: url, as: url.pathExtension == "mov" ? .mov : .mp4)
        }
    }

    private static func writeAudio(_ sound: [Float], to url: URL, settings: [String: Any]) throws {
        let all = settings.merging([AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1]) { $1 }
        let file = try AVAudioFile(forWriting: url, settings: all)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(sound.count)))
        buffer.frameLength = buffer.frameCapacity
        sound.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: $0.count) }
        try file.write(from: buffer)
    }

    static func writePictureOnly(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        var picture: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32ARGB, nil, &picture)
        try await receiver.append(CVReadOnlyPixelBuffer(unsafeBuffer: try #require(picture)), with: .zero)
        receiver.finish()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }
}
