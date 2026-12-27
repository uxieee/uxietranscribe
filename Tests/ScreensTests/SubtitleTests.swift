import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens
@testable import Speech

/// The subtitles on the picture: what is shown at a place, whose name and in what colour, and the button for them.
/// Every word here is made up.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct SubtitleTests {
    private static func subtitle(_ start: Double, _ end: Double, _ side: Side, _ speaker: Int?, _ text: String) -> Subtitle {
        Subtitle(start: start, end: end, side: side, speaker: speaker, text: text)
    }

    private static let said = [
        subtitle(0, 2, .me, nil, "Shall we start?"),
        subtitle(3, 6, .them, 1, "Yes, the price page first."),
        subtitle(5, 7, .me, nil, "Good."),
    ]

    @Test func onlyWhatIsBeingSaidIsShown() {
        let at = { (time: Double) in SubtitleText.now(Self.said, at: time, names: [:]).map(\.words) }
        #expect(at(0) == ["Shall we start?"])
        #expect(at(1.99) == ["Shall we start?"])
        // Between two of them nothing stands.
        #expect(at(2) == [])
        #expect(at(2.5) == [])
        // Two people at once make two lines, in the order they began.
        #expect(at(5.5) == ["Yes, the price page first.", "Good."])
        #expect(at(7) == [])
    }

    @Test func theNameIsTheOneOfNowAndAFileWithoutSpeakersHasNone() {
        let now = { (names: [Int: SpeakerName]) in SubtitleText.now(Self.said, at: 5.5, names: names).map(\.name) }
        #expect(now([:]) == ["Speaker 1", "You"])
        // Renamed later: the same subtitles say the new name.
        #expect(now([1: SpeakerName(name: "Maya", person: nil, isGuess: false)]) == ["Maya", "You"])
        let file = [Self.subtitle(0, 2, .them, nil, "One voice.")]
        #expect(SubtitleText.now(file, at: 1, names: [:], isFile: true).map(\.name) == [nil])
        #expect(SubtitleText.now(Self.said, at: 4, names: [:], isFile: true).map(\.name) == ["Speaker 1"])
    }

    private static func luminance(_ colour: Color) throws -> Double {
        let rgb = try #require(NSColor(colour).usingColorSpace(.sRGB))
        let part = { (value: CGFloat) -> Double in
            value <= 0.04045 ? Double(value) / 12.92 : pow((Double(value) + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * part(rgb.redComponent) + 0.7152 * part(rgb.greenComponent) + 0.0722 * part(rgb.blueComponent)
    }

    /// Every speaker's name, in its lighter shade, reads on the dark box.
    @Test func everyNameReadsOnDark() throws {
        let ink = try Self.luminance(.ink)
        let colours = [SubtitleText.colour(.me, speaker: nil), SubtitleText.colour(.them, speaker: nil)]
            + (1...4).map { SubtitleText.colour(.them, speaker: $0) }
        for colour in colours {
            let ratio = (try Self.luminance(colour) + 0.05) / (ink + 0.05)
            #expect(ratio >= 7, "\(colour): \(ratio)")
        }
        // Four speakers, four colours, and they come round again as on the page.
        #expect(Set((1...4).map { "\(SubtitleText.colour(.them, speaker: $0))" }).count == 4)
        #expect("\(SubtitleText.colour(.them, speaker: 5))" == "\(SubtitleText.colour(.them, speaker: 1))")
    }

    /// The box lets a little of the picture through: every name has to read over the whitest and the darkest.
    @Test func everyNameReadsOnTheBoxOverAnyPicture() throws {
        let ink = try #require(NSColor(Color.ink).usingColorSpace(.sRGB))
        for behind in [0.0, 1.0] {
            let part = { (value: CGFloat) in SubtitleBox.opacity * Double(value) + (1 - SubtitleBox.opacity) * behind }
            let box = try Self.luminance(
                Color(.sRGB, red: part(ink.redComponent), green: part(ink.greenComponent), blue: part(ink.blueComponent)))
            let colours = [SubtitleText.colour(.me, speaker: nil), SubtitleText.colour(.them, speaker: nil), .white]
                + (1...4).map { SubtitleText.colour(.them, speaker: $0) }
            for colour in colours {
                let ratio = (try Self.luminance(colour) + 0.05) / (box + 0.05)
                #expect(ratio >= 4.5, "\(colour) over \(behind): \(ratio)")
            }
        }
    }
}
