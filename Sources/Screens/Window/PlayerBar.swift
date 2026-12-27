import Contracts
import SwiftUI

/// The thin bar at the bottom of the card: play, how far it is, who spoke when, and how long it lasts.
struct PlayerBar: View {
    let player: MeetingPlayer
    let me, them: [Float]
    /// Who of the others speaks when, once that is known.
    var spans: [SpeakerSpan] = []
    var names: [Int: SpeakerName] = [:]
    /// The meeting's own length, until the sound has said its own.
    let seconds: Double
    let play: @MainActor () -> Void
    /// From a click or the arrow keys: 0 is the start, 1 the end.
    let jump: @MainActor (Double) -> Void
    /// False for a file's copy: nobody is told apart in its line, which only says where it is.
    var showsSpeech = true

    static let height: CGFloat = 60

    private var length: Double { player.length > 0 ? player.length : seconds }
    private var played: Double { length > 0 ? min(1, player.time / length) : 0 }

    var body: some View {
        HStack(spacing: 14) {
            Button { play() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.onVoice)
                    .frame(width: 34, height: 34)
                    .hoverFill(.voiceActive, resting: .voice, in: Circle())
            }
            .buttonStyle(.bare)
            .disabled(!player.hasSound)
            .opacity(player.hasSound ? 1 : 0.4)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            time(player.time)
            SeekLine(
                player: player, me: me, them: them, spans: spans, names: names, seconds: seconds, jump: jump,
                showsSpeech: showsSpeech)
            time(length)
        }
        .frame(height: Self.height)
        .overlay(alignment: .top) { Color.line.frame(height: 1) }
        .padding(.horizontal, 34)
    }

    private func time(_ seconds: Double) -> some View {
        Text(MeetingText.time(seconds)).font(.number(13, .regular)).foregroundStyle(Color.sub).fixedSize()
    }
}

/// Where the film or recording is and who spoke when, to be clicked or moved along with the arrow keys.
struct SeekLine: View {
    let player: MeetingPlayer
    let me, them: [Float]
    var spans: [SpeakerSpan] = []
    var names: [Int: SpeakerName] = [:]
    let seconds: Double
    /// 0 is the start, 1 the end.
    let jump: @MainActor (Double) -> Void
    var showsSpeech = true
    /// On the full screen's dark bar.
    var onDark = false

    private var length: Double { player.length > 0 ? player.length : seconds }
    private var played: Double { length > 0 ? min(1, player.time / length) : 0 }

    var body: some View {
        SpeechLine(me: me, them: them, spans: spans, seconds: seconds, played: played, onDark: onDark)
            .frame(height: 24)
            .overlay {
                GeometryReader { space in
                    Color.clear.contentShape(.rect)
                        .onTapGesture { jump($0.x / max(1, space.size.width)) }
                        .clickable()
                }
            }
            // After the layer that takes the click, which would keep the pointer from what is under it.
            .hoverFill(onDark ? .white.opacity(0.11) : .softFill, spill: CGSize(width: 6, height: 5))
            .focusable()
            .onMoveCommand { move in
                let step = length > 0 ? 5 / length : 0
                if move == .left { jump(played - step) }
                if move == .right { jump(played + step) }
            }
            .accessibilityElement()
            .help(showsSpeech ? "You are the \(onDark ? "light blue" : "dark") line, and on top when both talk" : "")
            .accessibilityLabel(showsSpeech ? "Who spoke when" : "Where it is")
            .accessibilityValue(
                showsSpeech
                    ? SpeechLine.speaking(me: me, them: them, spans: spans, names: names, seconds: seconds, at: played)
                    : MeetingText.time(player.time))
            .accessibilityAdjustableAction { direction in
                let step = length > 0 ? 5 / length : 0
                jump(direction == .increment ? played + step : played - step)
            }
    }
}

/// Who spoke when, as a thin line in each one's colour. Where both talk at once it is split, one above the other.
struct SpeechLine: View {
    struct Stretch: Equatable {
        let sides: [Side]
        /// Which of the others it is, when that is known.
        var speaker: Int?
        /// Parts of the whole, 0...1.
        let start, end: Double
    }

    /// Quieter than this is nobody talking: a microphone's own noise stays under it.
    private static let talking: Float = 0.05

    let me, them: [Float]
    var spans: [SpeakerSpan] = []
    var seconds = 0.0
    /// How far it has played, 0...1. What comes after is faded.
    var played = 0.0
    var onDark = false

