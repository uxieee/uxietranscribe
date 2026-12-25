import AppKit
import Contracts
import Observation
import SwiftUI

/// The floating recorder pill. It never takes keyboard focus and stays visible over full-screen apps.
@MainActor public final class PillPanel {
    let window: NSPanel = PillWindow()
    let presenter = PillPresenter()
    /// The microphone's name, in a window of its own.
    let label = MicrophoneLabel()
    private var naming: Task<Void, Never>?
    private let model: AppModel
    private var placement = PillPlacement.bottom
    /// What the window is asked to be.
    private(set) var size = CGSize(width: 200, height: PillView.height)
    private var following: Task<Void, Never>?
    private var drawn = PillState.hidden
    /// Takes the window off the screen once the pill has left.
    private var leaving: Task<Void, Never>?

    public init(model: AppModel) {
        self.model = model
        let content = PillContent(presenter: presenter, model: model) { [weak self] in self?.resize(to: $0) }
        let hosting = NSHostingView(rootView: content)
        hosting.sizingOptions = []
        window.contentView = hosting
        window.contentView?.wantsLayer = true
        presenter.onChange = { [weak self] in self?.refresh() }
        // SwiftUI's first layout is slow. It happens now, not on the first key press.
        _ = Self.size(of: .recording, model: model)
        window.contentView?.layoutSubtreeIfNeeded()
        Task { [weak self, model] in
            for await state in Observations({ model.pill }) {
                guard let self else { return }
                self.show(state)
            }
        }
        naming = Task { [weak self, model] in
            for await _ in Observations({ model.microphoneNote }) {
                guard let self else { return }
                self.placeLabel()
            }
        }
    }

    /// Beside the pill while there is something to say.
    private func placeLabel() {
        let words = MicrophoneLabel.words(note: model.microphoneNote, pill: presenter.shown)
        let area = NSScreen.screens.first { $0.frame.intersects(window.frame) }?.visibleFrame ?? window.frame
        label.show(words, by: window.frame, placement: placement, in: area)
    }

    public func update(placement: PillPlacement) {
        self.placement = placement
        reposition()
    }

    func show(_ state: PillState) { presenter.receive(state) }

    static let fadeKey = "change"
    private static let fadeSeconds = 0.12

    /// What the pill needs for a state, known before SwiftUI draws it on screen.
    static func size(of state: PillState, model: AppModel) -> CGSize {
        NSHostingView(rootView: PillView(state: state, model: model).padding(Floating.margin)).fittingSize
    }

    /// New words fade in, readable from the first frame. The red dot changes at once.
    private func fadeIn(from old: PillState, to new: PillState) {
        guard let layer = window.contentView?.layer else { return }
        layer.removeAnimation(forKey: Self.fadeKey)
        // No label means the red dot or the grey one: those wait for nothing.
        guard old != .hidden, let words = PillText.label(new), words != PillText.label(old) else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.5
        fade.toValue = 1.0
        fade.duration = Self.fadeSeconds
        layer.add(fade, forKey: Self.fadeKey)
    }

    private func refresh() {
        // After the pill's window is where it belongs.
        defer { placeLabel() }
        if presenter.shown == .hidden {
            following?.cancel()
            following = nil
            // Said again while it leaves, it goes on leaving.
            guard drawn != .hidden else {
                if leaving == nil { window.orderOut(nil) }
                return
            }
            drawn = .hidden
            PillMotion.leave(window.contentView?.layer, at: placement)
            leaving = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Motion.pillLeaveSeconds))
                guard !Task.isCancelled, let self else { return }
                self.leaving = nil
                self.window.orderOut(nil)
                self.presenter.hasLeft()
                self.window.contentView?.layer?.removeAnimation(forKey: PillMotion.leaveKey)
            }
            return
        }
        leaving?.cancel()
        leaving = nil
        window.contentView?.layer?.removeAnimation(forKey: PillMotion.leaveKey)
        let width = window.frame.width
        reposition()
        // SwiftUI lays out now, which gives the window its size before it is shown, not a frame later.
        window.contentView?.layoutSubtreeIfNeeded()
        fadeIn(from: drawn, to: presenter.shown)
        let appears = drawn == .hidden
        drawn = presenter.shown
        window.orderFrontRegardless()
        if appears {
            PillMotion.enter(window.contentView?.layer, at: placement)
        } else {
            PillMotion.widen(window.contentView?.layer, from: width)
        }
        if following == nil {
            // Keeps the pill on the screen with the pointer.
            following = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled else { return }
                    self?.reposition()
                }
            }
        }
    }

    /// Whole points, rounded up: on a 2x display the size comes in halves, and the window would end up a point
    /// too narrow for its words.
    func resize(to proposed: CGSize) {
        let newSize = CGSize(width: proposed.width.rounded(.up), height: proposed.height.rounded(.up))
        guard newSize.width > 0, newSize != size else { return }
        size = newSize
        reposition()
    }

    private func reposition() {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main
        guard let area = screen?.visibleFrame else { return }
        let frame = CGRect(origin: Self.origin(size: size, in: area, placement: placement), size: size)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true)
        // It follows to the screen with the pointer.
        placeLabel()
    }

    static func origin(size: CGSize, in area: CGRect, placement: PillPlacement) -> CGPoint {
        // From the screen's edge to the capsule; the window goes on beyond it, for the shadow.
        let gap = 16 - Floating.margin
        return CGPoint(
            x: (area.midX - size.width / 2).rounded(),
            y: placement == .bottom ? area.minY + gap : area.maxY - gap - size.height)
    }
}

/// Decides what the pill shows. "Transcribing" waits a moment, so quick results don't flash it.
@MainActor @Observable final class PillPresenter {
    static let transcribingDelay = Duration.milliseconds(250)

    private(set) var shown = PillState.hidden
    /// What is drawn: what is shown, and while the pill leaves, what it last said.
    private(set) var drawnState = PillState.hidden
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private let delay: @Sendable () async -> Void
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(delay: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: transcribingDelay) }) {
        self.delay = delay
    }

    func receive(_ state: PillState) {
        pending?.cancel()
        pending = nil
        guard state == .transcribing, shown != .transcribing else { return set(state) }

        // Until then: the same pill with its red dot off, or whatever was there.
        set(shown == .recording ? .waitingForSound : shown)
        pending = Task { [weak self, delay] in
            await delay()
            guard !Task.isCancelled else { return }
            self?.set(.transcribing)
        }
    }

    private func set(_ state: PillState) {
        shown = state
        if state != .hidden { drawnState = state }
        onChange()
    }

    /// The pill is off the screen, so nothing in it has to be drawn any more.
    func hasLeft() {
        if shown == .hidden { drawnState = .hidden }
    }
}

private final class PillWindow: NSPanel {
    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: PillView.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        // Clicks reach the app below: the pill never stops or changes anything.
        ignoresMouseEvents = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct PillContent: View {
    let presenter: PillPresenter
    let model: AppModel
    let onResize: (CGSize) -> Void

    var body: some View {
        PillView(state: presenter.drawnState, model: model)
            .padding(Floating.margin)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onResize($0) }
    }
}
