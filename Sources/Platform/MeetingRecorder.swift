import AVFoundation
import Contracts
import os

/// A device a meeting is being recorded from. Nothing arrives after `close` returns.
protocol SideInput: AnyObject, Sendable {
    func close()
    /// Samples that arrived and found no room. Anything else missing was never delivered by macOS.
    var lost: Int { get }
    /// Set by the recorder: the device has to be opened again.
    var changed: (@MainActor () -> Void)? { get set }
}

/// Buffers with the host time of their first sample, in seconds.
typealias SideSound = @Sendable (AVAudioPCMBuffer, _ time: Double) -> Void

/// Records the microphone and the Mac's sound into `me.mov` and `them.mov`, and writes nothing anywhere else.
///
/// The microphone has its own reader, apart from dictation's, and follows the same rule as dictation when it is
/// unplugged or comes back. The Mac's sound is tapped again when another output is chosen, or when it goes silent
/// while another app is playing.
@MainActor public final class MeetingRecorder: MeetingRecording {
    /// What it needs from the Mac. Tests make these up.
    @MainActor struct Devices {
        /// The microphone to use for this choice.
        let microphone: @MainActor (String?) -> Microphone?
        let openMicrophone: @MainActor (Microphone, @escaping SideSound) throws -> any SideInput
        /// The one to use when this one delivers nothing.
        let another: @MainActor (String) -> Microphone?
        /// Takes as long as macOS's question is open.
        let openSystem: @MainActor (@escaping SideSound) async throws -> any SideInput
        /// Calls the first when a device is connected or removed, the second when the Mac's output changes.
        let watch: @MainActor (@escaping @MainActor () -> Void, @escaping @MainActor () -> Void) -> Void
        let othersPlaying: @MainActor () -> Bool
        let now: @MainActor () -> Double
    }

    public var onLevels: ((_ me: Float, _ them: Float) -> Void)?
    public var onSideLost: ((Side) -> Void)?
    public var onSideBack: ((Side) -> Void)?
    public var onWriteFailed: ((Side) -> Void)?
    public private(set) var notWritten: Set<Side> = []
    public private(set) var gaps: [Side: Int] = [:]
    /// Samples of the last recording that the app itself lost.
    public private(set) var lost = 0

    /// This long without sound while another app plays, and the tap is made again.
    private static let quietTooLong = 5.0
    /// A microphone that delivers no buffer for this long is given up. Longer than dictation waits, as a busy Mac can
    /// hand buffers over late.
    private static let noBuffers = 3.0
    /// A tap that stays silent this often is left alone, as it is when macOS blocks it.
    private static let mostRebuilds = 3

    private let devices: Devices
    private let ticksByItself: Bool
    private let log = Logger(subsystem: "com.xanderroque.uxietranscribe", category: "meeting")
    private let me = Track(), them = Track()
    /// Goes up with each recording, so a tap that opens late can't join a later one.
    private var recording = 0
    private var folder: URL?
    /// The host time, in seconds, that is the start of the running recording's tracks.
    public private(set) var startedAt = 0.0
    private var chosen: String?
    private var current: Microphone?
    private var openedAt = 0.0
    /// Microphones that opened and delivered nothing, until they are unplugged.
    private var silent: Set<String> = []
    private var microphone: (any SideInput)?
    private var tap: (any SideInput)?
    /// The recording a tap is being opened for. An older one may still be waiting for macOS's answer.
    private var openingTapFor: Int?
    private var lastStop: Task<Double, Never>?
    private var quietSince = 0.0
    private var lookedAt = 0.0
    private var rebuilds = 0
    private var ticking: Task<Void, Never>?

    /// `microphoneName` is the chosen one's, which finds it again after another USB port.
    public convenience init(microphoneName: @escaping @MainActor () -> String? = { nil }) {
        self.init(devices: .real(microphoneName: microphoneName), ticksByItself: true)
    }

    init(devices: Devices, ticksByItself: Bool) {
        self.devices = devices
        self.ticksByItself = ticksByItself
        devices.watch(
            { [weak self] in self?.devicesChanged() },
            { [weak self] in self?.outputChanged() })
    }

    public func start(in folder: URL, microphoneUID: String?) async -> Set<Side> {
        guard self.folder == nil else { return [] }
        recording += 1
        let this = recording
        self.folder = folder
        chosen = microphoneUID
        startedAt = devices.now()
        gaps = [:]
        notWritten = []
        lastStop = nil
        lost = 0
        silent = []
        rebuilds = 0
        // The microphone first: opening the Mac's sound can wait for an answer.
        if let wanted = devices.microphone(chosen) { openMicrophone(wanted) }
        let hadMicrophone = microphone != nil
        if ticksByItself {
            ticking = Task { [weak self] in
                while !Task.isCancelled {
                    self?.tick()
                    try? await Task.sleep(for: .milliseconds(33))
                }
            }
        }
        await openTap()
        // Stopped while waiting: only the microphone was ever recorded.
        guard this == recording, self.folder != nil else { return hadMicrophone ? [.me] : [] }
        var sides: Set<Side> = []
        if microphone != nil { sides.insert(.me) }
        if tap != nil { sides.insert(.them) }
        // Nothing to record: nothing is left running.
        if sides.isEmpty { _ = await stop() }
        return sides
    }

