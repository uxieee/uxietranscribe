import AVFoundation
import CoreVideo
import os

/// Pictures of one size and one make-up, for the film.
enum FilmPicture {
    static func black(width: Int, height: Int, format: OSType) -> CVPixelBuffer? {
        var black: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, width, height, format,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &black)
        guard let black else { return nil }
        CVPixelBufferLockBaseAddress(black, [])
        defer { CVPixelBufferUnlockBaseAddress(black, []) }
        if CVPixelBufferIsPlanar(black) {
            // Video's black: the lowest brightness, and no colour.
            for plane in 0..<CVPixelBufferGetPlaneCount(black) {
                memset(
                    CVPixelBufferGetBaseAddressOfPlane(black, plane), plane == 0 ? 16 : 128,
                    CVPixelBufferGetBytesPerRowOfPlane(black, plane) * CVPixelBufferGetHeightOfPlane(black, plane))
            }
        } else {
            memset(CVPixelBufferGetBaseAddress(black), 0, CVPixelBufferGetDataSize(black))
        }
        return black
    }

    /// The part of a picture at `content`, in the middle on black: macOS puts a window of another shape than the film at
    /// its top left. The picture itself when that part is all of it.
    static func centred(_ picture: CVPixelBuffer, content: CGRect?) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(picture), height = CVPixelBufferGetHeight(picture)
        guard let content else { return picture }
        // In pairs of pixels, as video's colours are.
        func even(_ value: CGFloat, upTo most: Int) -> Int { min(max(Int(value.rounded()), 0), most) & ~1 }
        let left = even(content.minX, upTo: width), top = even(content.minY, upTo: height)
        let wide = even(content.width, upTo: width - left), high = even(content.height, upTo: height - top)
        if left < 2, top < 2, wide >= width - 2, high >= height - 2 { return picture }
        guard let result = black(width: width, height: height, format: CVPixelBufferGetPixelFormatType(picture))
        else { return nil }
        let across = ((width - wide) / 2) & ~1, down = ((height - high) / 2) & ~1
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        CVPixelBufferLockBaseAddress(result, [])
        defer {
            CVPixelBufferUnlockBaseAddress(result, [])
            CVPixelBufferUnlockBaseAddress(picture, .readOnly)
        }
        func copy(from: UnsafeMutableRawPointer, _ fromRow: Int, to: UnsafeMutableRawPointer, _ toRow: Int,
                  bytes: Int, lines: Int) {
            for line in 0..<(high / lines) {
                memcpy(
                    to + (down / lines + line) * toRow + across * bytes,
                    from + (top / lines + line) * fromRow + left * bytes, wide * bytes)
            }
        }
        if CVPixelBufferIsPlanar(picture) {
            for plane in 0..<CVPixelBufferGetPlaneCount(picture) {
                guard let from = CVPixelBufferGetBaseAddressOfPlane(picture, plane),
                    let to = CVPixelBufferGetBaseAddressOfPlane(result, plane)
                else { return nil }
                // Brightness is a byte for each pixel; the two colours are a pair of bytes for each two by two.
                copy(
                    from: from, CVPixelBufferGetBytesPerRowOfPlane(picture, plane),
                    to: to, CVPixelBufferGetBytesPerRowOfPlane(result, plane), bytes: 1, lines: plane == 0 ? 1 : 2)
            }
        } else {
            guard let from = CVPixelBufferGetBaseAddress(picture), let to = CVPixelBufferGetBaseAddress(result)
            else { return nil }
            copy(
                from: from, CVPixelBufferGetBytesPerRow(picture), to: to, CVPixelBufferGetBytesPerRow(result),
                bytes: 4, lines: 1)
        }
        return result
    }
}

/// The film's file: HEVC, in fragments of 3 s, so that one that was never closed still opens. Pictures are put at their
/// own time after `zero`; the first counts from 0. It takes pictures of one stream at a time.
final class FilmWriter: @unchecked Sendable {
    private static let fragment = 3.0
    private let log = Logger(subsystem: "com.xanderroque.uxietranscribe", category: "meeting")
    private let queue = DispatchQueue(label: "uxietranscribe.film", qos: .userInitiated)
    private let url: URL
    private let zero: Double
    private let size: CGSize
    private let format: OSType
    private let isHidden: @Sendable () -> Bool
    private let isReady: @Sendable () -> Bool
    private let onFailure: @Sendable () -> Void
    private let state = OSAllocatedUnfairLock(initialState: (begun: false, picture: false, failed: false))
    // Everything below is used on the queue only.
    private var writer: AVAssetWriter?
    private var receiver: AVAssetWriterInput.PixelBufferReceiver?
    /// What should show now, in the film or not yet, and how far into the film something was last written.
    private var shown: CVPixelBuffer?
    private var shownIsPicture = false
    /// The encoder didn't take it: the next tick writes it.
    private var isOwed = false
    private var reached = 0.0
    /// The number of the stream whose pictures are taken. Nil: of none.
    private var taken: Int?
    private var isWindow = false
    /// The newest picture that may not be written yet: it is once the hold is over and the screen is open.
    private var aside: CVPixelBuffer?
    private var isHeld = false
    private var isClosed = false

    /// Something is in the film, if only black.
    var hasBegun: Bool { state.withLock { $0.begun } }
    /// A picture of what was chosen is in it. A film without one is not kept.
    private var hasPicture: Bool { state.withLock { $0.picture } }
    private var hasFailed: Bool { state.withLock { $0.failed } }

