import Contracts
import Foundation
import Testing
import os

@testable import Coordinator

private let tags = "com.apple.metadata:_kMDItemUserTags"
/// What a copy leaves free: what a meeting needs, and a margin.
private let leaves: Int64 = 3_000_000_000

/// Everything a check of the person's own file looks at.
private struct Look: Equatable {
    let content: Data
    let changed: Date
    let tag: Data
    let flags: UInt32

    init(_ url: URL) throws {
        content = try Data(contentsOf: url)
        var info = stat()
        stat(url.path(percentEncoded: false), &info)
        changed = Date(
            timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9)
        flags = info.st_flags
        var buffer = [UInt8](repeating: 0, count: 64)
        let length = getxattr(url.path(percentEncoded: false), tags, &buffer, buffer.count, 0, 0)
        tag = Data(buffer.prefix(max(0, length)))
    }
}

private func lock(_ url: URL, _ on: Bool) {
    chflags(url.path(percentEncoded: false), on ? UInt32(UF_IMMUTABLE) : 0)
}

@MainActor @Suite struct KeptVideosTests {
    @MainActor private final class World {
        let root = URL.temporaryDirectory.appending(path: "uxie-kept-\(UUID().uuidString)")
        var folder: URL { root.appending(path: "Videos") }
        let library = Library()
        var isOn = false
        var free: Int64 = .max
        /// Every id in the database, or nil when it can't be read.
        var ids: Set<UUID>? = []
        /// Run between two pieces of a copy.
        let between = OSAllocatedUnfairLock<(@Sendable () async throws -> Void)?>(initialState: nil)
        var copying = VideoCopy(clones: false, piece: 4)
        /// How often the free space is asked for while a copy is made: here every time.
        var asksSpaceEvery = Duration.zero
        private(set) var asked = 0
        private(set) lazy var videos = make()

        init() {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit {
            let found = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            while let url = found?.nextObject() as? URL { lock(url, false) }
            try? FileManager.default.removeItem(at: root)
        }

        private func make() -> KeptVideos {
            var copy = copying
            copy.between = { [between] in try await between.withLock { $0 }?() }
            return KeptVideos(
                folder: folder, library: library,
                // Weak: a copy still being made when a test fails must not take the whole run down.
                ids: { [weak self] in
                    guard let ids = self?.ids else { throw CocoaError(.fileReadCorruptFile) }
                    return ids
                },
                isOn: { [weak self] in self?.isOn == true }, setOn: { [weak self] in self?.isOn = $0 },
                freeSpace: { [weak self] in
                    self?.asked += 1
                    return self?.free ?? 0
                }, copy: copy, asksSpaceEvery: asksSpaceEvery,
                pause: { try? await Task.sleep(for: .milliseconds(2)) })
        }

        /// A file of the person's, listed as added.
        @discardableResult func file(_ name: String = "call.mp4", _ content: String = "made-up pictures") throws -> FileText {
            let url = root.appending(path: "\(UUID().uuidString)-\(name)")
            try Data(content.utf8).write(to: url)
            return list(url)
        }

        @discardableResult func list(_ url: URL) -> FileText {
            let file = FileText(
                id: UUID(), url: url, addedAt: Date(), state: .done, text: "words",
                original: KeptVideos.facts(of: url))
            library.files.insert(file, at: 0)
            ids?.insert(file.id)
            return file
        }

        func add(_ name: String = "call.mp4", _ content: String = "made-up pictures") throws -> FileText {
            let file = try file(name, content)
            videos.added(file)
            return file
        }

        /// What lies in the folder for copies, as "id/name", with a folder that holds nothing as "id/". The app's
        /// own note of what it wrote is left out.
        var kept: [String] {
            func names(_ url: URL) -> [String] {
                ((try? FileManager.default.contentsOfDirectory(atPath: url.path(percentEncoded: false))) ?? []).sorted()
            }
            return names(folder).flatMap { id -> [String] in
                let inside = names(folder.appending(path: id)).filter { $0 != ".video" }
                return inside.isEmpty ? ["\(id)/"] : inside.map { "\(id)/\($0)" }
            }
        }

        /// Puts a file into the folder of one id. A video is one the app wrote, so it is noted as that.
        func place(_ id: UUID, _ name: String, _ content: String = "made-up") throws {
            let at = folder.appending(path: id.uuidString)
            try FileManager.default.createDirectory(at: at, withIntermediateDirectories: true)
            try Data(content.utf8).write(to: at.appending(path: name))
            if name.hasSuffix(".mov") || name.hasSuffix(".mp4") {
                let made = try #require(KeptVideos.facts(of: at.appending(path: name)))
                let note = "\(made.size) \(made.changed.timeIntervalSinceReferenceDate) \(name)"
                try Data(note.utf8).write(to: at.appending(path: ".video"))
            }
        }

        /// The app quit and started again: what it knew is gone, what it wrote is there.
        func restart() {
            library.videos = [:]
            library.leftOverVideos = []
            videos = make()
            videos.start()
        }

        func name(_ file: FileText) -> String { "\(file.id.uuidString)/\(file.url.lastPathComponent)" }

        func state(_ file: FileText) -> KeptVideo.State? { library.videos[file.id]?.state }

        func until(_ what: String, _ location: SourceLocation = #_sourceLocation, _ done: () -> Bool) async {
            for _ in 0..<2000 {
                if done() { return }
                try? await Task.sleep(for: .milliseconds(2))
            }
            Issue.record("never happened: \(what)", sourceLocation: location)
        }

        func recording(_ on: Bool) {
            library.live = on ? LiveMeeting(isRecording: true, elapsed: 1, me: [], them: [], notice: nil) : nil
        }
    }

