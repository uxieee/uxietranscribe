import Contracts
import Foundation
import UniformTypeIdentifiers

/// The copies of added videos and recordings that are kept with their texts: in a folder of their own beside Meetings,
/// one folder per file, the video in it under its own name. Beside it the app notes what it wrote there, and only that,
/// while it is still as written, is ever played or removed; a copy that is asked for and not yet made has its own mark,
/// which outlives a quit. The person's own file is only ever read.
@MainActor public final class KeptVideos {
    /// A copy leaves this much free: what ends a meeting's recording, and a margin for one to be recorded.
    static let leaves = MeetingController.leastFree + 1_000_000_000

    private let folder: URL
    private let library: Library
    /// Every file's id in the database, also of rows that can't be read. Throws when the database can't be.
    private let ids: () throws -> Set<UUID>
    private let isOn: () -> Bool
    private let setOn: (Bool) -> Void
    private let freeSpace: () -> Int64
    private let copy: VideoCopy
    private let asksSpaceEvery: Duration
    private let pause: () async -> Void
    /// The free space as last asked for while a copy was made.
    private var space: (at: ContinuousClock.Instant, free: Int64)?

    /// The files waiting for their copy, one at a time.
    private var line: [UUID] = []
    private var running: (id: UUID, work: Task<Void, any Error>)?
    private var worker: Task<Void, Never>?

