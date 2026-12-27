import AppKit
import SwiftUI

/// In full screen: whether the controls and the pointer are gone because nothing moves.
@MainActor @Observable final class FilmStillness {
    private(set) var isHidden = false
    /// Goes up at each move, and the wait starts over.
    private(set) var stirs = 0
    var isOnControls = false {
        didSet { if oldValue, !isOnControls { stir() } }
    }
    /// What in the bar has the keyboard, with its ring.
    enum Keyboard { case nowhere, line, button }
    var keyboard = Keyboard.nowhere {
        didSet { if oldValue != keyboard { stir() } }
    }
    @ObservationIgnored private var pointer: CGPoint?
    @ObservationIgnored private let after: Duration
    @ObservationIgnored private let hidePointer: () -> Void

    init(
        after: Duration = .seconds(Stillness.after),
        hidePointer: @escaping () -> Void = { if NSApp.isActive { NSCursor.setHiddenUntilMouseMoves(true) } }
    ) {
        self.after = after
        self.hidePointer = hidePointer
    }

    /// Nil: the pointer left for the other display.
    func pointer(at point: CGPoint?) {
        guard point != pointer else { return }
        pointer = point
        if point != nil { stir() }
    }

    func stir() {
        isHidden = false
        stirs += 1
    }

    func wait() async {
        guard (try? await Task.sleep(for: after)) != nil,
            Stillness.hides(still: Stillness.after, isOnControls: isOnControls || keyboard != .nowhere)
        else { return }
        isHidden = true
        // Never the pointer on the other display.
        if pointer != nil { hidePointer() }
    }
}

/// The film over the whole screen: the picture on black, what is said, and a bar with the controls.
struct FullScreenFilm: View {
    /// The film as it is now; nil once it is gone: deleted, or no longer the one the player holds.
    let film: () -> Watching?
    let exit: () -> Void
    let stillness: FilmStillness
    @State private var clicks = FilmClicks()
    @State private var saysHow = false
    @FocusState private var focused: Control?
    @Environment(KeyRing.self) private var ring: KeyRing?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// What Tab goes through, in this order.
    private enum Control { case play, line, subtitles, exit }

    private static let barHeight: CGFloat = 68
    private static let barFoot: CGFloat = 28
    private static let gap: CGFloat = 18

    /// Space plays and pauses, the arrows go five seconds. By the key's code. False leaves the key to macOS, which
    /// with Space presses the button that has the keyboard.
    static func press(_ key: UInt16, _ watching: Watching, keyboard: FilmStillness.Keyboard = .nowhere) -> Bool {
        if key == 49, keyboard == .button { return false }
        switch key {
        case 49: watching.play()
        case 123: watching.jump(watching.player.time - 5)
        case 124: watching.jump(watching.player.time + 5)
        default: return false
        }
        return true
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if let watching = film() {
                Picture(player: watching.player.player)
                    .overlay {
                        // A double click goes back, as it came.
                        FilmButton(isPlaying: watching.player.isPlaying) {
                            clicks.click(
                                FilmClicks.count(of: NSApp.currentEvent), isPlaying: watching.player.isPlaying,
                                time: watching.player.time, play: watching.play, seek: watching.jump, enter: exit)
                        }
                        // Not among what Tab goes through: Space plays and pauses without it.
                        .focusable(false)
                    }
                SubtitleBox(said: saysHow ? [SaysHow.words] : watching.said, size: 26)
                    .padding(.bottom, stillness.isHidden ? 40 : Self.barFoot + Self.barHeight + Self.gap)
                bar(watching)
                    // All but unseen rather than gone, so that the keyboard and VoiceOver still find it.
                    .opacity(stillness.isHidden ? 0.001 : 1)
                    .animation(Motion.when(reduceMotion, Motion.row), value: stillness.isHidden)
                    .padding(.bottom, Self.barFoot)
            }
        }
        .ignoresSafeArea()
        .onContinuousHover { phase in
            if case .active(let point) = phase { stillness.pointer(at: point) } else { stillness.pointer(at: nil) }
        }
        .task(id: stillness.stirs) { await stillness.wait() }
        .modifier(SaysHow(isSaid: $saysHow))
        .onChange(of: film() == nil, initial: true) { _, isGone in if isGone { exit() } }
        // After a click nothing has the keyboard: Space plays again, not a button nobody sees marked.
        .onChange(of: ring?.shows == true) { _, shows in if !shows { focused = nil } }
        .onChange(of: keyboard) { _, now in stillness.keyboard = now }
    }

    /// A button nobody sees marked has no keyboard: without the ring Space plays.
    private var keyboard: FilmStillness.Keyboard {
        guard ring?.shows == true, let focused else { return .nowhere }
        return focused == .line ? .line : .button
    }

    private func bar(_ watching: Watching) -> some View {
        HStack(spacing: 16) {
            Button { watching.play() } label: {
                Image(systemName: watching.player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.ink)
                    .frame(width: 40, height: 40)
                    .hoverFill(.sky, resting: .white, in: Circle())
            }
            .buttonStyle(.bare)
            .focused($focused, equals: .play)
            .accessibilityLabel(watching.player.isPlaying ? "Pause" : "Play")
            time(watching.player.time)
            SeekLine(
                player: watching.player, me: watching.me, them: watching.them, spans: watching.spans,
                names: watching.names, seconds: watching.seconds,
                jump: { watching.jump($0 * (watching.player.length > 0 ? watching.player.length : watching.seconds)) },
                showsSpeech: !watching.isFile, onDark: true)
                .focused($focused, equals: .line)
            time(watching.player.length > 0 ? watching.player.length : watching.seconds)
            button(watching.subtitlesIcon, watching.subtitlesName) {
                if watching.subtitles == nil { saysHow = true } else { watching.toggleSubtitles() }
            }
            .focused($focused, equals: .subtitles)
            button("arrow.down.right.and.arrow.up.left", "Exit full screen", press: exit)
                .focused($focused, equals: .exit)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(maxWidth: 900)
        .frame(height: Self.barHeight)
        .background { Capsule().floating(.ink) }
        .contentShape(.capsule)
        .onHover { stillness.isOnControls = $0 }
        .padding(.horizontal, 24)
    }

    private func time(_ seconds: Double) -> some View {
        Text(MeetingText.time(seconds)).font(.number(14, .regular)).fixedSize()
    }

    private func button(_ icon: String, _ name: String, press: @escaping () -> Void) -> some View {
        Button(action: press) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 36, height: 36)
                .hoverFill(.white.opacity(0.22), in: Circle())
                .contentShape(.circle)
        }
        .buttonStyle(.bare)
        .accessibilityLabel(name)
        .help(name)
    }
}