    // MARK: The switch

    @Test func withTheSwitchOffNothingIsCopied() async throws {
        let w = World()
        let file = try w.add()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!FileManager.default.fileExists(atPath: w.folder.path(percentEncoded: false)))
        #expect(w.library.videos[file.id] == KeptVideo(state: .offered, bytes: 16))
        #expect(!AppSettings().keepVideo)
    }

    /// The switch on a file that is being transcribed. The line on a finished page is for its own file only.
    @Test func theSwitchIsRememberedOnlyWhileTheFileIsTranscribed() async throws {
        let w = World()
        let first = try w.add()
        w.library.files[0].state = .working(0.4)
        w.videos.keep(first.id, true)
        #expect(w.isOn)
        await w.until("kept") { w.state(first) == .kept }
        let second = try w.add("next.mp4")
        await w.until("kept too") { w.state(second) == .kept }
        #expect(w.library.files[0].state == .done)
        w.videos.keep(second.id, false)
        #expect(w.isOn && w.state(second) == .offered)
        #expect(w.kept == [w.name(first)])
        w.videos.keep(second.id, true)
        w.videos.keep(second.id, false)
        w.library.files[0].state = .waiting
        w.videos.keep(second.id, false)
        #expect(!w.isOn)
    }

    @Test func aRecordingOfSoundAloneIsSaidToBeOne() async throws {
        let w = World()
        let sound = try w.add("note.m4a")
        let film = try w.add("call.mov")
        #expect(w.library.videos[sound.id]?.hasPicture == false)
        #expect(w.library.videos[film.id]?.hasPicture == true)
    }

    // MARK: The copy

