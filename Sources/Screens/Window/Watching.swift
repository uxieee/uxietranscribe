import AppKit
import Contracts
import Speech
import SwiftUI

/// A film that can be watched, on a page and in full screen: what either page hands to both.
@MainActor struct Watching {
    let player: MeetingPlayer
    /// Nil: the text has no finer times, so there is nothing to show at its moment.
    let subtitles: [Subtitle]?
    let names: [Int: SpeakerName]
    let isFile: Bool
    let showsSubtitles: Bool
    let toggleSubtitles: () -> Void
    let play: () -> Void
    let jump: (Double) -> Void
    /// Goes to full screen.
    let enter: () -> Void
    /// Who spoke when, for the line in full screen. Empty for a file, where nobody is told apart.
    var me: [Float] = []
    var them: [Float] = []
    var spans: [SpeakerSpan] = []
    /// The text's own length, until the player has said the film's.
    var seconds = 0.0

    /// What the subtitles button is called, and drawn as.
    var subtitlesName: String {
        subtitles == nil ? "Subtitles need Transcribe again" : showsSubtitles ? "Subtitles off" : "Subtitles on"
    }
    var subtitlesIcon: String { subtitles != nil && showsSubtitles ? "captions.bubble.fill" : "captions.bubble" }

    var said: [SubtitleText] {
        guard showsSubtitles, let subtitles else { return [] }
        return SubtitleText.now(subtitles, at: player.time, names: names, isFile: isFile)
    }
}

/// A press on the subtitles button of a text without finer times says how to get them, for a moment.
struct SaysHow: ViewModifier {
    static let words = SubtitleText(name: nil, colour: .white, words: "Transcribe again to get subtitles")

    @Binding var isSaid: Bool

    func body(content: Content) -> some View {
        content.task(id: isSaid) {
            guard isSaid else { return }
            try? await Task.sleep(for: .seconds(4))
            isSaid = false
        }
    }
}

/// How tall the film stands on a page: as drawn wherever three lines of text still show under it.
enum FilmHeight {
    static let drawn: CGFloat = 262
    /// In a small window.
    static let least: CGFloat = 150
    private static let threeLines: CGFloat = 160

    /// The least it may be, where film and text have `room` between them and `besides` is taken by what stands
    /// with the film.
    static func lowest(room: CGFloat, besides: CGFloat) -> CGFloat {
        room >= drawn + besides + threeLines ? drawn : least
    }
}

/// What a page's film and the text under it have between them. An object, since the card that reads it is built
/// inside another view, where the page's own state is read as it was.
@MainActor @Observable final class FilmRoom {
    var height: CGFloat = 0
}

/// A click on the film plays and pauses; a double click goes to full screen.
struct FilmClicks {
    /// How the film stood at a first click on it, until its double click is done.
    private var first: (wasPlaying: Bool, place: Double)?

    /// What was remembered goes as full screen comes or goes: the next press is on another film.
    mutating func forget() { first = nil }

    /// The clicks of a press. The keyboard and VoiceOver press too, and macOS ends an app that asks their events for
    /// a click count.
    static func count(of event: NSEvent?) -> Int {
        guard let event, event.type == .leftMouseUp || event.type == .leftMouseDown else { return 1 }
        return event.clickCount
    }

    /// A double click leaves playing or paused, and the place, as they were before its first click: that click moves a
    /// film on while it waits for the second, and starts one that has ended over.
    mutating func click(
        _ count: Int, isPlaying: Bool, time: Double, play: () -> Void, seek: (Double) -> Void, enter: () -> Void
    ) {
        switch count {
        case ...1:
            first = (isPlaying, time)
            play()
        case 2:
            // Its first click was elsewhere, on a button that opened or left full screen: nothing.
            guard let first else { return }
            self.first = nil
            if isPlaying != first.wasPlaying { play() }
            seek(first.place)
            enter()
        default: break
        }
    }
}

/// In full screen the controls and the pointer go while nothing moves.
enum Stillness {
    static let after = 2.5

    static func hides(still: Double, isOnControls: Bool) -> Bool { still >= after && !isOnControls }
}

/// What is being said, at the foot of the picture: a dark box for each line, the speaker's name first.
struct SubtitleBox: View {
    /// How much of the picture the box hides.
    static let opacity = 0.86

    let said: [SubtitleText]
    let size: CGFloat

    var body: some View {
        VStack(spacing: size * 0.18) {
            ForEach(Array(said.enumerated()), id: \.offset) { _, line in
                (Text(line.name.map { $0 + "  " } ?? "").font(.system(size: size, weight: .semibold))
                    .foregroundStyle(line.colour)
                    + Text(line.words).font(.system(size: size, weight: .medium)).foregroundStyle(.white))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, size * 0.7)
                    .padding(.vertical, size * 0.3)
                    .background(Color.ink.opacity(Self.opacity), in: .rect(cornerRadius: size * 0.55))
            }
        }
        .padding(.horizontal, size)
        // A click on the words is a click on the film.
        .allowsHitTesting(false)
    }
}

/// A round button on the picture.
struct PictureButton: View {
    let icon: String
    let name: String
    let press: () -> Void

    var body: some View {
        Button(action: press) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 32, height: 32)
                .hoverFill(.voiceActive, resting: .ink.opacity(0.78), in: Circle())
                .contentShape(.circle)
        }
        .buttonStyle(.bare)
        .accessibilityLabel(name)
        .help(name)
    }
}

/// What lies on the picture: the subtitles, and the two buttons while the pointer is there.
struct FilmOverlay: View {
    let watching: Watching
    let isPointed: Bool
    let size: CGFloat
    /// Said after a press on the subtitles button of a text without finer times.
    @State private var saysHow = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 7) {
                PictureButton(icon: watching.subtitlesIcon, name: watching.subtitlesName) {
                    if watching.subtitles == nil { saysHow = true } else { watching.toggleSubtitles() }
                }
                PictureButton(icon: "arrow.up.left.and.arrow.down.right", name: "Full screen") { watching.enter() }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(10)
            // All but unseen rather than gone, so that the keyboard and VoiceOver still find them.
            .opacity(isPointed ? 1 : 0.001)
            Spacer(minLength: 0)
            SubtitleBox(said: saysHow ? [SaysHow.words] : watching.said, size: size)
                .padding(.bottom, 10)
        }
        .modifier(SaysHow(isSaid: $saysHow))
    }
}

/// The film on a page: a click plays and pauses, a double click goes to full screen.
struct FilmView: View {
    let watching: Watching
    var clickCount: @MainActor () -> Int = { FilmClicks.count(of: NSApp.currentEvent) }
    @State private var isPointed = false
    @State private var clicks = FilmClicks()

    var body: some View {
        Group {
            // Only the newest picture of a player is drawn: none here while full screen has it, and a new one after.
            if watching.player.isInFullScreen { Color.black } else { Picture(player: watching.player.player) }
        }
            .overlay {
                FilmButton(isPlaying: watching.player.isPlaying) {
                    clicks.click(
                        clickCount(), isPlaying: watching.player.isPlaying,
                        time: watching.player.time, play: watching.play, seek: watching.jump, enter: watching.enter)
                }
            }
            .overlay { FilmOverlay(watching: watching, isPointed: isPointed, size: 14) }
            .onHover { isPointed = $0 }
            .onChange(of: watching.player.isInFullScreen) { clicks.forget() }
    }
}
