import AppKit
import Contracts
import Observation
import SwiftUI

/// The meeting's own pill: the time, both voices and Stop. It never takes the keyboard.
struct MeetingPillView: View {
    let live: LiveMeeting
    let actions: MeetingActions
    /// Nil: there is nothing to choose.
    var film: FilmState?
    var chooseFilm: () -> Void = {}
    /// Told where the film button is, so the list can stand by it.
    var filmButtonAt: (CGRect) -> Void = { _ in }
    /// The other side's voice on ink.
    static let theirs = Color(red: 0x45 / 255, green: 0xD3 / 255, blue: 0xA3 / 255)

    var body: some View {
        let notice = live.notice.map(MeetingText.notice)
        // A note starts under the red dot, at the same edge.
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 11) {
                if live.isRecording {
                    RecordingDot().accessibilityLabel("Recording a meeting")
                    Text(MeetingText.time(live.elapsed)).monospacedDigit().lineLimit(1).fixedSize()
                    Voice(levels: live.me, bars: 22).foregroundStyle(.white)
                    Voice(levels: live.them, bars: 18).foregroundStyle(Self.theirs)
                    // Without a choice to offer, pictures that are being kept are still said.
                    if let film { filmButton(film) } else if live.filming { filming }
                    Button("Stop") { actions.stop() }.buttonStyle(PillButtonStyle(stops: true)).fixedSize()
                } else if let notice {
                    Text(notice.words).fixedSize(horizontal: false, vertical: true)
                    button(notice.button)
                }
            }
            if live.isRecording, let notice {
                HStack(spacing: 10) {
                    Text(notice.words).font(.system(size: 13, weight: .regular))
                    button(notice.button)
                }
            }
            if live.isRecording, let black = film?.black {
                HStack(spacing: 10) {
                    Text(FilmWords.why(black)).font(.system(size: 13, weight: .regular))
                    Button("Choose", action: chooseFilm).buttonStyle(PillButtonStyle()).fixedSize()
                }
            }
        }
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(.white)
        .padding(.horizontal, 17)
        .padding(.vertical, 9)
        .frame(minHeight: 46)
        .background { RoundedRectangle(cornerRadius: 23).floating(.ink) }
        // A meeting that is over goes away when clicked. While one records, only the buttons do anything.
        .contentShape(.rect)
        .onTapGesture { if !live.isRecording { actions.dismissNotice() } }
        .clickable(!live.isRecording)
        .fixedSize()
    }

    /// Said for as long as pictures of the screen are being kept.
    private var filming: some View {
        HStack(spacing: 5) {
            Image(systemName: "display")
            Text("Filming screen")
        }
        .font(.system(size: 13))
        .lineLimit(1)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }

    /// What is filmed, and the way to change it.
    private func filmButton(_ film: FilmState) -> some View {
        Button(action: chooseFilm) {
            HStack(spacing: 6) {
                Image(systemName: FilmWords.icon(film)).accessibilityHidden(true)
                // An app's name can be long.
                Text(FilmWords.button(film, keeping: live.filming))
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: 220)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).opacity(0.75)
                    .accessibilityHidden(true)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(.capsule)
            .hoverFill(.white.opacity(0.24), resting: .white.opacity(0.11))
        }
        .buttonStyle(.bare)
        .fixedSize()
        .accessibilityHint("Chooses what is filmed")
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { filmButtonAt($0) }
    }

    @ViewBuilder private func button(_ button: MeetingText.Button?) -> some View {
        if let button {
            Button(button.title) { button.action(actions) }.buttonStyle(PillButtonStyle()).fixedSize()
        }
    }
}

struct PillButtonStyle: ButtonStyle {
    var stops = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(stops ? Color.white : .ink)
            .padding(.horizontal, 13)
            .padding(.vertical, 5)
            .hoverFill(stops ? .stopActive : .softFill, resting: stops ? .stop : .white)
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(.capsule)
            .clickable()
    }
}

/// One side's voice as it is heard, the newest at the right.
private struct Voice: View {
    let levels: [Float]
    let bars: Int

    var body: some View {
        let recent = levels.suffix(bars)
        let padded = Array(repeating: Float(0), count: bars - recent.count) + recent
        HStack(spacing: 2) {
            ForEach(Array(padded.enumerated()), id: \.offset) { _, level in
                Capsule().frame(width: 2.5, height: 2.5 + CGFloat(min(max(level, 0), 1)) * 19.5)
            }
        }
        .frame(height: 22)
        .accessibilityHidden(true)
    }
}

/// The floating window of the meeting pill, shown while the library has a meeting to tell about.
@MainActor public final class MeetingPillPanel {
    let window: NSPanel = MeetingPillWindow()
    private let library: Library
    private var placement = PillPlacement.bottom
    /// What the window is asked to be.
    private(set) var size = CGSize(width: 300, height: PillView.height)
    private var following: Task<Void, Never>?
    private var leaving: Task<Void, Never>?
    private let kept = Kept()
    /// The list of what can be filmed, and its window.
    let chooser: FilmChooser
    let list: FilmListPanel
    /// The film button, in the pill window's own points from its top left.
    private var filmButton = CGRect.zero
    /// Where the pill goes: the free area of the screen with the pointer. A test puts it far off every screen.
    var screenArea: @MainActor () -> CGRect? = {
        let pointer = NSEvent.mouseLocation
        return (NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main)?.visibleFrame
    }

