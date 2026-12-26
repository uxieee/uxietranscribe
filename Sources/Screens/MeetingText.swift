import AVFoundation
import Contracts
import Observation
import SwiftUI

/// What the Meetings page, the pill and the panel ask the app to do.
public struct MeetingActions {
    public var start, stop, dismissNotice, openSoundSettings, openMicrophoneSettings, openScreenSettings: @MainActor () -> Void
    public var rename: @MainActor (UUID, String) -> Void
    public var again, delete, showInFinder: @MainActor (UUID) -> Void
    public var folder: @MainActor (UUID) -> URL
    /// Starts a meeting as `start` does, and says which one as soon as it is there. Nil: `start` is used.
    public var startHere: (@MainActor (_ made: @escaping @MainActor (UUID) -> Void) -> Void)?

    public init(
        start: @escaping @MainActor () -> Void = {}, stop: @escaping @MainActor () -> Void = {},
        dismissNotice: @escaping @MainActor () -> Void = {},
        openSoundSettings: @escaping @MainActor () -> Void = {},
        openMicrophoneSettings: @escaping @MainActor () -> Void = {},
        rename: @escaping @MainActor (UUID, String) -> Void = { _, _ in },
        again: @escaping @MainActor (UUID) -> Void = { _ in }, delete: @escaping @MainActor (UUID) -> Void = { _ in },
        showInFinder: @escaping @MainActor (UUID) -> Void = { _ in },
        folder: @escaping @MainActor (UUID) -> URL = { _ in URL(filePath: "/nowhere") },
        openScreenSettings: @escaping @MainActor () -> Void = {},
        startHere: (@MainActor (_ made: @escaping @MainActor (UUID) -> Void) -> Void)? = nil
    ) {
        self.start = start
        self.stop = stop
        self.dismissNotice = dismissNotice
        self.openSoundSettings = openSoundSettings
        self.openMicrophoneSettings = openMicrophoneSettings
        self.rename = rename
        self.again = again
        self.delete = delete
        self.showInFinder = showInFinder
        self.folder = folder
        self.openScreenSettings = openScreenSettings
        self.startHere = startHere
    }
}

/// The words for a meeting's states.
enum MeetingText {
    struct Button {
        let title: String
        let action: @MainActor (MeetingActions) -> Void
    }

    /// What the pill says, and what it offers.
    static func notice(_ notice: MeetingNotice) -> (words: String, button: Button?) {
        let sound = Button(title: "Open settings") { $0.openSoundSettings() }
        return switch notice {
        case .noSoundYet: ("No sound from the others yet", nil)
        case .blocked: ("macOS is blocking the Mac's sound", sound)
        case .noMicrophone:
            ("uxietranscribe can't use your microphone", Button(title: "Open settings") { $0.openMicrophoneSettings() })
        case .nothingToRecord: ("Nothing can be recorded", sound)
        case .lost(.me): ("Your microphone stopped", nil)
        case .lost(.them): ("The Mac's sound stopped", nil)
        case .voiceLeftOut: ("Your voice is left out", nil)
        case .stopped(let reason):
            (["Meeting stopped", because(reason)].compactMap(\.self).joined(separator: " "), Button(title: "Record again") { $0.start() })
        case .lowDisk: ("Less than 2 GB is free", nil)
        case .cannotSave(.me): ("Your voice can't be saved", nil)
        case .cannotSave(.them): ("The others can't be saved", nil)
        case .noPicture(refused: true):
            ("No video: macOS isn't allowing it", Button(title: "Open settings") { $0.openScreenSettings() })
        case .noPicture(refused: false): ("No video: the screen can't be filmed", nil)
        }
    }

    static func why(_ reason: StopReason?) -> String? { because(reason).map { "Stopped \($0)." } }

    /// Nil when it was stopped by hand: that needs no telling.
    private static func because(_ reason: StopReason?) -> String? {
        let words: String? =
            switch reason {
            case .user, nil: nil
            case .sleep: "the Mac went to sleep"
            case .diskFull: "less than 2 GB was free"
            case .quit: "the app quit"
            case .silence: "nobody spoke for 15 minutes"
            case .crash: "the app closed unexpectedly"
            case .writeFailed: "it couldn't be saved"
            }
        return words.map { "because \($0)" }
    }

    static func missing(_ sides: Set<Side>) -> String? {
        if sides.isSuperset(of: [.me, .them]) { return "No sound was recorded" }
        if sides.contains(.them) { return "Only your voice" }
        return sides.contains(.me) ? "Only their voices" : nil
    }

    /// The same as a whole sentence, for the meeting's page.
    static func missingLine(_ sides: Set<Side>) -> String? {
        missing(sides).map { sides == [.them] ? "\($0) was recorded." : sides == [.me] ? "\($0) were recorded." : "\($0)." }
    }

    static func time(_ seconds: Double) -> String {
        let whole = Int(seconds)
        let (hours, minutes, rest) = (whole / 3_600, whole / 60 % 60, whole % 60)
        let tail = String(format: "%02d", rest)
        return hours > 0 ? "\(hours):\(String(format: "%02d", minutes)):\(tail)" : "\(minutes):\(tail)"
    }
}