    public init(
        folder: URL, library: Library, ids: @escaping () throws -> Set<UUID>, isOn: @escaping () -> Bool,
        setOn: @escaping (Bool) -> Void, freeSpace: @escaping () -> Int64, copy: VideoCopy = VideoCopy(),
        asksSpaceEvery: Duration = .seconds(1),
        pause: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(1)) }
    ) {
        self.folder = folder
        self.library = library
        self.ids = ids
        self.isOn = isOn
        self.setOn = setOn
        self.freeSpace = freeSpace
        self.copy = copy
        self.asksSpaceEvery = asksSpaceEvery
        self.pause = pause
    }

    /// Call once at launch, after the list of files is there.
    public func start() {
        let known = try? ids()
        var leftOver: [LeftOverVideo] = []
        for id in folders() {
            if listed(id) != nil {
                if let video = video(of: id) {
                    try? FileManager.default.removeItem(at: mark(id))
                    // Without a look at the added file: that waits until its page is shown.
                    show(id, .kept, bytes: size(video), copy: video, looks: false)
                } else if let theirs = changed(of: id) {
                    try? FileManager.default.removeItem(at: mark(id))
                    show(id, .copyChanged, bytes: size(theirs), changedCopy: theirs, looks: false)
                } else if FileManager.default.fileExists(atPath: mark(id).path(percentEncoded: false)) {
                    line.append(id)
                } else {
                    // Removed by hand, or never begun.
                    clear(id)
                }
            } else if let known, !known.contains(id) {
                // Only the database's word makes a copy ownerless: without it nothing is removed or called so.
                if let video = video(of: id) { leftOver.append(left(id, video)) } else { clear(id) }
            }
        }
        library.leftOverVideos = leftOver
        // Asked for and not finished: that goes on, and making it reads the file.
        for id in line { show(id, .waiting, bytes: listed(id)?.original?.size ?? 0, looks: false) }
        run()
    }

    /// A file was just added.
    public func added(_ file: FileText) {
        if isOn() { want(file.id) } else { look(file.id) }
    }

    /// The switch. On a file that is being transcribed it is also remembered for the next.
    public func keep(_ id: UUID, _ on: Bool) {
        guard let file = listed(id) else { return }
        switch file.state {
        case .waiting, .working: setOn(on)
        case .done, .failed: break
        }
        if on { want(id) } else { remove(id) }
    }

    /// "Remove the video": the text stays.
    public func remove(_ id: UUID) {
        stop(id)
        library.videos[id] = nil
        // A copy under way clears up after itself when it ends: it may still be writing.
        if running?.id != id, !clear(id), let video = video(of: id) {
            return show(id, .notRemoved, bytes: size(video), copy: video)
        }
        lookAtOriginal(id)
    }

    /// The file's text was deleted, and its copy goes with it.
    public func dropped(_ id: UUID) {
        stop(id)
        library.videos[id] = nil
        if running?.id != id { discard(id) }
    }

    /// Takes a deleted file's copy away, or says that it couldn't.
    private func discard(_ id: UUID) {
        guard !clear(id), listed(id) == nil, let video = video(of: id) else { return }
        var kept = left(id, video)
        kept.notRemoved = true
        library.leftOverVideos.append(kept)
    }

    public func removeLeftOver(_ id: UUID) {
        guard let i = library.leftOverVideos.firstIndex(where: { $0.id == id }) else { return }
        // One changed since it was listed stays, and its row says that it wasn't removed.
        if clear(id), changed(of: id) == nil {
            library.leftOverVideos.remove(at: i)
        } else {
            library.leftOverVideos[i].notRemoved = true
        }
    }

    /// What can be said of a file's copy when its page is shown. The added file isn't looked at: merely looking can
    /// make macOS ask for access to another disk, so that waits for a press on Keep or Remove.
    public func look(_ id: UUID) { update(id, looks: false) }

    /// The same with a look at the added file: for such a press, before anything is asked about the file.
    public func lookAtOriginal(_ id: UUID) { update(id, looks: true) }

    private func update(_ id: UUID, looks: Bool) {
        guard let file = listed(id) else { return library.videos[id] = nil }
        let before = library.videos[id]?.state
        if let video = video(of: id) {
            let state: KeptVideo.State = before == .notRemoved ? .notRemoved : .kept
            show(id, state, bytes: size(video), copy: video, looks: looks)
        } else if let theirs = changed(of: id) {
            show(id, .copyChanged, bytes: size(theirs), changedCopy: theirs, looks: looks)
        } else if isWanted(id) {
            show(id, before ?? .waiting, bytes: file.original?.size ?? 0, looks: looks)
        } else if let added = file.original {
            // Without a look, what was last found or said stands.
            let found = before.flatMap { [.noSpace, .failed, .gone, .changed].contains($0) ? $0 : nil }
            guard looks else { return show(id, found ?? .offered, bytes: added.size, looks: false) }
            guard let now = Self.facts(of: file.url) else {
                return show(id, Self.isRefused(file.url) ? .failed : .gone, bytes: added.size, looks: true)
            }
            let still: KeptVideo.State = found == .noSpace || found == .failed ? found! : .offered
            show(id, added.matches(now) ? still : .changed, bytes: now.size, looks: true)
        } else {
            library.videos[id] = nil
        }
    }

    /// It may well be there, and the app may not look: not the same as gone.
    private static func isRefused(_ url: URL) -> Bool {
        var found = stat()
        return stat(url.path(percentEncoded: false), &found) != 0 && (errno == EPERM || errno == EACCES)
    }

    public nonisolated static func facts(of url: URL) -> FileFacts? { FileFacts(of: url) }

    // MARK: Making

    private var isRecording: Bool { library.live?.isRecording == true }

    /// Asked between two pieces of a copy.
    private var mayGoOn: Bool { !isRecording && freeNow >= MeetingController.leastFree }

    /// Working out the free space can hold the main thread, so a long copy asks only now and then.
    private var freeNow: Int64 {
        if let space, .now - space.at < asksSpaceEvery { return space.free }
        let free = freeSpace()
        space = (.now, free)
        return free
    }

    private func isWanted(_ id: UUID) -> Bool {
        line.contains(id) || (running?.id == id && running?.work.isCancelled == false)
    }

    private func want(_ id: UUID) {
        guard let file = listed(id), !isWanted(id) else { return lookAtOriginal(id) }
        // A copy that was told to stop and hasn't ended: it may still get whole, which is known only once it has.
        let isEnding = running?.id == id
        if !isEnding, video(of: id) != nil || changed(of: id) != nil { return lookAtOriginal(id) }
        library.videos[id] = nil
        if !isEnding {
            guard let added = file.original, let now = Self.facts(of: file.url), added.matches(now) else {
                return lookAtOriginal(id)
            }
        }
        let bytes = file.original?.size ?? 0
        // Marks it, so that it is still wanted after a quit.
        guard prepare(id) else { return show(id, .failed, bytes: bytes) }
        line.append(id)
        show(id, isRecording ? .waitsForMeeting : .waiting, bytes: bytes)
        run()
    }

    private func run() {
        guard worker == nil, !line.isEmpty else { return }
        worker = Task {
            while let id = line.first {
                if isRecording {
                    for waiting in line { library.videos[waiting]?.state = .waitsForMeeting }
                    await pause()
                } else {
                    line.removeFirst()
                    await make(id)
                }
            }
            worker = nil
        }
    }

    private func make(_ id: UUID) async {
        guard let file = listed(id) else { return _ = clear(id) }
        // Already there: the copy before, told to stop, got whole all the same. Or somebody's file lies in its place.
        if video(of: id) != nil || changed(of: id) != nil {
            try? FileManager.default.removeItem(at: mark(id))
            return look(id)
        }
        guard let now = Self.facts(of: file.url) else {
            clear(id)
            return show(id, Self.isRefused(file.url) ? .failed : .gone, bytes: file.original?.size ?? 0)
        }
        guard let added = file.original, added.matches(now) else {
            clear(id)
            library.videos[id] = nil
            return lookAtOriginal(id)
        }
        guard freeSpace() - now.size >= Self.leaves else {
            clear(id)
            return show(id, .noSpace, bytes: now.size)
        }
        show(id, .copying, bytes: now.size)
        space = nil
        let source = file.url, target = place(id).appending(path: source.lastPathComponent), copy = copy
        let work = Task { try await copy.make(from: source, to: target) { [weak self] in await self?.mayGoOn == true } }
        running = (id, work)
        let result = await work.result
        running = nil
        // Switched off, removed or deleted while it ran; unless it has been asked for again since.
        if work.isCancelled {
            if !line.contains(id) { discard(id) }
            return look(id)
        }
        guard listed(id) != nil else { return discard(id) }
        switch result {
        case .success:
            show(id, .kept, bytes: now.size, copy: target)
        case .failure(is VideoCopy.Stopped) where freeNow >= MeetingController.leastFree:
            line.insert(id, at: 0)
            show(id, .waitsForMeeting, bytes: now.size)
        case .failure(let error):
            clear(id)
            let isFull = error is VideoCopy.Stopped || (error as? POSIXError)?.code == .ENOSPC
                || (error as? CocoaError)?.code == .fileWriteOutOfSpace
            show(id, isFull ? .noSpace : Self.facts(of: source) == nil ? .gone : .failed, bytes: now.size)
        }
    }

    /// No longer wanted, also not after a quit.
    private func stop(_ id: UUID) {
        line.removeAll { $0 == id }
        if running?.id == id { running?.work.cancel() }
        try? FileManager.default.removeItem(at: mark(id))
    }

    // MARK: The folder

    private func listed(_ id: UUID) -> FileText? { library.files.first { $0.id == id } }

    private func place(_ id: UUID) -> URL { folder.appending(path: id.uuidString, directoryHint: .isDirectory) }

    private func contents(_ url: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
    }

    private func folders() -> [UUID] { contents(folder).compactMap { UUID(uuidString: $0.lastPathComponent) } }

    private func mark(_ id: UUID) -> URL { place(id).appending(path: VideoCopy.wanted) }

    /// The file the app noted that it wrote here, if there still is one of that name, and whether it is as written.
    private func noted(_ id: UUID) -> (url: URL, isAsWritten: Bool)? {
        let record = place(id).appending(path: VideoCopy.record)
        guard let note = try? String(contentsOf: record, encoding: .utf8) else { return nil }
        let parts = note.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3, let size = Int64(parts[0]), let date = Double(parts[1]), !parts[2].contains("/") else {
            return nil
        }
        let url = place(id).appending(path: parts[2])
        guard let now = FileFacts(of: url) else { return nil }
        return (url, FileFacts(size: size, changed: Date(timeIntervalSinceReferenceDate: date)).matches(now))
    }

    /// The whole copy. Nothing else in the folder counts as one.
    private func video(of id: UUID) -> URL? { noted(id).flatMap { $0.isAsWritten ? $0.url : nil } }

    /// The copy, changed since by someone else: theirs now.
    private func changed(of id: UUID) -> URL? { noted(id).flatMap { $0.isAsWritten ? nil : $0.url } }

    private func prepare(_ id: UUID) -> Bool {
        do {
            var root = folder, values = URLResourceValues()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            // Before the first byte of any video.
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
            try FileManager.default.createDirectory(at: place(id), withIntermediateDirectories: true)
            try Data().write(to: mark(id))
            return true
        } catch {
            return false
        }
    }

    /// Takes away what the app wrote into a file's folder, and the folder once nothing else is in it. False when the
    /// video couldn't be removed.
    @discardableResult private func clear(_ id: UUID) -> Bool {
        let manager = FileManager.default
        if let video = video(of: id) {
            try? manager.removeItem(at: video)
            if self.video(of: id) != nil { return false }
        }
        // The note stays beside a changed video, so that it can still be said what it is.
        let note = changed(of: id) == nil ? [VideoCopy.record] : []
        for name in [VideoCopy.partial, VideoCopy.wanted] + note {
            try? manager.removeItem(at: place(id).appending(path: name))
        }
        // A folder that can't be listed is left alone.
        let inside = try? manager.contentsOfDirectory(atPath: place(id).path(percentEncoded: false))
        if inside?.allSatisfy({ $0 == ".DS_Store" }) == true { try? manager.removeItem(at: place(id)) }
        return true
    }

    // MARK: What is shown

    private func size(_ url: URL) -> Int64 { Self.facts(of: url)?.size ?? 0 }

    private static func hasPicture(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) != true
    }

    private func left(_ id: UUID, _ video: URL) -> LeftOverVideo {
        LeftOverVideo(id: id, url: video, bytes: size(video), hasPicture: Self.hasPicture(video))
    }

    private func show(
        _ id: UUID, _ state: KeptVideo.State, bytes: Int64, copy: URL? = nil, changedCopy: URL? = nil,
        looks: Bool = true
    ) {
        guard let file = listed(id) else { return }
        // Another file in its place is as good as none. Without a look, what was found before stands.
        var isGone = library.videos[id]?.originalGone ?? false
        if looks {
            let now = Self.facts(of: file.url)
            isGone = now == nil || file.original.map { !$0.matches(now!) } == true
        }
        library.videos[id] = KeptVideo(
            state: state, bytes: bytes, copy: copy, originalGone: isGone, hasPicture: Self.hasPicture(file.url),
            changedCopy: changedCopy)
    }
}