    @Test(arguments: [true, false]) func aCopyIsWholeAndLiesWhereBackupsDontGo(clones: Bool) async throws {
        let w = World()
        w.copying = VideoCopy(clones: clones, piece: 4)
        w.isOn = true
        let path = w.folder.path(percentEncoded: false)
        func isLeftOut() -> Bool {
            (try? URL(filePath: path).resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true
        }
        // Already at the first piece.
        let early = OSAllocatedUnfairLock(initialState: [Bool]())
        w.between.withLock {
            $0 = {
                let out = (try? URL(filePath: path).resourceValues(forKeys: [.isExcludedFromBackupKey]))?
                    .isExcludedFromBackup == true
                early.withLock { $0.append(out) }
            }
        }
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        #expect(early.withLock { $0.first } == true)
        #expect(isLeftOut())
        let copy = try #require(w.library.videos[file.id]?.copy)
        #expect(copy.lastPathComponent == file.url.lastPathComponent)
        #expect(w.kept == [w.name(file)])
        #expect(try Data(contentsOf: copy) == Data("made-up pictures".utf8))
    }

    enum Break: CaseIterable { case diskFull, switchedOff, originalCut, ejected, deleted }

    @Test(arguments: Break.allCases) func aCopyBrokenOffLeavesNothing(_ how: Break) async throws {
        let w = World()
        w.isOn = true
        let file = try w.file()
        let reached = OSAllocatedUnfairLock(initialState: false)
        let goOn = OSAllocatedUnfairLock(initialState: false)
        w.between.withLock {
            $0 = {
                reached.withLock { $0 = true }
                while !goOn.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(2)) }
                if how == .diskFull { throw POSIXError(.ENOSPC) }
                // A disk pulled out: the read fails, and the file is no longer there.
                if how == .ejected {
                    try? FileManager.default.removeItem(at: file.url)
                    throw POSIXError(.EIO)
                }
            }
        }
        w.videos.added(file)
        await w.until("copying") { reached.withLock { $0 } }
        #expect(w.state(file) == .copying)
        // Under another name until it is whole.
        #expect(w.kept == ["\(file.id.uuidString)/.partial", "\(file.id.uuidString)/.wanted"])
        switch how {
        case .diskFull, .ejected: break
        case .switchedOff: w.videos.keep(file.id, false)
        case .originalCut: try Data("made".utf8).write(to: file.url)
        case .deleted:
            w.library.files = []
            w.videos.dropped(file.id)
        }
        goOn.withLock { $0 = true }
        await w.until("nothing left") { w.kept.isEmpty && w.state(file) != .copying }
        try await Task.sleep(for: .milliseconds(30))
        #expect(w.kept.isEmpty)
        switch how {
        case .diskFull: #expect(w.state(file) == .noSpace)
        case .switchedOff: #expect(w.state(file) == .offered)
        case .originalCut: #expect(w.state(file) == .failed)
        case .ejected: #expect(w.state(file) == .gone)
        case .deleted: #expect(w.library.videos[file.id] == nil)
        }
    }

    /// What a quit left half done counts for nothing, and the copy starts over.
    @Test func aCopyAQuitBrokeOffStartsOver() async throws {
        let w = World()
        let file = try w.file()
        try w.place(file.id, ".partial", "made")
        try w.place(file.id, ".wanted", "")
        w.videos.start()
        await w.until("kept") { w.state(file) == .kept }
        #expect(w.kept == [w.name(file)])
        #expect(try Data(contentsOf: #require(w.library.videos[file.id]?.copy)) == Data("made-up pictures".utf8))
    }

    // MARK: A copy that waited

    /// What a quit leaves of a copy that waited: the mark that it is wanted.
    @Test func aCopyThatWaitedForAMeetingStartsAlsoAfterAQuit() async throws {
        let w = World()
        let file = try w.file()
        try w.place(file.id, ".wanted", "")
        w.recording(true)
        w.videos.start()
        await w.until("waits") { w.state(file) == .waitsForMeeting }
        w.recording(false)
        await w.until("kept") { w.state(file) == .kept }
    }

    @Test func afterTheMeetingAFileThatIsGoneIsSaidToBe() async throws {
        let w = World()
        w.isOn = true
        w.recording(true)
        let file = try w.add()
        await w.until("waits") { w.state(file) == .waitsForMeeting }
        try FileManager.default.removeItem(at: file.url)
        w.recording(false)
        await w.until("said") { w.state(file) == .gone }
        #expect(w.library.videos[file.id]?.originalGone == true)
        #expect(w.kept.isEmpty)
    }

    // MARK: The person's own file

    @Test(arguments: [true, false]) func thePersonsFileIsOnlyRead(clones: Bool) async throws {
        let w = World()
        w.copying = VideoCopy(clones: clones, piece: 4)
        w.isOn = true
        let file = try w.file()
        let path = file.url.path(percentEncoded: false)
        setxattr(path, tags, "made-up tag", 11, 0, 0)
        lock(file.url, true)
        let before = try Look(file.url)

        w.videos.added(file)
        await w.until("kept") { w.state(file) == .kept }
        #expect(try Look(file.url) == before)
        // The copy of a locked file can be removed.
        w.videos.remove(file.id)
        #expect(w.kept.isEmpty && w.state(file) == .offered)
        #expect(try Look(file.url) == before)

        w.videos.keep(file.id, true)
        await w.until("kept again") { w.state(file) == .kept }
        w.library.files = []
        w.videos.dropped(file.id)
        #expect(w.kept.isEmpty)
        #expect(try Look(file.url) == before)

        let broken = KeptVideosTests.World()
        broken.isOn = true
        broken.between.withLock { $0 = { throw POSIXError(.EIO) } }
        let other = broken.list(file.url)
        broken.videos.added(other)
        await broken.until("failed") { broken.state(other) == .failed }
        #expect(try Look(file.url) == before)
        lock(file.url, false)
    }

    @Test func aLinkIsFollowedToTheVideoItself() async throws {
        let w = World()
        w.isOn = true
        let real = w.root.appending(path: "real.mp4"), link = w.root.appending(path: "link.mp4")
        try Data("made-up pictures".utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let file = w.list(link)
        w.videos.added(file)
        await w.until("kept") { w.state(file) == .kept }
        let copy = try #require(w.library.videos[file.id]?.copy)
        try FileManager.default.removeItem(at: real)
        #expect(try Data(contentsOf: copy) == Data("made-up pictures".utf8))
        #expect(try FileManager.default.attributesOfItem(atPath: copy.path)[.type] as? FileAttributeType == .typeRegular)
    }

    // MARK: Meetings and free space first

    @Test func noCopyStartsWhileAMeetingRecords() async throws {
        let w = World()
        w.isOn = true
        w.recording(true)
        let file = try w.add()
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.state(file) == .waitsForMeeting)
        #expect(w.kept == ["\(file.id.uuidString)/.wanted"])
        w.recording(false)
        await w.until("kept after it") { w.state(file) == .kept }
    }

    @Test func aMeetingThatStartsStopsTheCopyUntilItIsOver() async throws {
        let w = World()
        w.isOn = true
        let library = w.library
        let starts = OSAllocatedUnfairLock(initialState: true)
        w.between.withLock {
            $0 = {
                guard starts.withLock({ first in
                    defer { first = false }
                    return first
                }) else { return }
                await MainActor.run {
                    library.live = LiveMeeting(isRecording: true, elapsed: 1, me: [], them: [], notice: nil)
                }
            }
        }
        let file = try w.add()
        await w.until("waits") { w.state(file) == .waitsForMeeting }
        #expect(w.kept == ["\(file.id.uuidString)/.wanted"])
        w.recording(false)
        await w.until("kept after it") { w.state(file) == .kept }
    }

    @Test func noCopyLeavesLessThanAMeetingNeeds() async throws {
        let w = World()
        w.isOn = true
        w.free = 16 + leaves - 1
        let file = try w.add()
        await w.until("no space") { w.state(file) == .noSpace }
        #expect(w.kept.isEmpty)
        w.free = 16 + leaves
        w.videos.keep(file.id, true)
        await w.until("kept") { w.state(file) == .kept }
    }

    @Test func aCopyStopsWhenTheSpaceRunsShortMidway() async throws {
        let w = World()
        w.isOn = true
        let file = try w.file()
        w.between.withLock { $0 = { [weak w] in await MainActor.run { w?.free = 1_000_000_000 } } }
        w.videos.added(file)
        await w.until("no space") { w.state(file) == .noSpace }
        #expect(w.kept.isEmpty)
    }

    // MARK: Copies found again, also without a text

    @Test func aCopyWithoutATextIsShownAndStaysUntilRemoved() async throws {
        let w = World()
        let id = UUID()
        try w.place(id, "old call.mov")
        try w.place(UUID(), ".partial")
        w.videos.start()
        #expect(w.library.leftOverVideos.map(\.id) == [id])
        #expect(w.library.leftOverVideos.first?.bytes == 7)
        #expect(w.library.leftOverVideos.first?.url.lastPathComponent == "old call.mov")
        #expect(w.kept == ["\(id.uuidString)/old call.mov"])
        lock(try #require(w.library.leftOverVideos.first?.url), true)
        w.videos.removeLeftOver(id)
        #expect(w.library.leftOverVideos.first?.notRemoved == true)
        lock(try #require(w.library.leftOverVideos.first?.url), false)
        w.videos.removeLeftOver(id)
        #expect(w.kept.isEmpty && w.library.leftOverVideos.isEmpty)
    }

    @Test func withADatabaseThatCantBeReadNothingIsRemovedOrOffered() throws {
        let w = World()
        let first = UUID(), second = UUID()
        try w.place(first, "call.mov")
        try w.place(second, ".partial")
        let names = ["\(first.uuidString)/call.mov", "\(second.uuidString)/.partial"].sorted()
        w.ids = nil
        w.videos.start()
        #expect(w.library.leftOverVideos.isEmpty)
        #expect(w.kept == names)
    }

    @Test func theCopyOfARowThatCantBeReadIsNotOwnerless() throws {
        let w = World()
        let id = UUID()
        try w.place(id, "call.mov")
        // It has a row, which the list of files leaves out.
        w.ids = [id]
        w.videos.start()
        #expect(w.library.leftOverVideos.isEmpty)
        #expect(w.kept == ["\(id.uuidString)/call.mov"])
    }

    @Test func atTheStartACopyIsFoundAgainAlsoOnceTheFileIsGone() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        try FileManager.default.removeItem(at: file.url)
        w.library.videos = [:]
        w.videos.start()
        w.videos.lookAtOriginal(file.id)
        let found = try #require(w.library.videos[file.id])
        #expect(found.state == .kept && found.originalGone && found.bytes == 16)
        #expect(found.copy?.lastPathComponent == file.url.lastPathComponent)
        #expect(w.library.source(of: file) == found.copy)
    }

    /// Without a look at the added file, which macOS may ask about.
    @Test func theCopyIsReadWheneverThereIsOne() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        #expect(w.library.source(of: file) == file.url)
        await w.until("kept") { w.state(file) == .kept }
        #expect(w.library.source(of: file) == w.library.videos[file.id]?.copy)
    }

    // MARK: Keeping one later, and deleting

    enum Difference: CaseIterable { case size, date, gone, neverSeen }

    @Test(arguments: Difference.allCases) func keptLaterOnlyWhenItIsStillTheSameFile(_ how: Difference) async throws {
        let w = World()
        var file = try w.file()
        switch how {
        case .size: try Data("another".utf8).write(to: file.url)
        case .date:
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.url.path(percentEncoded: false))
        case .gone: try FileManager.default.removeItem(at: file.url)
        case .neverSeen:
            file.original = nil
            w.library.files = [file]
        }
        // The page offers it without having looked; the press looks, and says what it found.
        w.videos.look(file.id)
        #expect(w.state(file) == (how == .neverSeen ? nil : .offered))
        w.videos.keep(file.id, true)
        switch how {
        case .size, .date: #expect(w.state(file) == .changed)
        case .gone: #expect(w.state(file) == .gone)
        case .neverSeen: #expect(w.library.videos[file.id] == nil)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.kept.isEmpty)
    }

    @Test func deletingOneOfTwoTextsOfAFileLeavesTheOthersCopy() async throws {
        let w = World()
        w.isOn = true
        let first = try w.add()
        let second = w.list(first.url)
        w.videos.added(second)
        await w.until("both kept") { w.state(first) == .kept && w.state(second) == .kept }
        w.library.files.removeAll { $0.id == first.id }
        w.videos.dropped(first.id)
        #expect(w.kept == [w.name(second)])
        #expect(w.state(second) == .kept)
    }

    @Test func anotherVideoInItsPlaceIsNeverReadAsIt() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        try Data("quite another video, longer".utf8).write(to: file.url)
        let copy = try #require(w.library.videos[file.id]?.copy)
        // Before anyone has looked again.
        #expect(w.library.source(of: file) == copy)
        w.videos.lookAtOriginal(file.id)
        #expect(w.library.videos[file.id]?.originalGone == true)
    }

    @Test func aCopyRemovedByHandIsNotMadeAgain() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        let copy = try #require(w.library.videos[file.id]?.copy)
        try FileManager.default.removeItem(at: copy)
        try Data().write(to: copy.deletingLastPathComponent().appending(path: ".DS_Store"))
        w.videos.look(file.id)
        #expect(w.state(file) == .offered)
        w.isOn = false
        w.library.videos = [:]
        w.videos.start()
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.library.videos[file.id] == nil)
        #expect(w.kept.isEmpty)
    }

    @Test func whatTheAppDidntWriteIsNeitherShownNorRemoved() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        let place = w.folder.appending(path: file.id.uuidString)
        let notes = place.appending(path: "a notes.txt")
        try Data("a person's own notes".utf8).write(to: notes)
        w.videos.look(file.id)
        #expect(w.library.videos[file.id]?.copy?.lastPathComponent == file.url.lastPathComponent)
        let only = ["\(file.id.uuidString)/a notes.txt"]
        w.videos.remove(file.id)
        #expect(w.kept == only && w.state(file) == .offered)
        // Nor by deleting the text, at the start, or as a copy without one.
        w.library.files = []
        w.videos.dropped(file.id)
        #expect(w.kept == only)
        w.ids = []
        w.videos.start()
        #expect(w.kept == only && w.library.leftOverVideos.isEmpty)
        try w.place(file.id, "old.mov")
        w.videos.start()
        #expect(w.library.leftOverVideos.map(\.url.lastPathComponent) == ["old.mov"])
        w.videos.removeLeftOver(file.id)
        #expect(w.kept == only && w.library.leftOverVideos.isEmpty)
    }

    /// A file of the person's under the very name the copy would get, or in the copy's place, stays theirs.
    @Test func aFileOfTheSameNameIsNotTheApps() async throws {
        let w = World()
        w.isOn = true
        let file = try w.file()
        let place = w.folder.appending(path: file.id.uuidString)
        let theirs = place.appending(path: file.url.lastPathComponent)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: theirs)
        w.videos.added(file)
        await w.until("failed") { w.state(file) == .failed }
        #expect(try Data(contentsOf: theirs) == Data("theirs".utf8))

        let other = try w.add("next.mp4")
        await w.until("kept") { w.state(other) == .kept }
        let copy = try #require(w.library.videos[other.id]?.copy)
        try Data("edited since".utf8).write(to: copy)
        w.videos.look(other.id)
        w.videos.remove(other.id)
        #expect(try Data(contentsOf: copy) == Data("edited since".utf8))
    }

    /// Deleted just as the copy is finished: no row for a video that isn't there, and nothing left on the disk.
    @Test(arguments: [true, false]) func deletedAtAnyMomentNothingIsLeft(clones: Bool) async throws {
        let w = World()
        w.copying = VideoCopy(clones: clones, piece: 4)
        w.isOn = true
        var ghosts = 0
        for i in 0..<200 {
            let file = try w.add("r\(i).mp4")
            try await Task.sleep(for: .microseconds(Int.random(in: 0...2_500)))
            w.library.files = []
            w.videos.dropped(file.id)
            try await Task.sleep(for: .milliseconds(4))
            ghosts += w.library.leftOverVideos.count
            w.library.leftOverVideos = []
        }
        await w.until("nothing left") { w.kept.isEmpty }
        #expect(ghosts == 0)
    }

    /// Only a file with a copy, or one to be made, is looked at: looking at the others could make macOS ask for
    /// access to where they lie, at every start.
    @Test func atTheStartOtherFilesAreNotLookedAt() throws {
        let w = World()
        let file = try w.file()
        w.videos.start()
        #expect(w.library.videos[file.id] == nil)
    }

    /// Working out the free space can take a while on the main thread, so a long copy asks now and then.
    @Test func aLongCopyDoesNotAskForTheFreeSpaceAtEveryPiece() async throws {
        let w = World()
        w.asksSpaceEvery = .seconds(60)
        w.isOn = true
        let file = try w.add("call.mp4", String(repeating: "made-up pictures", count: 20))
        await w.until("kept") { w.state(file) == .kept }
        // Once before it starts, once for its pieces.
        #expect(w.asked == 2)
    }

    // MARK: Asked for again, refused, or changed outside the app

    /// Holds a copy between two pieces until it is let go.
    private func held(_ w: World) -> OSAllocatedUnfairLock<(reached: Bool, open: Bool)> {
        let hold = OSAllocatedUnfairLock(initialState: (reached: false, open: false))
        w.between.withLock {
            $0 = {
                hold.withLock { $0.reached = true }
                while !hold.withLock({ $0.open }) { try? await Task.sleep(for: .milliseconds(2)) }
            }
        }
        return hold
    }

    @Test func askedForAgainWhileTheCopyIsStillWritten() async throws {
        let w = World()
        w.isOn = true
        let file = try w.file()
        let hold = held(w)
        w.videos.added(file)
        await w.until("copying") { hold.withLock { $0.reached } }
        w.videos.keep(file.id, false)
        w.videos.keep(file.id, true)
        hold.withLock { $0.open = true }
        await w.until("kept") { w.state(file) == .kept }
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.state(file) == .kept && w.kept == [w.name(file)])
    }

    /// Written, and the app hasn't taken it in yet: the main thread is held from the copy's last piece until both
    /// presses are made.
    @Test(arguments: [false, true]) func askedForAgainAsTheCopyEnds(originalGone: Bool) async throws {
        let w = World()
        w.copying = VideoCopy(clones: true, piece: 4)
        w.isOn = true
        let file = try w.file()
        let hold = held(w)
        w.videos.added(file)
        await w.until("copying") { hold.withLock { $0.reached } }
        let place = w.folder.appending(path: file.id.uuidString)
        func exists(_ name: String) -> Bool {
            FileManager.default.fileExists(atPath: place.appending(path: name).path(percentEncoded: false))
        }
        hold.withLock { $0.open = true }
        for _ in 0..<2000 where !exists(file.url.lastPathComponent) || exists(".wanted") { usleep(1_000) }
        try #require(exists(file.url.lastPathComponent) && !exists(".wanted"))
        if originalGone { try FileManager.default.removeItem(at: file.url) }
        w.videos.keep(file.id, false)
        w.videos.keep(file.id, true)
        await w.until("settled") { w.state(file) == .kept && w.kept == [w.name(file)] }
        // And it stays: the copy that was told to stop has had its turn by now.
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.state(file) == .kept)
        #expect(w.kept == [w.name(file)])
    }

    /// Switched off or removed while it is copied, and the app is gone before the copy has cleared up.
    @Test func removedWhileCopyingAndThenAQuitIsNotMadeAgain() async throws {
        let w = World()
        w.isOn = true
        let file = try w.file()
        let hold = held(w)
        w.videos.added(file)
        await w.until("copying") { hold.withLock { $0.reached } }
        w.videos.remove(file.id)
        #expect(w.kept == ["\(file.id.uuidString)/.partial"])
        w.isOn = false
        w.between.withLock { $0 = nil }
        w.restart()
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.library.videos[file.id] == nil)
        #expect(w.kept.isEmpty)
        hold.withLock { $0.open = true }
    }

    /// Merely looking at the added file makes macOS ask for access to another disk, so neither the start nor
    /// the page does. With the files gone, what they say shows that they didn't look.
    @Test func neitherTheStartNorThePageLooksAtTheAddedFile() async throws {
        let w = World()
        let plain = try w.file("plain.mp4")
        w.isOn = true
        let kept = try w.add("kept.mp4")
        await w.until("kept") { w.state(kept) == .kept }
        try FileManager.default.removeItem(at: plain.url)
        try FileManager.default.removeItem(at: kept.url)
        w.isOn = false
        w.restart()
        w.videos.look(plain.id)
        w.videos.look(kept.id)
        #expect(w.state(plain) == .offered && w.library.videos[plain.id]?.originalGone == false)
        #expect(w.state(kept) == .kept && w.library.videos[kept.id]?.originalGone == false)
        // A press looks, and the page goes on saying what it found.
        w.videos.keep(plain.id, true)
        #expect(w.state(plain) == .gone && w.library.videos[plain.id]?.originalGone == true)
        w.videos.look(plain.id)
        #expect(w.state(plain) == .gone && w.library.videos[plain.id]?.originalGone == true)
        w.videos.lookAtOriginal(kept.id)
        #expect(w.state(kept) == .kept && w.library.videos[kept.id]?.originalGone == true)
        w.videos.look(kept.id)
        #expect(w.library.videos[kept.id]?.originalGone == true)
        w.videos.remove(kept.id)
        #expect(w.state(kept) == .gone && w.kept.isEmpty)
    }

    enum Refusal: CaseIterable { case reading, looking }

    /// A copy that was asked for and not finished goes on after a start. Where macOS refuses the file then, that is
    /// said once, the file isn't called gone, and nothing tries again by itself.
    @Test(arguments: Refusal.allCases) func aRefusedCopyIsSaidOnceAndNotTriedAgain(_ how: Refusal) async throws {
        let w = World()
        let inside = w.root.appending(path: "theirs")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
        let url = inside.appending(path: "call.mp4")
        try Data("made-up pictures".utf8).write(to: url)
        let file = w.list(url)
        try w.place(file.id, ".wanted", "")
        let closed = (how == .reading ? url : inside).path(percentEncoded: false)
        chmod(closed, 0)
        defer { chmod(closed, 0o700) }
        w.videos.start()
        await w.until("said") { w.state(file) == .failed }
        #expect(w.kept.isEmpty)
        w.restart()
        try await Task.sleep(for: .milliseconds(50))
        #expect(w.library.videos[file.id] == nil && w.kept.isEmpty)
        // Pressed again, it tries once more and says the same.
        w.videos.keep(file.id, true)
        await w.until("said again") { w.state(file) == .failed }
        #expect(w.kept.isEmpty)
    }

    /// A copy the person changed is theirs from then on, and the app says that it was changed.
    @Test(arguments: [true, false]) func aCopyChangedOutsideIsSaidAndLeftAlone(sameSize: Bool) async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        let copy = try #require(w.library.videos[file.id]?.copy)
        let theirs = Data((sameSize ? "other-up pictures" : "cut").utf8.prefix(sameSize ? 16 : 3))
        try theirs.write(to: copy)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: copy.path(percentEncoded: false))
        func isSaid() {
            #expect(w.state(file) == .copyChanged)
            #expect(w.library.videos[file.id]?.copy == nil)
            #expect(w.library.videos[file.id]?.changedCopy?.lastPathComponent == file.url.lastPathComponent)
            #expect((try? Data(contentsOf: copy)) == theirs)
        }
        w.videos.look(file.id)
        isSaid()
        w.videos.keep(file.id, true)
        try await Task.sleep(for: .milliseconds(30))
        isSaid()
        w.videos.remove(file.id)
        isSaid()
        w.videos.keep(file.id, false)
        isSaid()
        w.restart()
        isSaid()
        // Never played, also once the original is gone.
        try FileManager.default.removeItem(at: file.url)
        w.videos.lookAtOriginal(file.id)
        isSaid()
        #expect(w.library.source(of: file) == file.url)
        #expect(w.library.videos[file.id]?.originalGone == true)
        // Its text deleted: it stays where it is, also after a start.
        w.library.files = []
        w.ids = []
        w.videos.dropped(file.id)
        w.restart()
        #expect((try? Data(contentsOf: copy)) == theirs)
        #expect(w.library.leftOverVideos.isEmpty)
    }

    /// A copy without a text, changed after it was listed: Remove leaves it, and says so.
    @Test func aCopyWithoutATextChangedSinceItWasListedIsNotRemoved() throws {
        let w = World()
        let id = UUID()
        try w.place(id, "old.mov")
        w.videos.start()
        let url = try #require(w.library.leftOverVideos.first?.url)
        try Data("edited since".utf8).write(to: url)
        w.videos.removeLeftOver(id)
        #expect((try? Data(contentsOf: url)) == Data("edited since".utf8))
        #expect(w.library.leftOverVideos.map(\.notRemoved) == [true])
    }

    @Test func aChangedCopyThatIsThenRemovedByHandIsOfferedAgain() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        let copy = try #require(w.library.videos[file.id]?.copy)
        try Data("cut".utf8).write(to: copy)
        w.videos.look(file.id)
        #expect(w.state(file) == .copyChanged)
        try FileManager.default.removeItem(at: copy)
        w.videos.look(file.id)
        #expect(w.state(file) == .offered)
    }

    @Test func aRemovalThatFailsIsSaid() async throws {
        let w = World()
        w.isOn = true
        let file = try w.add()
        await w.until("kept") { w.state(file) == .kept }
        let copy = try #require(w.library.videos[file.id]?.copy)
        lock(copy, true)
        w.videos.remove(file.id)
        #expect(w.state(file) == .notRemoved)
        #expect(w.library.videos[file.id]?.copy == copy)
        // Its text deleted all the same: the copy is then shown as one without a text.
        w.library.files = []
        w.videos.dropped(file.id)
        #expect(w.library.leftOverVideos.map(\.id) == [file.id])
        lock(copy, false)
    }
}
