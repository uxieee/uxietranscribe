import Contracts
import Speech
import SwiftUI

/// What a subtitle on the picture says.
struct SubtitleText: Equatable {
    /// Nil for a file whose speakers aren't told apart.
    let name: String?
    let colour: Color
    let words: String

    /// What is being said at a place: nothing between two subtitles, two lines where two people talk. The name is
    /// looked up now, so a speaker renamed since is right at once.
    static func now(_ all: [Subtitle], at time: Double, names: [Int: SpeakerName], isFile: Bool = false) -> [SubtitleText] {
        all.filter { $0.start <= time && time < $0.end }.map { said in
            let name = isFile && said.speaker == nil ? nil : SpeechLine.voice(said.side, speaker: said.speaker, names: names).name
            return SubtitleText(name: name, colour: colour(said.side, speaker: said.speaker), words: said.text)
        }
    }

    /// The speaker's colour on the page, in a lighter shade that reads on the dark box.
    static func colour(_ side: Side, speaker: Int?) -> Color {
        if side == .me { return .sky }
        guard let speaker else { return lighter(0x9CB8E8) }
        let people = [0xFF9470, 0xF2C14E, 0x4FD3AC, 0xC3AEFF]
        return lighter(people[(max(1, speaker) - 1) % people.count])
    }

    private static func lighter(_ value: Int) -> Color {
        Color(
            .sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }
}
