import Foundation

/// A stretch of a recording in which one speaker talks, in seconds from its start. Speakers are numbered within
/// their recording.
public struct SpeakerSpan: Codable, Equatable, Sendable {
    public let speaker: Int
    public let start, end: Double

    public init(speaker: Int, start: Double, end: Double) {
        self.speaker = speaker
        self.start = start
        self.end = end
    }
}

/// What one voice sounds like: 256 numbers. Held in memory only, so deliberately not `Codable`.
public struct VoiceNumbers: Equatable, Sendable {
    public let numbers: [Float]
    /// Of voice they were made from.
    public let seconds: Double

    public init(numbers: [Float], seconds: Double) {
        self.numbers = numbers
        self.seconds = seconds
    }
}

/// Where a saved voice print came from, so a correction can take it back.
public struct PrintSource: Codable, Hashable, Sendable {
    /// A meeting or a file.
    public let recording: UUID
    public let speaker: Int

    public init(recording: UUID, speaker: Int) {
        self.recording = recording
        self.speaker = speaker
    }
}

/// Voice numbers that are saved. Only a `Person` holds them.
public struct VoicePrint: Codable, Equatable, Sendable {
    public let numbers: [Float]
    public let seconds: Double
    public let source: PrintSource

    public init(numbers: [Float], seconds: Double, source: PrintSource) {
        self.numbers = numbers
        self.seconds = seconds
        self.source = source
    }
}

public struct FoundSpeakers: Equatable, Sendable {
    public let spans: [SpeakerSpan]

    public init(spans: [SpeakerSpan]) {
        self.spans = spans
    }
}

/// The name a recording shows for one of its speakers.
public struct SpeakerName: Codable, Equatable, Sendable {
    public var name: String
    public var person: UUID?
    /// Recognised, not yet confirmed.
    public var isGuess: Bool

    public init(name: String, person: UUID?, isGuess: Bool) {
        self.name = name
        self.person = person
        self.isGuess = isGuess
    }
}

/// A paragraph of a file's text, and who says it.
public struct Paragraph: Codable, Equatable, Sendable {
    public let start: Double
    public var speaker: Int?
    public let text: String
    /// The times after the first. Empty when one time is all, nil in text written before times were kept.
    public var marks: [TimeMark]?
    /// Nil in text written before these were kept.
    public var phrases: [Phrase]?

    public init(
        start: Double, speaker: Int?, text: String, marks: [TimeMark]? = [], phrases: [Phrase]? = nil
    ) {
        self.phrases = phrases
        self.marks = marks
        self.start = start
        self.speaker = speaker
        self.text = text
    }
}

public struct Person: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public var name: String
    public var prints: [VoicePrint]

    public init(id: UUID, name: String, prints: [VoicePrint]) {
        self.id = id
        self.name = name
        self.prints = prints
    }
}

public protocol SpeakerFinding: Sendable {
    func find(in url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> FoundSpeakers
    /// Nil under 10 s of voice.
    func voice(in url: URL, spans: [SpeakerSpan]) async throws -> VoiceNumbers?
}

public protocol PeopleStore: Sendable {
    func people() throws -> [Person]
    func save(_ p: Person) throws
    func forget(_ id: UUID) throws
    func forgetAll() throws
}
