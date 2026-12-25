import AVFoundation
import Observation

/// Plays a meeting's two tracks as one, so they can't drift apart.
@MainActor @Observable final class MeetingPlayer {
    private(set) var time = 0.0
    private(set) var isPlaying = false
    private(set) var length = 0.0
    /// False until the files are open, and when there is no sound in them.
    private(set) var hasSound = false
    /// True once a picture from the film is open.
    private(set) var hasPicture = false
    @ObservationIgnored let player = AVPlayer()
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var ending: (any NSObjectProtocol)?
    @ObservationIgnored private var loading = UUID()

    /// Opens `me.mov` and `them.mov` from the meeting's folder, and with `video` the picture in `screen.mov`;
    /// a missing one is left out.
    /// `seconds` is what the meeting says, used until the files say their own.
    func load(_ folder: URL, seconds: Double, video: Bool = false) async {
        stop()
        length = seconds
        let mine = UUID()
        loading = mine
        let together = AVMutableComposition()
        for name in ["me.mov", "them.mov"] {
            let asset = AVURLAsset(url: folder.appending(path: name))
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                let range = try? await track.load(.timeRange),
                let into = together.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            try? into.insertTimeRange(range, of: track, at: .zero)
        }
        let filmed = video ? await addPicture(folder.appending(path: "screen.mov"), to: together) : false
        // Another meeting may have been opened meanwhile.
        guard loading == mine else { return }
        let item = AVPlayerItem(asset: together)
        player.replaceCurrentItem(with: item)
        // The sound may be shorter than the meeting says, for example after a crash. Its own length counts.
        let sound = together.duration.seconds
        hasSound = sound.isFinite && sound > 0
        if hasSound { length = sound }
        hasPicture = filmed
        seek(to: time)
        if let ending { NotificationCenter.default.removeObserver(ending) }
        ending = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.ended() }
        }
        if observer == nil {
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) {
                [weak self] now in
                MainActor.assumeIsolated { self?.played(to: now.seconds) }
            }
        }
    }

    /// The sound says how long the meeting is, so a picture that runs on is cut there.
    private func addPicture(_ file: URL, to together: AVMutableComposition) async -> Bool {
        let sound = together.duration
        let asset = AVURLAsset(url: file)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            var range = try? await track.load(.timeRange),
            let into = together.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return false }
        if sound > .zero { range.duration = min(range.duration, sound) }
        do {
            try into.insertTimeRange(range, of: track, at: .zero)
        } catch {
            together.removeTrack(into)
            return false
        }
        return true
    }

    /// The length is known before the files are open.
    func prepare(seconds: Double) { length = seconds }

    func seek(to seconds: Double) {
        time = min(max(0, seconds), length)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func toggle() {
        if isPlaying { return pause() }
        guard hasSound else { return }
        if time >= length - 0.05 { seek(to: 0) }
        player.play()
        isPlaying = true
    }

    func pause() {
        player.pause()
        isPlaying = false
    }

    /// Back to the start, for another meeting.
    func stop() {
        pause()
        time = 0
        length = 0
        hasSound = false
        hasPicture = false
    }

    private func played(to seconds: Double) {
        guard isPlaying, seconds.isFinite else { return }
        time = min(seconds, length)
        if time >= length - 0.05 { ended() }
    }

    private func ended() {
        pause()
        time = length
    }
}
