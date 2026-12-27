import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct MeetingPillTests {
    static func live(_ notice: MeetingNotice? = nil, recording: Bool = true) -> LiveMeeting {
        LiveMeeting(
            isRecording: recording, elapsed: 1_448, me: (0..<24).map { $0 % 8 < 4 ? 0.7 : 0 },
            them: (0..<24).map { $0 % 8 < 4 ? 0 : 0.7 }, notice: notice)
    }

    @Test func itNeverTakesTheKeyboard() {
        let window = MeetingPillPanel(library: Library(), actions: MeetingActions()).window
        #expect(!window.canBecomeKey)
        #expect(!window.canBecomeMain)
        #expect(window.styleMask.contains(.nonactivatingPanel))
        #expect(window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @Test func itShowsOnlyWhileThereIsSomethingToSay() async {
        let library = Library()
        let pill = MeetingPillPanel(library: library, actions: MeetingActions())
        // Far off every screen: it would otherwise show on the one with the pointer.
        pill.screenArea = { FilmTests.farAway }
        #expect(!pill.window.isVisible)
        library.live = Self.live()
        await eventually { pill.window.isVisible }
        #expect(pill.window.isVisible)
        library.live = nil
        await eventually { !pill.window.isVisible }
        #expect(!pill.window.isVisible)
    }

    /// While recording, a click anywhere else on the pill does nothing.
    @Test func onlyStopTakesClicks() async throws {
        var calls: [String] = []
        let actions = MeetingActions(stop: { calls.append("stop") }, dismissNotice: { calls.append("dismiss") })
        let drawn = Drawn(MeetingPillView(live: Self.live(), actions: actions), width: 420, height: 60)
        defer { drawn.close() }
        try await drawn.read()
        try drawn.click("24:08")
        try await Task.sleep(for: .milliseconds(200))
        #expect(calls == [])
        try drawn.click("Stop")
        await eventually { !calls.isEmpty }
        #expect(calls == ["stop"])
    }

    /// A meeting that stopped by itself stays until it is clicked.
    @Test func aStoppedMeetingGoesWhenClickedOrRecordsAgain() async throws {
        var calls: [String] = []
        let actions = MeetingActions(start: { calls.append("start") }, dismissNotice: { calls.append("dismiss") })
        let drawn = Drawn(
            MeetingPillView(live: Self.live(.stopped(.sleep), recording: false), actions: actions), width: 520, height: 80)
        defer { drawn.close() }
        try await drawn.read()
        try drawn.click("Meeting stopped")
        await eventually { !calls.isEmpty }
        #expect(calls == ["dismiss"])
        try drawn.click("Record again")
        await eventually { calls.count > 1 }
        #expect(calls == ["dismiss", "start"])
    }

    @Test(arguments: [true, false]) func thePillSaysWhenTheScreenIsFilmed(filming: Bool) async throws {
        var live = Self.live()
        live.filming = filming
        let drawn = Drawn(MeetingPillView(live: live, actions: MeetingActions()), width: 520, height: 60)
        defer { drawn.close() }
        try await drawn.read()
        #expect(drawn.shows("Filming screen") == filming, "\(drawn.lines.map(\.text))")
        #expect(drawn.shows("Stop"))
    }

    @Test func aRefusedPictureOpensTheScreenSettings() async throws {
        var opened = 0
        let drawn = Drawn(
            MeetingPillView(
                live: Self.live(.noPicture(refused: true)), actions: MeetingActions(openScreenSettings: { opened += 1 })),
            width: 560, height: 90)
        defer { drawn.close() }
        try await drawn.read()
        try drawn.click("Open settings")
        await eventually { opened == 1 }
        #expect(opened == 1)
    }

    @Test(arguments: [true, false]) func bothPillsNeverOverlap(top: Bool) {
        let area = CGRect(x: -2000, y: 100, width: 2000, height: 1000)
        let placement: PillPlacement = top ? .top : .bottom
        // The windows overlap in the room round them, for the shadows; what is seen must not.
        func window(_ width: CGFloat, _ height: CGFloat) -> CGSize {
            CGSize(width: width + 2 * Floating.margin, height: height + 2 * Floating.margin)
        }
        func seen(_ origin: CGPoint, _ size: CGSize) -> CGRect {
            CGRect(origin: origin, size: size).insetBy(dx: Floating.margin, dy: Floating.margin)
        }
        let small = window(240, PillView.height)
        let dictation = seen(PillPanel.origin(size: small, in: area, placement: placement), small)
        for height in [PillView.height, 70] as [CGFloat] {
            let size = window(320, height)
            let meeting = seen(MeetingPillPanel.origin(size: size, in: area, placement: placement), size)
            #expect(!meeting.intersects(dictation))
            #expect(area.contains(meeting))
            #expect(meeting.midX == dictation.midX)
        }
    }

    @Test func myVoiceGoesUpTheirsDown() throws {
        let height: CGFloat = 26
        let bars = TwoVoices.bars(me: [1, 0], them: [0, 1], width: 10, height: height)
        let me = try #require(bars.first { $0.side == .me && $0.rect.height > 2 })
        let them = try #require(bars.first { $0.side == .them && $0.rect.height > 2 })
        #expect(me.rect.maxY <= height / 2)
        #expect(them.rect.minY >= height / 2)
    }

    @Test(arguments: [
        (MeetingNotice.noSoundYet, "No sound from the others yet", nil),
        (.blocked, "macOS is blocking the Mac's sound", "Open settings"),
        (.noMicrophone, "uxietranscribe can't use your microphone", "Open settings"),
        (.nothingToRecord, "Nothing can be recorded", "Open settings"),
        (.lost(.me), "Your microphone stopped", nil),
        (.lost(.them), "The Mac's sound stopped", nil),
        (.voiceLeftOut, "Your voice is left out", nil),
        (.stopped(.diskFull), "Meeting stopped", "Record again"),
        (.lowDisk, "Less than 2 GB is free", nil),
        (.cannotSave(.me), "Your voice can't be saved", nil),
        (.cannotSave(.them), "The others can't be saved", nil),
        (.noPicture(refused: true), "No video: macOS isn't allowing it", "Open settings"),
        (.noPicture(refused: false), "No video: the screen can't be filmed", nil),
    ] as [(MeetingNotice, String, String?)])
    func everyNoticeHasItsWords(notice: MeetingNotice, words: String, button: String?) async throws {
        #expect(MeetingText.notice(notice).words.hasPrefix(words))
        #expect(MeetingText.notice(notice).button?.title == button)
        let recording: Bool
        switch notice {
        case .stopped, .nothingToRecord, .lowDisk: recording = false
        default: recording = true
        }
        let drawn = Drawn(
            MeetingPillView(live: Self.live(notice, recording: recording), actions: MeetingActions()),
            width: 560, height: 90)
        defer { drawn.close() }
        try await drawn.read()
        #expect(drawn.shows(words), "\(drawn.lines.map(\.text))")
        if let button { #expect(drawn.shows(button)) }
        #expect(drawn.shows("Stop meeting") == false)
    }
}