/// Copies one file's bytes under another name, and gives the copy its own only once it is whole. The source is only
/// read, and a link is followed. On the same disk macOS shares the bytes, which is whole at once.
public struct VideoCopy: Sendable {
    /// It was told not to go on.
    struct Stopped: Error {}
    /// What was copied is not what was there when it began.
    struct Changed: Error {}
    static let partial = ".partial"
    /// A copy is asked for and not made yet.
    static let wanted = ".wanted"
    /// What the app wrote there: its size, its date and its name, a space between.
    static let record = ".video"

    var clones = true
    var piece = 4 << 20
    /// Between two pieces. Throwing ends the copy.
    var between: @Sendable () async throws -> Void = {}

    public init() {}

    init(clones: Bool, piece: Int) {
        self.clones = clones
        self.piece = piece
    }

    @concurrent func make(from url: URL, to target: URL, mayGoOn: @Sendable () async -> Bool) async throws {
        let source = url.resolvingSymlinksInPath()
        let place = target.deletingLastPathComponent()
        let partial = place.appending(path: Self.partial), record = place.appending(path: Self.record)
        let manager = FileManager.default
        try? manager.removeItem(at: partial)
        guard let before = FileFacts(of: source) else { throw MediaError.missing }
        do {
            guard await mayGoOn() else { throw Stopped() }
            let path = partial.path(percentEncoded: false)
            if clones && clonefile(source.path(percentEncoded: false), path, 0) == 0 {
                // A locked or read-only original must not give a copy that can't be removed.
                chflags(path, 0)
                try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
                try await between()
            } else {
                try await pieces(from: source, to: partial, mayGoOn: mayGoOn)
            }
            try Task.checkCancellation()
            guard let made = FileFacts(of: partial), made.size == before.size,
                FileFacts(of: source)?.matches(before) == true
            else { throw Changed() }
            // Whatever already lies under that name is somebody else's.
            guard !manager.fileExists(atPath: target.path(percentEncoded: false)) else {
                throw CocoaError(.fileWriteFileExists)
            }
            // Noted first: the video is never there without the app knowing it as its own.
            let note = "\(made.size) \(made.changed.timeIntervalSinceReferenceDate) \(target.lastPathComponent)"
            try Data(note.utf8).write(to: record)
            do { try manager.moveItem(at: partial, to: target) } catch {
                try? manager.removeItem(at: record)
                throw error
            }
            try? manager.removeItem(at: place.appending(path: Self.wanted))
        } catch {
            try? manager.removeItem(at: partial)
            throw error
        }
    }

    private func pieces(from source: URL, to partial: URL, mayGoOn: @Sendable () async -> Bool) async throws {
        guard
            FileManager.default.createFile(
                atPath: partial.path(percentEncoded: false), contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
        let reader = try FileHandle(forReadingFrom: source), writer = try FileHandle(forWritingTo: partial)
        defer {
            try? reader.close()
            try? writer.close()
        }
        while let data = try reader.read(upToCount: piece), !data.isEmpty {
            try await between()
            try Task.checkCancellation()
            guard await mayGoOn() else { throw Stopped() }
            try writer.write(contentsOf: data)
        }
        try writer.synchronize()
    }
}