    public func leaveOutMicrophone(_ on: Bool) { me.leaveOut(on) }

    /// Asked again, as for a recording that was stopped while it was still starting, it gives the same length.
    public func stop() async -> Double {
        guard folder != nil else { return await lastStop?.value ?? 0 }
        folder = nil
        recording += 1
        ticking?.cancel()
        closeMicrophone()
        closeTap()
        let closing = Task {
            let (mine, theirs) = (await me.finish(), await them.finish())
            gaps = [.me: mine.gaps, .them: theirs.gaps]
            if mine.failed { notWritten.insert(.me) }
            if theirs.failed { notWritten.insert(.them) }
            return max(mine.seconds, theirs.seconds)
        }
        lastStop = closing
        return await closing.value
    }

    /// For tests: that side's disk is full.
    func breakDisk(_ side: Side) { (side == .me ? me : them).breakDisk() }

    private func couldNotWrite(_ side: Side) {
        guard notWritten.insert(side).inserted else { return }
        onWriteFailed?(side)
    }

    /// Makes a side's file. False, and said so, when it can't be.
    private func makeFile(_ side: Side, of track: Track, in folder: URL) -> Bool {
        let this = recording
        do {
            try track.begin(at: folder.appending(path: "\(side.rawValue).mov"), startedAt: startedAt) { [weak self] in
                Task { @MainActor in
                    guard let self, self.recording == this else { return }
                    self.couldNotWrite(side)
                }
            }
            return true
        } catch {
            log.error("A track's file couldn't be made: \(error.localizedDescription, privacy: .public)")
            couldNotWrite(side)
            return false
        }
    }

    /// 30 times a second while recording.
    func tick() {
        guard folder != nil else { return }
        onLevels?(me.level(), them.level())
        let now = devices.now()
        if let current, now - max(openedAt, me.arrivedAt) >= Self.noBuffers { giveUp(current) }
        // Once a second is often enough to ask who is playing.
        guard now - lookedAt >= 0.99 else { return }
        lookedAt = now
        if them.heardSince(quietSince) {
            rebuilds = 0
            quietSince = now
        } else if !devices.othersPlaying() {
            quietSince = now
        } else if now - quietSince >= Self.quietTooLong - 0.01, tap != nil, rebuilds < Self.mostRebuilds {
            rebuilds += 1
            log.notice("The Mac's sound went silent while something played; tapping it again.")
            rebuildTap()
        }
    }

    // MARK: Devices

    private func devicesChanged() {
        guard folder != nil else { return }
        rebuilds = 0
        silent = silent.filter { devices.microphone($0)?.uid == $0 }
        let wanted = devices.microphone(chosen)
        guard wanted?.uid != current?.uid, !silent.contains(wanted?.uid ?? "") else { return }
        let had = current != nil
        closeMicrophone()
        if let wanted { openMicrophone(wanted) }
        if had, current == nil { onSideLost?(.me) }
        if !had, current != nil { onSideBack?(.me) }
    }

    private func outputChanged() {
        guard folder != nil else { return }
        rebuilds = 0
        rebuildTap()
    }

