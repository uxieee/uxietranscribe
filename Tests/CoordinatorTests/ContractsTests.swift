import Contracts
import Foundation
import Testing

@Suite struct ContractsTests {
    private func report(words: Int, seconds: Double) -> StatsReport {
        StatsReport(wordsToday: 0, wordsThisWeek: 0, wordsTotal: words, secondsTotal: seconds, lastSevenDays: [])
    }

    @Test func settingsDefaults() {
        let s = AppSettings()
        #expect(s.shortcut == .modifier(keyCode: 63))
        #expect(s.mode == .toggle)
        #expect(s.microphoneUID == nil)
        #expect(s.cleanText)
        #expect(s.restoreClipboard)
        #expect(!s.pillAlwaysVisible)
        #expect(s.pillPlacement == .bottom)
        #expect(s.openAtLogin)
        #expect(s.model == .ultra)
    }

    @Test func settingsSurviveSavingAndLoading() throws {
        for shortcut in [Shortcut.modifier(keyCode: 61), .key(keyCode: 96), .combo(keyCode: 49, modifiers: 0x40000)] {
            var s = AppSettings()
            s.shortcut = shortcut
            s.microphoneUID = "mic"
            let loaded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
            #expect(loaded == s)
        }
    }

    @Test func wordsPerMinute() {
        #expect(report(words: 300, seconds: 120).wordsPerMinute == 150)
        #expect(report(words: 0, seconds: 0).wordsPerMinute == 0)
    }

    @Test func secondsSavedIsTypingAtFortyWordsAMinuteMinusSpeaking() {
        #expect(report(words: 400, seconds: 200).secondsSaved == 400)
        #expect(report(words: 10, seconds: 60).secondsSaved == 0)
    }

    @MainActor @Test func modelStartsIdle() {
        let m = AppModel()
        #expect(m.pill == .hidden)
        #expect(!m.isRecording)
        #expect(m.problem == nil)
        #expect(m.recent.isEmpty)
        #expect(m.stats == nil)
    }

    /// Settings as the version before meetings saved them: every key it had, and no `recordScreen`.
    private func old(model: String) -> Data {
        Data(
            """
            {"shortcut":{"modifier":{"keyCode":61}},"mode":"hold","microphoneUID":"usb","cleanText":false,
             "restoreClipboard":false,"pillAlwaysVisible":true,"pillPlacement":"top","openAtLogin":false,
             "model":"\(model)"}
            """.utf8)
    }

    /// What every key of `old` should read as.
    private var kept: AppSettings {
        var s = AppSettings()
        s.shortcut = .modifier(keyCode: 61)
        s.mode = .hold
        s.microphoneUID = "usb"
        s.cleanText = false
        s.restoreClipboard = false
        s.pillAlwaysVisible = true
        s.pillPlacement = .top
        s.openAtLogin = false
        return s
    }

    @Test func oldSettingsSurviveANewKey() throws {
        var expected = kept
        expected.model = .v3
        let settings = try JSONDecoder().decode(AppSettings.self, from: old(model: "v3"))
        #expect(settings == expected)
        #expect(!settings.recordScreen)
        #expect(settings.microphoneName == nil)
    }

