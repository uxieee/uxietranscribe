import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// The microphone's name above the recorder pill (T61). Nothing here is put on the screen.
/// With `UXIE_PICTURES=<folder>` the label and the pill are drawn, at the bottom and the top, on light and dark ground.
@MainActor @Suite(.timeLimit(.minutes(5))) struct MicrophoneLabelTests {
    static let screen = CGRect(x: 0, y: 0, width: 1_440, height: 875)

    /// The capsule in a window that has room for its shadow round it.
    private func capsule(_ window: CGRect, margin: CGFloat) -> CGRect { window.insetBy(dx: margin, dy: margin) }

    @Test(arguments: [PillPlacement.bottom, .top])
    func itStandsEightPointsOffThePill(placement: PillPlacement) {
        let size = CGSize(width: 240, height: PillView.height + 2 * Floating.margin)
        let pill = CGRect(
            origin: PillPanel.origin(size: size, in: Self.screen, placement: placement), size: size)
        let label = CGSize(width: 180 + 2 * MicrophoneLabel.margin, height: MicrophoneLabel.height + 2 * MicrophoneLabel.margin)
        let at = CGRect(origin: MicrophoneLabel.origin(size: label, pill: pill, placement: placement), size: label)
        let above = capsule(at, margin: MicrophoneLabel.margin), body = capsule(pill, margin: Floating.margin)
        #expect(abs(above.midX - body.midX) <= 0.5)
        if placement == .bottom {
            #expect(above.minY - body.maxY == 8, "\(above) \(body)")
        } else {
            #expect(body.minY - above.maxY == 8, "\(above) \(body)")
        }
        #expect(Self.screen.contains(above))
    }

    @Test func aLongNameStaysOnOneLineInsideTheScreen() {
        let short = MicrophoneLabel.size(of: "Using MacBook Pro Microphone", in: Self.screen)
        let long = MicrophoneLabel.size(of: "Using " + String(repeating: "Very Long Microphone Name ", count: 12), in: Self.screen)
        #expect(short.height == MicrophoneLabel.height + 2 * MicrophoneLabel.margin)
        #expect(long.height == short.height)
        #expect(long.width - 2 * MicrophoneLabel.margin <= Self.screen.width - 32, "\(long)")
        #expect(long.width > short.width)
    }

    /// It is shown while there is something to say and the pill is there, and takes no click and no keyboard.
    @Test func itShowsOnlyWithAPillAndSomethingToSay() {
        #expect(MicrophoneLabel.words(note: "Using USB Microphone", pill: .recording) == "Using USB Microphone")
        #expect(MicrophoneLabel.words(note: "Using USB Microphone", pill: .hidden) == nil)
        #expect(MicrophoneLabel.words(note: nil, pill: .recording) == nil)
        #expect(MicrophoneLabel.words(note: "", pill: .recording) == nil)
        let window = MicrophoneLabel().window
        #expect(!window.canBecomeKey && !window.canBecomeMain && window.ignoresMouseEvents)
        #expect(window.level == .statusBar && window.collectionBehavior.contains([.canJoinAllSpaces, .fullScreenAuxiliary]))
    }

    /// The name everyone with this Mac sees: clearly narrower than the pill it stands by, not a few points wider.
    @Test func theUsualNameIsSmallerThanThePill() {
        let label = MicrophoneLabel.size(of: "Using MacBook Pro Microphone", in: Self.screen).width - 2 * MicrophoneLabel.margin
        let pill = PillPanel.size(of: .recording, model: AppModel()).width - 2 * Floating.margin
        #expect(label <= pill - 8, "\(label) \(pill)")
    }

    /// The pill's own window is the same with the label and without it.
    @Test func thePillDoesNotChange() {
        let model = AppModel()
        let without = PillPanel.size(of: .recording, model: model)
        model.microphoneNote = "Using USB Microphone"
        #expect(PillPanel.size(of: .recording, model: model) == without)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), arguments: [PillPlacement.bottom, .top])
    func draw(placement: PillPlacement) async throws {
        for (name, note) in [
            ("short", "Using MacBook Pro Microphone"),
            ("long", "Using " + String(repeating: "A Rather Long Conference Room Microphone ", count: 2)),
        ] {
            for (ground, colour) in [("light", Color.page), ("dark", Color(.sRGB, red: 0.1, green: 0.1, blue: 0.11))] {
                let model = AppModel()
                model.elapsed = 7
                let size = MicrophoneLabel.size(of: note, in: CGRect(x: 0, y: 0, width: 420, height: 300))
                let label = MicrophoneLabelView(words: note).frame(width: size.width, height: size.height)
                let pill = PillView(state: .recording, model: model).padding(Floating.margin)
                // As they stand on the screen: the two windows overlap by their margins.
                let overlap = MicrophoneLabel.margin + Floating.margin - MicrophoneLabel.gap
                let both = VStack(spacing: -overlap) {
                    if placement == .bottom {
                        label
                        pill
                    } else {
                        pill
                        label
                    }
                }
                .frame(width: 420, height: 150)
                .background(colour)
                let drawn = Drawn(both, width: 420, height: 150)
                defer { drawn.close() }
                try await Task.sleep(for: .milliseconds(400))
                try drawn.keep("label-\(placement == .top ? "top" : "bottom")-\(name)-\(ground)")
            }
        }
    }
}
