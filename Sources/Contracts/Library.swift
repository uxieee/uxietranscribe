import Foundation
import Observation

// MARK: Files and meetings

/// Who is speaking: the microphone, or the Mac's sound.
public enum Side: String, Codable, Sendable { case me, them }

/// Times are in seconds.
public struct TimedWord: Codable, Equatable, Sendable {
    public let text: String
    public let start, end: Double

    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

public struct LongText: Equatable, Sendable {
    public let words: [TimedWord]
    public let seconds: Double
    /// 600 of them, each 0...1.
    public let peaks: [Float]
    public let hasGap: Bool

    public init(words: [TimedWord], seconds: Double, peaks: [Float], hasGap: Bool) {
        self.words = words
        self.seconds = seconds
        self.peaks = peaks
        self.hasGap = hasGap
    }
}

/// Where a new timed line starts inside a turn's or a paragraph's text, when someone talks for long.
public struct TimeMark: Codable, Equatable, Sendable {
    /// Which word of the text starts the line, counted from 0 with the text split at spaces.
    public let word: Int
    public let time: Double

    public init(word: Int, time: Double) {
        self.word = word
        self.time = time
    }
}

/// A few words of a turn's or a paragraph's text, and when they are heard: what subtitles are made of.
public struct Phrase: Codable, Equatable, Sendable {
    /// Its first word, counted as in `TimeMark`.
    public let word: Int
    public let start, end: Double

    public init(word: Int, start: Double, end: Double) {
        self.word = word
        self.start = start
        self.end = end
    }
}

public struct Turn: Codable, Equatable, Sendable {
    public let side: Side
    public let start: Double
    public let text: String
    /// Which speaker of this meeting, once speakers were looked for.
    public var speaker: Int?
    /// The times after the first, when there are any.
    public var marks: [TimeMark]?
    /// Nil in text written before these were kept.
    public var phrases: [Phrase]?

    public init(
        side: Side, start: Double, text: String, speaker: Int? = nil, marks: [TimeMark]? = nil,
        phrases: [Phrase]? = nil
    ) {
        self.phrases = phrases
        self.marks = marks
        self.speaker = speaker
        self.side = side
        self.start = start
        self.text = text
    }
}

public enum WorkState: Codable, Equatable, Sendable { case waiting, working(Double), done, failed(String) }

public enum StopReason: String, Codable, Sendable { case user, sleep, diskFull, quit, silence, crash, writeFailed }

/// A file's size and date when it was added, which tell later whether it is still the same file.
public struct FileFacts: Codable, Equatable, Sendable {
    public let size: Int64
    public let changed: Date

    public init(size: Int64, changed: Date) {
        self.size = size
        self.changed = changed
    }

    /// Of the video itself, when a link was added. Nil when there is no file to look at.
    public init?(of url: URL) {
        let path = url.resolvingSymlinksInPath().path(percentEncoded: false)
        guard let found = try? FileManager.default.attributesOfItem(atPath: path),
            found[.type] as? FileAttributeType == .typeRegular, let size = (found[.size] as? NSNumber)?.int64Value,
            let changed = found[.modificationDate] as? Date
        else { return nil }
        self.init(size: size, changed: changed)
    }

    /// The same file, as far as size and date tell. The database gives the date back to within a millisecond.
    public func matches(_ other: FileFacts) -> Bool {
        size == other.size && abs(changed.timeIntervalSince(other.changed)) < 0.001
    }
}

/// The copy of a file's video that the app keeps with its text, or can make.
public struct KeptVideo: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        /// No copy, and the file is still the one that was added.
        case offered
        /// Another file lies where the added one was, so no copy is offered.
        case changed
        /// To be copied after another copy.
        case waiting
        /// To be copied once the meeting that is being recorded is over.
        case waitsForMeeting
        /// It was to be copied, and the file went before that could be done.
        case gone
        case copying, kept
        case noSpace, failed
        /// Removing the copy didn't work, so it is still there.
        case notRemoved
        /// The kept video was changed outside the app, so it is the person's now: neither played nor removed.
        case copyChanged
    }

    public var state: State
    /// Of the copy, or of the file that would be copied.
    public var bytes: Int64
    /// Where the copy lies, once it is whole.
    public var copy: URL?
    /// Where the changed video lies, to be shown in Finder.
    public var changedCopy: URL?
    /// The added file isn't where it was, so the copy may be the only one.
    public var originalGone: Bool
    /// False for a recording of sound alone.
    public var hasPicture: Bool

    public init(
        state: State, bytes: Int64, copy: URL? = nil, originalGone: Bool = false, hasPicture: Bool = true,
        changedCopy: URL? = nil
    ) {
        self.changedCopy = changedCopy
        self.hasPicture = hasPicture
        self.state = state
        self.bytes = bytes
        self.copy = copy
        self.originalGone = originalGone
    }
}