    public init(library: Library, actions: MeetingActions, film: FilmActions = FilmActions()) {
        self.library = library
        let chooser = FilmChooser(actions: film)
        self.chooser = chooser
        list = FilmListPanel(chooser: chooser)
        let content = Content(
            library: library, kept: kept, actions: actions,
            toggleFilmList: { [weak self] in self?.toggleFilmList() },
            filmButtonAt: { [weak self] in self?.filmButton = $0 }
        ) { [weak self] in self?.resize(to: $0) }
        let hosting = FirstClickHostingView(rootView: content)
        hosting.sizingOptions = []
        window.contentView = hosting
        list.anchor = { [weak self] in self?.listAnchor() }
        list.clicked = { [weak self] in self?.clicked(at: $0) }
        // The list goes with what it was opened from.
        Task { [weak chooser, library] in
            for await canChoose in Observations({ library.live?.isRecording == true && library.film != nil }) {
                if !canChoose { chooser?.close() }
            }
        }
        Task { [weak self, library] in
            for await isShown in Observations({ library.live != nil }) {
                guard let self else { return }
                self.show(isShown)
            }
        }
    }

    func toggleFilmList() {
        if chooser.isOpen { chooser.close() } else { chooser.open() }
    }

    /// A mouse press while the list is open. On the list or on the pill it is theirs to answer.
    func clicked(at point: CGPoint) {
        if list.card.contains(point) || window.frame.insetBy(dx: Floating.margin, dy: Floating.margin).contains(point) {
            return
        }
        chooser.close()
    }

    /// Takes both windows away at once.
    func close() {
        chooser.close()
        following?.cancel()
        following = nil
        window.orderOut(nil)
    }

    /// Where the film button stands on the screen, with what the list needs to stand by it.
    private func listAnchor() -> (button: CGRect, pill: CGRect, area: CGRect, placement: PillPlacement)? {
        guard let area = screenArea() else { return nil }
        let button = CGRect(
            x: window.frame.minX + filmButton.minX, y: window.frame.maxY - filmButton.maxY,
            width: filmButton.width, height: filmButton.height)
        return (button, window.frame.insetBy(dx: Floating.margin, dy: Floating.margin), area, placement)
    }

    public func update(placement: PillPlacement) {
        self.placement = placement
        reposition()
    }

    private func show(_ isShown: Bool) {
        guard isShown else {
            following?.cancel()
            following = nil
            guard window.isVisible, leaving == nil else { return }
            PillMotion.leave(window.contentView?.layer, at: placement)
            leaving = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Motion.pillLeaveSeconds))
                guard !Task.isCancelled, let self else { return }
                self.leaving = nil
                self.window.orderOut(nil)
                self.kept.live = nil
                self.window.contentView?.layer?.removeAnimation(forKey: PillMotion.leaveKey)
            }
            return
        }
        // Told of every level. A pill that is already there follows its content's size by itself.
        guard !window.isVisible || leaving != nil else { return }
        leaving?.cancel()
        leaving = nil
        window.contentView?.layer?.removeAnimation(forKey: PillMotion.leaveKey)
        if let fitting = window.contentView?.fittingSize, fitting.width > 0 { size = fitting }
        reposition()
        window.orderFrontRegardless()
        PillMotion.enter(window.contentView?.layer, at: placement)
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
        let width = size.width
        size = newSize
        reposition()
        if window.isVisible, leaving == nil { PillMotion.widen(window.contentView?.layer, from: width) }
    }

    private func reposition() {
        guard let area = screenArea() else { return }
        let frame = CGRect(origin: Self.origin(size: size, in: area, placement: placement), size: size)
        guard frame != window.frame else { return }
        window.setFrame(frame, display: true)
        list.place()
    }

    /// One dictation pill's height further from the edge, so the two never overlap.
    static func origin(size: CGSize, in area: CGRect, placement: PillPlacement) -> CGPoint {
        let start = PillPanel.origin(size: size, in: area, placement: placement)
        let step = PillView.height + 8
        return CGPoint(x: start.x, y: start.y + (placement == .bottom ? step : -step))
    }

    /// The last meeting said, for the moment the pill takes to leave.
    @MainActor private final class Kept {
        var live: LiveMeeting?
    }

    private struct Content: View {
        let library: Library
        let kept: Kept
        let actions: MeetingActions
        let toggleFilmList: () -> Void
        let filmButtonAt: (CGRect) -> Void
        let onResize: (CGSize) -> Void

        var body: some View {
            if let live = library.live ?? kept.live {
                MeetingPillView(
                    live: live, actions: actions, film: library.film, chooseFilm: toggleFilmList,
                    filmButtonAt: filmButtonAt
                )
                    .padding(Floating.margin)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { onResize($0) }
                    .onChange(of: live, initial: true) { kept.live = live }
            }
        }
    }
}

private final class MeetingPillWindow: NSPanel {
    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 300, height: PillView.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Takes the first click, because the pill's window is never the active one.
final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