    @Test func anUnknownValueLosesOnlyItself() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: old(model: "gone"))
        #expect(settings == kept)
        #expect(settings.model == .ultra)
    }

    /// `UXIE_SETTINGS=<json of the installed settings>`, writes what this build reads to `<that>.read`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["UXIE_SETTINGS"] != nil))
    func theInstalledSettingsAreRead() throws {
        let path = try #require(ProcessInfo.processInfo.environment["UXIE_SETTINGS"])
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: URL(filePath: path)))
        try JSONEncoder().encode(settings).write(to: URL(filePath: path + ".read"))
    }

    @Test func aFileShowsItsGivenNameElseItsOwn() {
        var file = FileText(
            id: UUID(), url: URL(filePath: "/made-up/talk.mp4"), addedAt: Date(), state: .done, text: "")
        #expect(file.title == "talk.mp4")
        file.name = "Monday"
        #expect(file.title == "Monday")
    }

    private func meeting() -> Meeting {
        Meeting(
            id: UUID(), name: "Monday", startedAt: Date(timeIntervalSinceReferenceDate: 700_000_000), seconds: 60,
            hasVideo: false, missing: [], stopReason: .user, state: .done,
            turns: [Turn(side: .them, start: 1, text: "Hello", speaker: 1)], peaksMe: [], peaksThem: [], leftOut: [],
            triedByItself: false, speakers: [1: SpeakerName(name: "Ana", person: UUID(), isGuess: true)],
            spans: [SpeakerSpan(speaker: 1, start: 0, end: 4)])
    }

    /// Saved before there were speakers: a meeting's JSON without them, and a file made the old way.
    @Test func olderMeetingsAndFilesOpen() throws {
        var written = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(meeting())) as? [String: Any])
        written["speakers"] = nil
        written["spans"] = nil
        var turns = try #require(written["turns"] as? [[String: Any]])
        turns[0]["speaker"] = nil
        written["turns"] = turns
        let old = try JSONDecoder().decode(Meeting.self, from: JSONSerialization.data(withJSONObject: written))
        #expect(old.speakers.isEmpty && old.spans.isEmpty)
        #expect(old.turns == [Turn(side: .them, start: 1, text: "Hello")])
        #expect(old.name == "Monday" && old.seconds == 60)

        let file = FileText(id: UUID(), url: URL(filePath: "/made-up/talk.mp4"), addedAt: Date(), state: .done, text: "Hi")
        #expect(file.speakers.isEmpty && file.spans.isEmpty && file.paragraphs.isEmpty)
    }

    /// Fingerprints go to the People file only. A recording says who spoke when, never what they sound like.
    @Test func aSavedMeetingHasNoVoiceNumbers() throws {
        let saved = meeting()
        let data = try JSONEncoder().encode(saved)
        #expect(try JSONDecoder().decode(Meeting.self, from: data) == saved)
        let written = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let names = try #require(written["speakers"] as? [String: [String: Any]])
        #expect(Set(names["1"].map { Array($0.keys) } ?? []) == ["name", "person", "isGuess"])
        let spans = try #require(written["spans"] as? [[String: Any]])
        #expect(Set(spans[0].keys) == ["speaker", "start", "end"])
        // The types that hold the numbers can't be written by accident: the one in memory isn't Codable.
        #expect(!(VoiceNumbers.self is any Encodable.Type))
    }

    @Test func oldSettingsSurvive() throws {
        let old = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(AppSettings()))
        #expect(!old.findSpeakers && old.rememberVoices)
        var chosen = AppSettings()
        chosen.findSpeakers = true
        chosen.rememberVoices = false
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(chosen))
        #expect(back == chosen)
        let bare = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"cleanText":false}"#.utf8))
        #expect(!bare.cleanText && !bare.findSpeakers && bare.rememberVoices)
    }

    @Test func checkingForUpdatesIsOnUntilSwitchedOff() throws {
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).checkForUpdates)
        var off = AppSettings()
        off.checkForUpdates = false
        #expect(try !JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(off)).checkForUpdates)
    }

    @Test func timesAreOnForMeetingsAndOffForFilesUntilSwitched() throws {
        let new = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(new.meetingTimes && !new.fileTimes)
        // No copy of anyone's video until it is asked for.
        #expect(!new.keepVideo)
        var switched = AppSettings()
        switched.meetingTimes = false
        switched.fileTimes = true
        switched.keepVideo = true
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(switched))
        #expect(!back.meetingTimes && back.fileTimes && back.keepVideo)
        // One that can't be read loses only itself.
        let odd = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"meetingTimes":7,"fileTimes":true}"#.utf8))
        #expect(odd.meetingTimes && odd.fileTimes)
    }

    @Test func settingsComeBackAsTheyWereSaved() throws {
        var saved = kept
        saved.model = .phonon2
        saved.recordScreen = true
        saved.filmApp = FilmedApp(id: "made.up.notes", name: "Notes")
        saved.subtitles = false
        saved.microphoneName = "Desk Microphone"
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(saved)) == saved)
    }

    @Test func aWindowsTitleDoesNotComeOutWhenItIsPrinted() {
        let window = FilmWindow(id: 7, title: "Made-up salary sheet")
        let list = Filmable(apps: [FilmApp(id: 1, name: "Notes", windows: [window])], chosen: .window(7))
        for printed in ["\(window)", String(reflecting: window), "\(list)", String(reflecting: list)] {
            #expect(!printed.contains("salary"))
        }
    }

    @Test func subtitlesAreOnUntilSwitchedOff() throws {
        #expect(AppSettings().subtitles)
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).subtitles)
    }

    @Test func finerTimesAreSavedInsideTurnsAndParagraphs() throws {
        let phrases = [Phrase(word: 0, start: 1.5, end: 2.75), Phrase(word: 2, start: 3, end: 4.25)]
        let turn = Turn(side: .me, start: 1.5, text: "one two three four", phrases: phrases)
        let paragraph = Paragraph(start: 1.5, speaker: nil, text: "one two three four", phrases: phrases)
        #expect(try JSONDecoder().decode(Turn.self, from: JSONEncoder().encode(turn)).phrases == phrases)
        #expect(try JSONDecoder().decode(Paragraph.self, from: JSONEncoder().encode(paragraph)).phrases == phrases)
    }

    @Test func textWithoutFinerTimesIsSavedAndOpenedAsBefore() throws {
        let turn = try JSONDecoder().decode(Turn.self, from: Data(#"{"side":"me","start":1,"text":"hi"}"#.utf8))
        let paragraph = try JSONDecoder().decode(Paragraph.self, from: Data(#"{"start":1,"text":"hi"}"#.utf8))
        #expect(turn.phrases == nil)
        #expect(paragraph.phrases == nil)
        for saved in [try JSONEncoder().encode(turn), try JSONEncoder().encode(paragraph)] {
            #expect(!String(decoding: saved, as: UTF8.self).contains("phrases"))
        }
    }
}
