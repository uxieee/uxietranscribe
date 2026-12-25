import Contracts
import SwiftUI

/// Both voices as bars: mine go up from the middle, theirs down.
struct TwoVoices: View {
    struct Bar: Equatable {
        let side: Side
        let rect: CGRect
    }

    let me, them: [Float]
    var mine = Color.voice
    var theirs = Color.them
    /// How far it has played, 0...1. What comes after is faded. Nil draws all of it the same.
    var played: Double?

    /// `me` and `them` are levels 0...1, one bar each, as many as fit: the loudest level of those each bar stands for.
    static func bars(me: [Float], them: [Float], width: CGFloat, height: CGFloat) -> [Bar] {
        let count = min(max(me.count, them.count), max(1, Int(width / 5)))
        guard count > 0 else { return [] }
        let pitch = width / CGFloat(count), middle = height / 2
        func level(_ all: [Float], _ i: Int) -> CGFloat {
            guard !all.isEmpty else { return 0 }
            let from = i * all.count / count, to = max(from + 1, (i + 1) * all.count / count)
            return CGFloat(min(1, max(0, all[from..<min(to, all.count)].max() ?? 0)))
        }
        return (0..<count).flatMap { i -> [Bar] in
            let x = CGFloat(i) * pitch, wide = max(1, pitch * 0.6)
            let up = max(1, level(me, i) * (middle - 2)), down = max(1, level(them, i) * (middle - 2))
            return [
                Bar(side: .me, rect: CGRect(x: x, y: middle - 0.75 - up, width: wide, height: up)),
                Bar(side: .them, rect: CGRect(x: x, y: middle + 0.75, width: wide, height: down)),
            ]
        }
    }

    var body: some View {
        Canvas { context, size in
            for bar in Self.bars(me: me, them: them, width: size.width, height: size.height) {
                var colour = bar.side == .me ? mine : theirs
                if let played, played > 0, bar.rect.midX > size.width * played { colour = colour.opacity(0.38) }
                context.fill(Path(roundedRect: bar.rect, cornerRadius: bar.rect.width / 2), with: .color(colour))
            }
            if let played, played > 0 {
                context.fill(
                    Path(CGRect(x: size.width * played, y: 0, width: 1.5, height: size.height)), with: .color(.ink))
            }
        }
        .accessibilityLabel("Who spoke when")
    }
}

/// Both voices while a meeting records, `docs/mockup-9.html#meet:rec`: a row for each, the newest at the right.
struct LiveVoices: View {
    let me, them: [Float]

    /// As many as `LiveMeeting` keeps.
    static let count = 58

    /// One bar for each of the last 58 levels, 3 wide with 3 between, closer when there isn't room. Before there
    /// are that many, silence stands in front, so the row is full from the start.
    static func bars(_ levels: [Float], width: CGFloat, height: CGFloat) -> [CGRect] {
        let recent = levels.suffix(count)
        let all = Array(repeating: Float(0), count: count - recent.count) + recent
        // The last bar has no gap after it.
        let pitch = min(6, width / (CGFloat(count) - 0.5))
        return all.enumerated().map { i, level in
            let tall = max(pitch / 2, CGFloat(min(1, max(0, level))) * height)
            return CGRect(x: CGFloat(i) * pitch, y: (height - tall) / 2, width: pitch / 2, height: tall)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            row(.me, me)
            Color.line.frame(height: 1)
            row(.them, them)
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: 470)
        .background(Color.voiceFill, in: .rect(cornerRadius: 18))
        // The card's own edge stays clear when the window is narrow.
        .padding(.horizontal, 24)
        .accessibilityHidden(true)
    }

    private func row(_ side: Side, _ levels: [Float]) -> some View {
        let voice = SpeechLine.voice(side)
        return HStack(spacing: 16) {
            Text(voice.name).font(.system(size: 14, weight: .medium)).foregroundStyle(voice.colour)
                .frame(width: 46, alignment: .leading)
            Canvas { context, size in
                for bar in Self.bars(levels, width: size.width, height: size.height) {
                    context.fill(Path(roundedRect: bar, cornerRadius: bar.width / 2), with: .color(voice.colour))
                }
            }
            .frame(height: 32)
        }
        .frame(height: 60)
    }
}