    init(
        url: URL, zero: Double, size: CGSize, format: OSType, isHidden: @escaping @Sendable () -> Bool,
        isReady: @escaping @Sendable () -> Bool, onFailure: @escaping @Sendable () -> Void
    ) {
        self.url = url
        self.zero = zero
        self.size = size
        self.format = format
        self.isHidden = isHidden
        self.isReady = isReady
        self.onFailure = onFailure
    }

    /// Takes the pictures of the stream with this number from now on.
    func follow(_ number: Int, isWindow: Bool) {
        queue.async { [self] in
            taken = number
            self.isWindow = isWindow
        }
    }

    /// Black from the host time `time`, and after it only pictures of `number`: none when it is nil.
    func black(at time: Double, then number: Int?, isWindow: Bool) {
        queue.async { [self] in
            taken = number
            self.isWindow = isWindow
            aside = nil
            guard !isClosed, !hasFailed else { return }
            writeBlack(at: time - zero)
        }
    }

    /// `time` is the host time of the picture, `number` the stream it came from.
    func append(_ picture: CVPixelBuffer, content: CGRect?, at time: Double, of number: Int) {
        nonisolated(unsafe) let picture = picture
        // Asked as the picture arrives: by the time it is written the screen may be open again.
        let hidden = isHidden()
        queue.async { [self] in
            guard !isClosed, !hasFailed, number == taken else { return }
            guard let placed = FilmPicture.centred(picture, content: content) else { return }
            if isHeld || hidden {
                // Nothing to stand still on yet: black, so that the film has begun and shows nothing.
                if shown == nil { writeBlack(at: 0) }
                // A window's picture is of the window also while the screen is locked; a screen's is of the lock.
                if !hidden || isWindow { aside = placed }
                return
            }
            aside = nil
            write(placed, at: time - zero, isPicture: true)
        }
    }

    /// The picture that shows goes on, at the host time `time`.
    func tick(at time: Double) {
        queue.async { [self] in
            guard !isClosed, !hasFailed else { return }
            if writeAside(at: time) { return }
            guard let shown, isOwed || time - zero - reached >= 0.9 else { return }
            write(shown, at: time - zero, isPicture: shownIsPicture)
        }
    }

    func hold(_ on: Bool, at time: Double) {
        queue.async { [self] in
            isHeld = on
            if !isClosed, !hasFailed { _ = writeAside(at: time) }
        }
    }

    func flush() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    /// Ends the film at the host time `time` and closes the file. A film without a picture leaves none.
    func finish(at time: Double) async {
        await withCheckedContinuation { done in
            queue.async { [self] in
                if !isClosed, !hasFailed, let shown, isOwed || time - zero - reached > 0.05 {
                    write(shown, at: time - zero, isPicture: shownIsPicture)
                }
                isClosed = true
                shown = nil
                aside = nil
                if writer?.status == .writing { receiver?.finish() }
                done.resume()
            }
        }
        guard let writer else { return }
        if writer.status == .writing { await writer.finishWriting() }
        if writer.status != .completed { fail("The film couldn't be closed.") }
        if !hasPicture { try? FileManager.default.removeItem(at: url) }
    }

    private func writeAside(at time: Double) -> Bool {
        guard !isHeld, let aside, !isHidden() else { return false }
        self.aside = nil
        write(aside, at: time - zero, isPicture: true)
        return true
    }

    private func writeBlack(at time: Double) {
        guard let black = FilmPicture.black(width: Int(size.width), height: Int(size.height), format: format)
        else { return fail("No black picture could be made.") }
        write(black, at: time, isPicture: false)
    }

    private func write(_ picture: CVPixelBuffer, at time: Double, isPicture: Bool) {
        // Whether or not it can be written this moment: what stood before must never come back in its place.
        shown = picture
        shownIsPicture = isPicture
        isOwed = true
        do {
            if writer == nil { try open(width: CVPixelBufferGetWidth(picture), height: CVPixelBufferGetHeight(picture)) }
            guard let receiver else { return }
            // The first stands at the start, so that the film begins when the sound does.
            let at = hasBegun ? max(time, reached + 1.0 / 30) : 0
            nonisolated(unsafe) let ready = picture
            // Not ready for a moment is waited for; a picture it can't take in that time is left out.
            for _ in 0..<200 {
                if isReady(), try receiver.appendImmediately(
                    CVReadOnlyPixelBuffer(unsafeBuffer: ready), with: CMTime(seconds: at, preferredTimescale: 600))
                {
                    reached = at
                    isOwed = false
                    state.withLock {
                        $0.begun = true
                        if isPicture { $0.picture = true }
                    }
                    return
                }
                usleep(1_000)
            }
        } catch {
            fail(error.localizedDescription)
        }
    }

    private func open(width: Int, height: Int) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: Self.fragment, preferredTimescale: 600)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 2_000_000, AVVideoExpectedSourceFrameRateKey: 15,
                    AVVideoMaxKeyFrameIntervalDurationKey: Self.fragment,
                ],
            ])
        input.expectsMediaDataInRealTime = true
        receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: nil)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
    }

    private func fail(_ why: String) {
        guard state.withLock({ state in defer { state.failed = true }; return !state.failed }) else { return }
        log.error("The film couldn't be written: \(why, privacy: .public)")
        onFailure()
    }
}