    private func openMicrophone(_ wanted: Microphone) {
        guard let folder, makeFile(.me, of: me, in: folder) else { return }
        do {
            let input = try devices.openMicrophone(wanted, me.sound)
            input.changed = { [weak self] in self?.reopenMicrophone() }
            microphone = input
            current = wanted
            openedAt = devices.now()
        } catch {
            log.error("The microphone wouldn't open: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func closeTap() {
        tap?.close()
        lost += tap?.lost ?? 0
        tap = nil
    }

    /// Opened, but nothing comes: the rule dictation has, another microphone and never that one again.
    private func giveUp(_ one: Microphone) {
        log.error("The microphone delivered nothing; taking another.")
        silent.insert(one.uid)
        closeMicrophone()
        if let next = devices.another(one.uid), !silent.contains(next.uid) { openMicrophone(next) }
        if current == nil { onSideLost?(.me) }
    }

    private func closeMicrophone() {
        microphone?.close()
        lost += microphone?.lost ?? 0
        microphone = nil
        current = nil
    }

    private func reopenMicrophone() {
        guard folder != nil, let wanted = current else { return }
        closeMicrophone()
        openMicrophone(wanted)
        if current == nil { onSideLost?(.me) }
    }

    private func rebuildTap() {
        guard openingTapFor != recording else { return }
        let had = tap != nil
        closeTap()
        Task {
            await openTap()
            guard folder != nil else { return }
            if had, tap == nil { onSideLost?(.them) }
            if !had, tap != nil { onSideBack?(.them) }
        }
    }

    private func openTap() async {
        let this = recording
        guard let folder, openingTapFor != this else { return }
        openingTapFor = this
        defer { if openingTapFor == this { openingTapFor = nil } }
        let sound = them.sound
        do {
            let input = try await devices.openSystem(sound)
            guard this == recording else { return input.close() }
            guard makeFile(.them, of: them, in: folder) else { return input.close() }
            tap = input
            quietSince = devices.now()
        } catch {
            log.error("The Mac's sound couldn't be tapped: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// One side: its file, how loud it is just now, and when it last made a sound.
    private final class Track: Sendable {
        private struct State {
            var writer: TrackWriter?
            var isLeftOut = false
            var squares: Float = 0
            var count = 0
            var heardAt = -Double.infinity
            var arrivedAt = -Double.infinity
        }
        private let state = OSAllocatedUnfairLock(uncheckedState: State())

        /// Makes the file, the first time only: a device opened again goes on in the same one.
        func begin(at url: URL, startedAt: Double, onFailure: @escaping @Sendable () -> Void) throws {
            try state.withLockUnchecked { s in
                guard s.writer == nil else { return }
                let writer = try TrackWriter(url: url, startedAt: startedAt, onFailure: onFailure)
                writer.leaveOut(s.isLeftOut)
                s.writer = writer
            }
        }

        var sound: SideSound {
            { [self] buffer, time in
                var squares: Float = 0
                if let samples = buffer.floatChannelData?[0] {
                    for i in 0..<Int(buffer.frameLength) { squares += samples[i] * samples[i] }
                }
                let frames = Int(buffer.frameLength), heard = squares > 0
                let writer = state.withLockUnchecked { s in
                    s.squares += squares
                    s.count += frames
                    if heard { s.heardAt = max(s.heardAt, time) }
                    s.arrivedAt = max(s.arrivedAt, time)
                    return s.writer
                }
                writer?.append(buffer, at: time)
            }
        }

        func breakDisk() { state.withLockUnchecked { $0.writer?.breakDisk() } }

        func leaveOut(_ on: Bool) {
            state.withLockUnchecked { s in
                s.isLeftOut = on
                s.writer?.leaveOut(on)
            }
        }

        /// The time of the last buffer, quiet or not.
        var arrivedAt: Double { state.withLockUnchecked { $0.arrivedAt } }

        func heardSince(_ time: Double) -> Bool { state.withLockUnchecked { $0.heardAt >= time } }

        /// In dBFS, root mean square, of what arrived since last asked.
        func level() -> Float {
            state.withLockUnchecked { s in
                defer { (s.squares, s.count) = (0, 0) }
                return s.squares > 0 ? 10 * log10(s.squares / Float(s.count)) : -160
            }
        }

        /// Closes the file, ready for the next recording. Whether it is left out stays: a dictation may be running.
        func finish() async -> (seconds: Double, gaps: Int, failed: Bool) {
            let writer = state.withLockUnchecked { s in
                defer { s = State(isLeftOut: s.isLeftOut) }
                return s.writer
            }
            guard let writer else { return (0, 0, false) }
            let seconds = await writer.finish()
            return (seconds, writer.gaps, writer.hasFailed)
        }
    }
}

extension MeetingRecorder.Devices {
    static func real(microphoneName: @escaping @MainActor () -> String?) -> Self {
        Self(
            microphone: { uid in MainActor.assumeIsolated { Microphones.resolve(uid, name: microphoneName()) } },
            openMicrophone: { try MicrophoneInput($0.uid, sound: $1) },
            another: { Microphones.another(than: $0) },
            openSystem: { sound in try await SystemSound.tap(sound) },
            watch: { devices, output in
                Microphones.watch(devices)
                SystemSound.watchOutput(output)
            },
            othersPlaying: { SystemSound.othersArePlaying() },
            now: { AVAudioTime.seconds(forHostTime: mach_absolute_time()) })
    }
}

private final class MicrophoneInput: SideInput, @unchecked Sendable {
    private let stream: MicrophoneStream
    var changed: (@MainActor () -> Void)?

    init(_ uid: String, sound: @escaping SideSound) throws {
        stream = try MicrophoneStream(uid: uid) { sound($0, AVAudioTime.seconds(forHostTime: $1)) }
        stream.watch { [weak self] in self?.changed?() }
    }

    var lost: Int { stream.lost }

    func close() { stream.stop() }
}
