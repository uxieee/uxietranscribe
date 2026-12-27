import Foundation
import Observation

// MARK: Settings

public enum ModelID: String, Codable, CaseIterable, Sendable { case ultra, phonon2, v3, v2, redux }
public enum RecordingMode: String, Codable, Sendable { case toggle, hold }
public enum PillPlacement: String, Codable, Sendable { case top, bottom }

public enum Shortcut: Codable, Equatable, Sendable {
    /// A lone modifier key: fn = 63, right Option = 61.
    case modifier(keyCode: UInt16)
    /// A function key, F1 to F20.
    case key(keyCode: UInt16)
    /// `modifiers` is a CGEventFlags raw value.
    case combo(keyCode: UInt16, modifiers: UInt64)
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var shortcut = Shortcut.modifier(keyCode: 63)
    public var mode = RecordingMode.toggle
    public var microphoneUID: String? = nil
    /// The chosen microphone's name, which finds it again after another USB port gave it another identifier.
    public var microphoneName: String? = nil
    public var cleanText = true
    public var restoreClipboard = true
    public var pillAlwaysVisible = false
    public var pillPlacement = PillPlacement.bottom
    public var openAtLogin = true
    public var model = ModelID.ultra
    public var recordScreen = false
    /// Show what is said on a film that is watched.
    public var subtitles = true
    /// Nil: meetings film the full screen.
    public var filmApp: FilmedApp?
    /// Say who is speaking in meetings and files.
    public var findSpeakers = false
    /// Recognise voices that were given a name.
    public var rememberVoices = true
    /// Ask GitHub once a day whether there is a newer version.
    public var checkForUpdates = true
    /// Show the time in front of each paragraph of a meeting's text, and of a file's.
    public var meetingTimes = true
    public var fileTimes = false
    /// Keep a copy of an added video or recording with its text.
    public var keepVideo = false

    public init() {}

    /// Each key is read on its own: a missing or unreadable one keeps its default and takes nothing else with it.
    public init(from decoder: any Decoder) throws {
        let saved = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, into value: inout T) {
            if let found = try? saved.decode(T.self, forKey: key) { value = found }
        }
        read(.shortcut, into: &shortcut)
        read(.mode, into: &mode)
        read(.microphoneUID, into: &microphoneUID)
        read(.microphoneName, into: &microphoneName)
        read(.cleanText, into: &cleanText)
        read(.restoreClipboard, into: &restoreClipboard)
        read(.pillAlwaysVisible, into: &pillAlwaysVisible)
        read(.pillPlacement, into: &pillPlacement)
        read(.openAtLogin, into: &openAtLogin)
        read(.model, into: &model)
        read(.recordScreen, into: &recordScreen)
        read(.subtitles, into: &subtitles)
        read(.filmApp, into: &filmApp)
        read(.findSpeakers, into: &findSpeakers)
        read(.rememberVoices, into: &rememberVoices)
        read(.checkForUpdates, into: &checkForUpdates)
        read(.meetingTimes, into: &meetingTimes)
        read(.fileTimes, into: &fileTimes)
        read(.keepVideo, into: &keepVideo)
    }
}

// MARK: Dictation

public enum PillState: Equatable, Sendable {
    case hidden, ready, waitingForSound, recording, loadingModel, transcribing
    case pasted(words: Int), message(String)
}

public struct Dictation: Sendable {
    public let id: UUID
    public let createdAt: Date
    public let seconds: Double
    public let words: Int
    public let text: String

    public init(id: UUID, createdAt: Date, seconds: Double, words: Int, text: String) {
        self.id = id
        self.createdAt = createdAt
        self.seconds = seconds
        self.words = words
        self.text = text
    }
}

public struct SpokenText: Equatable, Sendable {
    public let text: String
    public let hasGap: Bool

    public init(text: String, hasGap: Bool) {
        self.text = text
        self.hasGap = hasGap
    }
}

public enum SpeechOutcome: Equatable, Sendable { case text(SpokenText), quiet, failed }
public enum ModelStatus: Equatable, Sendable { case absent, downloading(Double), preparing, ready, failed(String) }
public enum PasteResult: Equatable, Sendable { case pasted, locked, noPermission }

/// What became of a pasted text. Nobody reading it leaves it on the clipboard, for a paste by hand, unless something
/// else was copied meanwhile.
public enum PasteOutcome: Equatable, Sendable {
    case read
    /// Read, but certainly not into a text field, so it was left on the clipboard too.
    case readAndLeft
    /// Nobody read it, and it was left on the clipboard.
    case leftOnClipboard
    /// Something else is on the clipboard now.
    case replaced
}

// MARK: What the modules provide to each other

public protocol SpeechSession: Actor {
    func append(_ samples: [Float])
    func finish() async -> SpeechOutcome
    func cancel()
}

public protocol SpeechEngine: Actor {
    func makeSession() -> any SpeechSession
    func isReady() -> Bool
}

@MainActor public protocol Recording: AnyObject {
    /// 16 kHz mono.
    var onSamples: (@Sendable ([Float]) -> Void)? { get set }
    var onInterrupted: (() -> Void)? { get set }
    /// Returns the name of the microphone in use.
    func start(microphoneUID: String?) throws -> String
    /// Starts again after the last microphone delivered nothing, with another one. Returns its name.
    func startAnother() throws -> String
    /// Returns after the last buffer.
    func stop() async
}

@MainActor public protocol Pasting: AnyObject {
    func prepare()
    func paste(_ text: String, restore: Bool) async -> PasteResult
    /// For the text that was just pasted: ask straight after `paste` returned `.pasted`.
    /// Answers as soon as an app has read it, or once none did in time.
    func outcome() async -> PasteOutcome
}

public protocol DictationStore: Sendable {
    func save(_ d: Dictation) throws
    func recent(_ limit: Int) throws -> [Dictation]
}

// MARK: What the screens show

public struct StatsReport: Sendable {
    public let wordsToday, wordsThisWeek, wordsTotal: Int
    public let secondsTotal: Double
    public let lastSevenDays: [(day: Date, dictations: Int, words: Int)]

    public init(
        wordsToday: Int, wordsThisWeek: Int, wordsTotal: Int, secondsTotal: Double,
        lastSevenDays: [(day: Date, dictations: Int, words: Int)]
    ) {
        self.wordsToday = wordsToday
        self.wordsThisWeek = wordsThisWeek
        self.wordsTotal = wordsTotal
        self.secondsTotal = secondsTotal
        self.lastSevenDays = lastSevenDays
    }

    public var wordsPerMinute: Int {
        secondsTotal > 0 ? Int((Double(wordsTotal) / secondsTotal * 60).rounded()) : 0
    }

    /// Typing the same words at 40 a minute, minus the time spent speaking. Never below 0.
    public var secondsSaved: Double {
        max(0, Double(wordsTotal) / 40 * 60 - secondsTotal)
    }
}

@MainActor @Observable public final class AppModel {
    public enum Problem: Equatable, Sendable { case microphone, keyAccess, modelMissing, secureInput }

    public var pill = PillState.hidden
    public var elapsed: TimeInterval = 0
    /// The last 24, each 0...1.
    public var levels: [Float] = []
    public var isRecording = false
    public var problem: Problem?
    public var recent: [Dictation] = []
    public var stats: StatsReport?
    /// "Using MacBook Pro Microphone", shown above the pill and never in it. Nil when there is nothing to say.
    public var microphoneNote: String?
    /// The newer version there is, "1.2", or nil.
    public var newVersion: String?
    /// Opens the page it can be downloaded from.
    @ObservationIgnored public var openNewVersion: @MainActor () -> Void = {}

    public init() {}
}