/// A kept copy whose text isn't in the app any more. It stays until someone removes it.
public struct LeftOverVideo: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public let bytes: Int64
    public let hasPicture: Bool
    /// Removing it didn't work.
    public var notRemoved = false

    public init(id: UUID, url: URL, bytes: Int64, hasPicture: Bool = true) {
        self.hasPicture = hasPicture
        self.id = id
        self.url = url
        self.bytes = bytes
    }
}

public struct FileText: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let url: URL
    public let addedAt: Date
    public var state: WorkState
    public var text: String
    /// The name given in the app. Nil shows the file's own; the file on the disk is never renamed.
    public var name: String?
    /// Who speaks when, and what each is called. Never what anyone sounds like.
    public var speakers: [Int: SpeakerName]
    public var spans: [SpeakerSpan]
    public var paragraphs: [Paragraph]
    /// Nil for a file added before these were kept, or that couldn't be looked at.
    public var original: FileFacts?

    public var title: String { name ?? url.lastPathComponent }

    public init(
        id: UUID, url: URL, addedAt: Date, state: WorkState, text: String, name: String? = nil,
        speakers: [Int: SpeakerName] = [:], spans: [SpeakerSpan] = [], paragraphs: [Paragraph] = [],
        original: FileFacts? = nil
    ) {
        self.id = id
        self.url = url
        self.addedAt = addedAt
        self.state = state
        self.text = text
        self.name = name
        self.speakers = speakers
        self.spans = spans
        self.paragraphs = paragraphs
        self.original = original
    }
}

public struct Meeting: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public let startedAt: Date
    public var seconds: Double
    public var hasVideo: Bool
    /// The sides with no sound.
    public var missing: Set<Side>
    public var stopReason: StopReason?
    public var state: WorkState
    public var turns: [Turn]
    public var peaksMe, peaksThem: [Float]
    public var leftOut: [LeftOut]
    public var triedByItself: Bool
    /// How often each side had a gap of more than 50 ms that macOS left, filled with silence.
    public var gaps: [Side: Int]
    /// The sides whose file couldn't be written to the end.
    public var notWritten: Set<Side>
    /// The tracks are no longer in the folder. The text made from them stays.
    public var isRecordingGone = false
    /// Who speaks when among the others, and what each is called. Never what anyone sounds like.
    public var speakers: [Int: SpeakerName]
    public var spans: [SpeakerSpan]

    public init(
        id: UUID, name: String, startedAt: Date, seconds: Double, hasVideo: Bool, missing: Set<Side>,
        stopReason: StopReason?, state: WorkState, turns: [Turn], peaksMe: [Float], peaksThem: [Float],
        leftOut: [LeftOut], triedByItself: Bool, gaps: [Side: Int] = [:], notWritten: Set<Side> = [],
        speakers: [Int: SpeakerName] = [:], spans: [SpeakerSpan] = []
    ) {
        self.id = id
        self.name = name
        self.startedAt = startedAt
        self.seconds = seconds
        self.hasVideo = hasVideo
        self.missing = missing
        self.stopReason = stopReason
        self.state = state
        self.turns = turns
        self.peaksMe = peaksMe
        self.peaksThem = peaksThem
        self.leftOut = leftOut
        self.triedByItself = triedByItself
        self.gaps = gaps
        self.notWritten = notWritten
        self.speakers = speakers
        self.spans = spans
    }

    /// A meeting saved by an earlier version still opens: a field it doesn't have keeps its default, as does one
    /// that can't be read. Only which meeting it is and when it was can't be made up.
    public init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ otherwise: T) -> T {
            (try? saved.decode(T.self, forKey: key)) ?? otherwise
        }
        self.init(
            id: try saved.decode(UUID.self, forKey: .id), name: read(.name, "Meeting"),
            startedAt: try saved.decode(Date.self, forKey: .startedAt), seconds: read(.seconds, 0),
            hasVideo: read(.hasVideo, false), missing: read(.missing, []), stopReason: read(.stopReason, nil),
            state: read(.state, .done), turns: read(.turns, []), peaksMe: read(.peaksMe, []),
            peaksThem: read(.peaksThem, []), leftOut: read(.leftOut, []), triedByItself: read(.triedByItself, false),
            gaps: read(.gaps, [:]), notWritten: read(.notWritten, []),
            speakers: read(.speakers, [:]), spans: read(.spans, []))
        isRecordingGone = read(.isRecordingGone, false)
    }
}