    /// `me` and `them` are levels 0...1 over the same time, put into `slots` stretches of equal length. Stretches
    /// that touch and have the same voices are one. Silence is left out.
    static func stretches(
        me: [Float], them: [Float], slots: Int, spans: [SpeakerSpan] = [], seconds: Double = 0
    ) -> [Stretch] {
        func talks(_ all: [Float], _ i: Int) -> Bool {
            guard !all.isEmpty else { return false }
            let from = i * all.count / slots, to = max(from + 1, (i + 1) * all.count / slots)
            let here = all[from..<min(to, all.count)]
            // A third of it: a voice that only just ends or starts here would draw as a speck beside the other.
            return here.count { $0 >= talking } * 3 >= here.count
        }
        var found: [Stretch] = []
        for i in 0..<max(0, slots) {
            let sides = [Side.me, .them].filter { talks($0 == .me ? me : them, i) }
            guard !sides.isEmpty else { continue }
            let (start, end) = (Double(i) / Double(slots), Double(i + 1) / Double(slots))
            let middle = (start + end) / 2 * seconds
            let speaker = sides.contains(.them) ? spans.first { $0.start <= middle && middle < $0.end }?.speaker : nil
            if let last = found.last, last.sides == sides, last.speaker == speaker, last.end == start {
                found[found.count - 1] = Stretch(sides: sides, speaker: speaker, start: last.start, end: end)
            } else {
                found.append(Stretch(sides: sides, speaker: speaker, start: start, end: end))
            }
        }
        return found
    }

    /// The others, in the order they first speak. With more than these, the colours come round again.
    private static let people = [0xC04A22, 0x8F6000, 0x0B7358, 0x6244C9].map { value in
        Color(
            .sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }

    /// The name on the screen, and its colour: the same for a line of the transcript and the bar. A name that was
    /// only guessed keeps its question mark.
    static func voice(_ side: Side, speaker: Int? = nil, names: [Int: SpeakerName] = [:]) -> (name: String, colour: Color) {
        if side == .me { return ("You", .ink) }
        guard let speaker else { return ("Them", .them) }
        let name = names[speaker].map { $0.isGuess ? $0.name + "?" : $0.name } ?? "Speaker \(speaker)"
        return (name, people[(max(1, speaker) - 1) % people.count])
    }

    /// Who is talking at a place, for VoiceOver.
    static func speaking(
        me: [Float], them: [Float], spans: [SpeakerSpan] = [], names: [Int: SpeakerName] = [:], seconds: Double = 0,
        at part: Double
    ) -> String {
        let slots = max(me.count, them.count)
        let place = min(max(0, part), 1 - 1e-9)
        let here = stretches(me: me, them: them, slots: slots, spans: spans, seconds: seconds)
            .first { $0.start <= place && place < $0.end }
        guard let here else { return "Nobody" }
        return here.sides.map { voice($0, speaker: here.speaker, names: names).name }.joined(separator: " and ")
    }

    var body: some View {
        Canvas { context, size in
            let middle = size.height / 2
            context.fill(
                Path(roundedRect: CGRect(x: 0, y: middle - 1, width: size.width, height: 2), cornerRadius: 1),
                with: .color(onDark ? .white.opacity(0.25) : .line))
            let slots = max(1, Int(size.width / 8))
            for stretch in Self.stretches(me: me, them: them, slots: slots, spans: spans, seconds: seconds) {
                let (from, to) = (stretch.start * size.width, stretch.end * size.width)
                let rows = stretch.sides.count
                for (row, side) in stretch.sides.enumerated() {
                    // 6 high for one voice, two of 5 with a gap for both.
                    let height: CGFloat = rows == 1 ? 6 : 5
                    let y = rows == 1 ? middle - 3 : middle - 6 + CGFloat(row) * 7
                    let part = CGRect(x: from, y: y, width: max(2, to - from - 3), height: height)
                    // Faded after the place that has been reached.
                    let colour = onDark
                        ? SubtitleText.colour(side, speaker: stretch.speaker)
                        : Self.voice(side, speaker: stretch.speaker).colour
                    let faded = from / size.width >= played
                    context.fill(
                        Path(roundedRect: part, cornerRadius: height / 2),
                        with: .color(colour.opacity(faded ? (onDark ? 0.4 : 0.34) : 1)))
                }
            }
            // Whole at both ends: the handle stays inside the line.
            let radius: CGFloat = onDark ? 7 : 6
            let x = min(max(radius + 3, size.width * played), size.width - radius - 3)
            let at = CGRect(x: x - radius, y: middle - radius, width: radius * 2, height: radius * 2)
            context.fill(Path(ellipseIn: at.insetBy(dx: -3, dy: -3)), with: .color(onDark ? .ink : .page))
            context.fill(Path(ellipseIn: at), with: .color(onDark ? .white : .ink))
        }
    }
}
