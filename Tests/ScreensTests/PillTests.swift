import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct PillTests {
    nonisolated static let allStates: [PillState] = [
        .ready, .waitingForSound, .recording, .loadingModel, .transcribing, .pasted(words: 34),
        .message("No speech heard"),
    ]

    // MARK: Window

    @Test func pillNeverTakesKeyboardFocus() {
        let window = PillPanel(model: AppModel()).window
        #expect(!window.canBecomeKey)
        #expect(!window.canBecomeMain)
        #expect(window.styleMask.contains(.nonactivatingPanel))
    }

    @Test func pillJoinsAllSpacesAndFullScreenApps() {
        let window = PillPanel(model: AppModel()).window
        #expect(window.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(window.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(window.level >= .statusBar)
        #expect(!window.hidesOnDeactivate)
    }

    @Test func pillSitsInTheMiddleAtTheTopOrBottom() {
        // A second screen to the left of the main one.
        let area = CGRect(x: -2000, y: 100, width: 2000, height: 1000)
        let size = CGSize(width: 200, height: 38)
        let bottom = PillPanel.origin(size: size, in: area, placement: .bottom)
        let top = PillPanel.origin(size: size, in: area, placement: .top)
        #expect(bottom == CGPoint(x: -1100, y: 96))
        #expect(top == CGPoint(x: -1100, y: 1066))
    }

    // MARK: Clicking

    /// Every state, recording or not.
    @Test(arguments: allStates)
    func clickingThePillDoesNothing(state: PillState) {
        let model = AppModel()
        model.isRecording = true
        let pill = PillPanel(model: model)
        pill.show(state)
        // The click goes to the app below, so the pill has nothing that could act on it.
        #expect(pill.window.ignoresMouseEvents)
        pill.show(.hidden)
    }

    @Test func aRecordingThatStartsUnderTheSameMessageStaysUnclickable() async throws {
        let model = AppModel()
        let pill = PillPanel(model: model)
        model.pill = .message("No speech heard")
        await eventually { pill.window.isVisible }
        model.isRecording = true
        try await Task.sleep(for: .milliseconds(200))
        #expect(pill.window.ignoresMouseEvents)
        pill.show(.hidden)
    }

    // MARK: Movement

    @Test func thePillNeverTakesTheKeyboard() {
        let pill = PillPanel(model: AppModel())
        for state in [PillState.recording, .pasted(words: 3), .hidden] {
            pill.show(state)
            // Also while it springs in, widens or leaves.
            #expect(!pill.window.canBecomeKey)
            #expect(!pill.window.isKeyWindow)
            #expect(pill.window.ignoresMouseEvents)
        }
    }

    /// Shown, gone and shown again faster than any movement ends: it is there at once each time. Driven through
    /// the model, as the app does it, so the model's first value can't arrive in the middle.
    @Test func aFastDictationNeverWaitsForThePill() async throws {
        let model = AppModel()
        let pill = PillPanel(model: model)
        let layer = { pill.window.contentView?.layer }
        model.pill = .recording
        await eventually { pill.window.isVisible }
        #expect(layer()?.animation(forKey: PillMotion.enterKey) != nil)
        model.pill = .hidden
        await eventually { layer()?.animation(forKey: PillMotion.leaveKey) != nil }
        model.pill = .recording
        await eventually { pill.presenter.shown == .recording }
        #expect(pill.window.isVisible)
        #expect(pill.window.alphaValue == 1)
        #expect(layer()?.animation(forKey: PillMotion.leaveKey) == nil, "the old leaving must not hide the new pill")
        // Longer than the old leaving would have taken.
        try await Task.sleep(for: .milliseconds(400))
        #expect(pill.window.isVisible)
        #expect(pill.presenter.drawnState == .recording)
        model.pill = .hidden
        await eventually { layer()?.animation(forKey: PillMotion.leaveKey) != nil }
        // Said twice, it still leaves rather than vanishes.
        pill.show(.hidden)
        #expect(pill.window.isVisible)
        await eventually { !pill.window.isVisible }
        #expect(!pill.window.isVisible)
        #expect(pill.presenter.drawnState == .hidden)
    }

    /// A part of a point, as a 2x display measures. What is asked of the window is checked too: a 1x display would
    /// round a window up by itself and hide a fault.
    @Test func thePillsWindowIsNeverNarrowerThanItsWords() {
        let pill = PillPanel(model: AppModel())
        pill.resize(to: CGSize(width: 171.25, height: 39.25))
        #expect(pill.size == CGSize(width: 172, height: 40))
        #expect(pill.window.frame.size == CGSize(width: 172, height: 40))
        let meeting = MeetingPillPanel(library: Library(), actions: MeetingActions())
        meeting.resize(to: CGSize(width: 320.25, height: 45.25))
        #expect(meeting.size == CGSize(width: 321, height: 46))
        #expect(meeting.window.frame.size == CGSize(width: 321, height: 46))
    }

    /// What the content takes by itself, in a window of its own on the display the pill is on: a 2x display
    /// measures in half points. `size(of:)` has no window, so it always gives the 1x display's.
    static func needed(_ state: PillState, _ model: AppModel, beside pill: NSWindow) -> CGFloat {
        var width: CGFloat = 0
        let window = NSWindow(
            contentRect: CGRect(x: pill.frame.minX, y: pill.frame.minY, width: 600, height: PillView.height),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.animationBehavior = .none
        window.contentView = NSHostingView(
            rootView: PillView(state: state, model: model).padding(Floating.margin).onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                width = $0
            })
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        window.close()
        return width
    }

    @Test(arguments: [1, 9, 10, 34, 111, 1_000])
    func theWholePastedPillFits(words: Int) {
        let model = AppModel()
        let pill = PillPanel(model: model)
        // After a wider and a narrower one.
        for before in [PillState.ready, .loadingModel] {
            pill.show(before)
            pill.show(.pasted(words: words))
            pill.window.contentView?.layoutSubtreeIfNeeded()
            let needed = Self.needed(.pasted(words: words), model, beside: pill.window)
            #expect(needed > 100)
            #expect(pill.window.frame.width >= needed, "\(words)")
        }
        pill.show(.hidden)
    }

    @Test func withReduceMotionThePillOnlyFades() throws {
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 240, height: 80)
        PillMotion.enter(layer, at: .bottom, reduce: true)
        let parts = try #require((layer.animation(forKey: PillMotion.enterKey) as? CAAnimationGroup)?.animations)
        #expect(parts.compactMap { ($0 as? CABasicAnimation)?.keyPath } == ["opacity"])
        PillMotion.widen(layer, from: 100, reduce: true)
        #expect(layer.mask == nil)
        PillMotion.widen(layer, from: 100, reduce: false)
        #expect(layer.mask != nil)
    }

    // MARK: Following the model

    @Test func pillFollowsTheModel() async {
        let model = AppModel()
        let pill = PillPanel(model: model)
        #expect(!pill.window.isVisible)
        model.pill = .recording
        await eventually { pill.window.isVisible }
        #expect(pill.window.isVisible)
        #expect(pill.presenter.shown == .recording)
        model.pill = .hidden
        await eventually { !pill.window.isVisible }
        #expect(!pill.window.isVisible)
    }

    // MARK: "Transcribing" waits 0.25 s

    @Test func transcribingAppearsOnlyAfterTheDelay() async {
        #expect(PillPresenter.transcribingDelay == .milliseconds(250))
        let gate = Gate()
        let presenter = PillPresenter(delay: { await gate.wait() })
        presenter.receive(.recording)
        presenter.receive(.transcribing)
        await settle()
        // Recording has stopped, so the red dot is off, but the words are not there yet.
        #expect(presenter.shown == .waitingForSound)
        gate.open()
        await eventually { presenter.shown == .transcribing }
        #expect(presenter.shown == .transcribing)
    }

    @Test func aQuickResultSkipsTranscribing() async {
        let gate = Gate()
        let presenter = PillPresenter(delay: { await gate.wait() })
        presenter.receive(.recording)
        presenter.receive(.transcribing)
        presenter.receive(.pasted(words: 34))
        gate.open()
        await settle()
        #expect(presenter.shown == .pasted(words: 34))
    }

    @Test func aHiddenPillStaysHiddenUntilTheDelayPasses() async {
        let gate = Gate()
        let presenter = PillPresenter(delay: { await gate.wait() })
        presenter.receive(.transcribing)
        await settle()
        #expect(presenter.shown == .hidden)
        gate.open()
        await eventually { presenter.shown == .transcribing }
        #expect(presenter.shown == .transcribing)
    }

    // MARK: Words

    @Test func timerText() {
        #expect(PillText.timer(0) == "0:00")
        #expect(PillText.timer(65) == "1:05")
        #expect(PillText.timer(3_725) == "1:02:05")
        #expect(PillText.timer(59.9) == "0:59")
        #expect(PillText.timer(600) == "10:00")
    }

    @Test func pastedText() {
        #expect(PillText.label(.pasted(words: 1)) == "Pasted 1 word")
        #expect(PillText.label(.pasted(words: 34)) == "Pasted 34 words")
    }

    @Test func otherLabels() {
        #expect(PillText.label(.transcribing) == "Transcribing")
        #expect(PillText.label(.loadingModel) == "Loading model")
        #expect(PillText.label(.message("No speech heard")) == "No speech heard")
        #expect(PillText.label(.recording) == nil)
    }

    // MARK: Wave

    @Test func waveKeepsItsWidthAndPutsNewSoundOnTheRight() throws {
        #expect(Wave.heights([]).count == 24)
        #expect(Set(Wave.heights([])).count == 1)
        let one = Wave.heights([1])
        #expect(one.count == 24)
        #expect(try #require(one.last) > #require(one.first))
        #expect(Wave.heights(Array(repeating: 0.5, count: 40)).count == 24)
        #expect(Wave.heights([5]).last == Wave.heights([1]).last)
    }

    // MARK: Red dot

    @Test func redDotShowsOnlyWhileRecording() throws {
        let model = AppModel()
        model.elapsed = 13
        model.levels = Array(repeating: 0.6, count: 24)
        for scheme in [ColorScheme.light, .dark] {
            #expect(try redPixels(.recording, model, scheme) > 20)
            for state in Self.allStates where state != .recording {
                #expect(try redPixels(state, model, scheme) == 0, "\(state)")
            }
        }
    }

    func redPixels(_ state: PillState, _ model: AppModel, _ scheme: ColorScheme) throws -> Int {
        let image = try render(PillView(state: state, model: model).environment(\.colorScheme, scheme))
        #expect(image.pixelsWide > 60)
        return ScreensTests.redPixels(in: image).count
    }
}