/// A stretch of a meeting that was a dictation, in seconds from its start.
public struct LeftOut: Codable, Equatable, Sendable {
    public let start, end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

public enum MeetingNotice: Equatable, Sendable {
    case noSoundYet, blocked, noMicrophone, nothingToRecord, lost(Side), voiceLeftOut, stopped(StopReason), lowDisk
    /// That side's track can't be written.
    case cannotSave(Side)
    /// The sound is recorded and the screen isn't: `refused` when macOS doesn't allow it.
    case noPicture(refused: Bool)
}

/// The meeting that is being recorded now.
public struct LiveMeeting: Equatable, Sendable {
    public var isRecording: Bool
    public var elapsed: Double
    /// The last 58 levels, each 0...1.
    public var me, them: [Float]
    public var notice: MeetingNotice?
    /// True only while pictures of the screen are really being written.
    public var filming: Bool

    public init(
        isRecording: Bool, elapsed: Double, me: [Float], them: [Float], notice: MeetingNotice?, filming: Bool = false
    ) {
        self.isRecording = isRecording
        self.elapsed = elapsed
        self.me = me
        self.them = them
        self.notice = notice
        self.filming = filming
    }
}

public enum MediaError: Error, Equatable { case missing, cannotOpen, noSound }

// MARK: What the modules provide to each other

public protocol LongTranscribing: Sendable {
    func transcribe(_ url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> LongText
}

public protocol LibraryStore: Sendable {
    func files() throws -> [FileText]
    /// Every file's id, also of the rows `files` leaves out. Throws when they can't be read.
    func fileIDs() throws -> Set<UUID>
    func save(_ f: FileText) throws
    func deleteFile(_ id: UUID) throws
    func meetings() throws -> [Meeting]
    func save(_ m: Meeting) throws
    func deleteMeeting(_ id: UUID) throws
}

// MARK: What the screens show

@MainActor @Observable public final class Library {
    /// Newest first, like the meetings.
    public var files: [FileText] = []
    public var meetings: [Meeting] = []
    public var live: LiveMeeting?
    /// Nil: filming is switched off or macOS doesn't allow it, so there is nothing to choose.
    public var film: FilmState?
    public var waitsForModel = false
    /// By a file's id. No entry: nothing is kept of it and nothing can be.
    public var videos: [UUID: KeptVideo] = [:]
    public var leftOverVideos: [LeftOverVideo] = []
    /// Files being transcribed again from their kept copy, waiting or running. Their old text stays meanwhile.
    public var transcribingAgain: Set<UUID> = []
    /// Why the last such run of a file didn't work.
    public var againProblems: [UUID: String] = [:]

    public init() {}

    /// Where a file's sound is read from: its kept copy where there is one, so that the file itself, which macOS may
    /// ask about, isn't even looked at.
    public func source(of file: FileText) -> URL { videos[file.id]?.copy ?? file.url }
}
