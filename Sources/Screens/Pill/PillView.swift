import Contracts
import SwiftUI

/// The Detailed pill from the mockup: ink, in every appearance.
struct PillView: View {
    static let height: CGFloat = 40

    let state: PillState
    let model: AppModel

    var body: some View {
        content
            .font(.system(size: 14, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 17)
            .frame(height: Self.height)
            .background { Capsule().floating(.ink) }
            .fixedSize()
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .hidden: EmptyView()
        case .ready:
            HStack(spacing: 11) {
                WaveView(model: model, recording: false)
                Text("Ready")
            }
        case .waitingForSound, .recording:
            HStack(spacing: 11) {
                if state == .recording {
                    RecordingDot()
                } else {
                    Circle().fill(.white.opacity(0.45)).frame(width: 9, height: 9)
                }
                Text(PillText.timer(model.elapsed))
                WaveView(model: model, recording: state == .recording)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(state == .recording ? "Recording" : "Waiting for sound")
        case .pasted:
            HStack(spacing: 11) {
                Image(systemName: "checkmark").font(.system(size: 13, weight: .medium)).accessibilityHidden(true)
                Text(PillText.label(state) ?? "")
            }
        case .loadingModel, .transcribing, .message:
            Text(PillText.label(state) ?? "")
        }
    }
}

enum PillText {
    static func timer(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let (hours, minutes, rest) = (total / 3_600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    static func label(_ state: PillState) -> String? {
        switch state {
        case .hidden, .waitingForSound, .recording: nil
        case .ready: "Ready"
        case .loadingModel: "Loading model"
        case .transcribing: "Transcribing"
        case .pasted(let words): "Pasted \(words.formatted()) \(words == 1 ? "word" : "words")"
        case .message(let text): text
        }
    }
}

/// The sound wave, newest sound on the right. While recording it glides; otherwise it stands still.
struct WaveView: View {
    let model: AppModel
    let recording: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func moves(recording: Bool, reduceMotion: Bool) -> Bool { recording && !reduceMotion }

    var body: some View {
        Group {
            if Self.moves(recording: recording, reduceMotion: reduceMotion) {
                // Reads the levels itself, so a new value doesn't redraw the pill.
                LiveWave(model: model)
            } else {
                stillWave
            }
        }
        .frame(width: Wave.width, height: Wave.tallest)
    }

    @ViewBuilder private var stillWave: some View {
        // Reduce Motion: a still wave that gets brighter with the voice.
        let levels = recording ? model.levels : []
        HStack(spacing: Wave.gap) {
            let heights = levels.isEmpty ? Wave.heights([]) : Wave.still
            ForEach(Array(heights.enumerated()), id: \.offset) { _, height in
                Capsule().frame(width: Wave.barWidth, height: height)
            }
        }
        .opacity(levels.isEmpty ? 1 : Wave.brightness(levels))
    }
}

private struct LiveWave: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> WaveLayerView { WaveLayerView(model: model) }
    func updateNSView(_ view: WaveLayerView, context: Context) {}
}

enum Wave {
    static let bars = 24
    static let shortest: CGFloat = 3
    static let tallest: CGFloat = 16
    static let barWidth: CGFloat = 2.5
    static let gap: CGFloat = 2
    static let pitch = barWidth + gap
    static let width = CGFloat(bars) * pitch - gap

    static func height(_ level: Float) -> CGFloat {
        shortest + CGFloat(min(max(level, 0), 1)) * (tallest - shortest)
    }

    /// Always 24 bars. Missing ones on the left are flat.
    static func heights(_ levels: [Float]) -> [CGFloat] {
        let recent = levels.suffix(bars)
        let padded = Array(repeating: 0, count: bars - recent.count) + recent
        return padded.map(height)
    }

    static let still: [CGFloat] = (0..<bars).map { bar in
        let x = Double(bar)
        return 5 + CGFloat(abs(sin(x * 1.7) + sin(x * 0.6)) * 5.5)
    }

    static func brightness(_ levels: [Float]) -> Double {
        let recent = levels.suffix(6)
        let average = recent.reduce(0, +) / Float(max(recent.count, 1))
        return 0.45 + 0.55 * Double(min(max(average, 0), 1))
    }
}
