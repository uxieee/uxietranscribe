import AppKit
import SwiftUI

/// The colours of the app's look. Light only. Red only means recording, stopping,
/// deleting or an error.
extension Color {
    static let page = hex(0xFFFFFF)
    static let ink = hex(0x0C1B33)
    static let sub = hex(0x5A6882)
    /// Text on the sky, where `sub` is too pale.
    static let onSky = hex(0x2F466C)
    static let sky = hex(0x9CC6FB)
    static let sky2 = hex(0xCFE3FD)
    static let skyEnd = hex(0xEAF2FD)
    /// The navigation that floats on the sky.
    static let bar = hex(0xE3EEFE)
    static let side = hex(0xF3F7FE)
    /// Behind a button on a card.
    static let softFill = hex(0xE9F1FD)
    static let softActive = hex(0xDBE8FB)
    /// What answers the pointer in a transcript: a step darker on the line being played, which is tinted itself.
    static func softFill(onMarked: Bool) -> Color { onMarked ? softActive : softFill }
    /// A row on a white card under the pointer.
    static let rowHover = hex(0xD5E5FC)
    /// A row on the sky, which passes through `rowHover`'s own colour: white, weaker than the chosen row's.
    static let skyRowHover = page.opacity(0.68)
    /// A second button on the sky, at rest and under the pointer.
    static let skyButton = page.opacity(0.55)
    static let skyButtonHover = page.opacity(0.95)
    /// What isn't open in the top bar, under the pointer.
    static let tabHover = hex(0xCBDDFA)
    /// A choice not chosen, under the pointer.
    static let segmentHover = hex(0xD6E5FB)
    /// A setting's value under the pointer.
    static let valueHover = hex(0xE2ECFB)
    /// A line of a menu under the pointer.
    static let menuHover = ink.opacity(0.08)
    /// A switch that is off, and under the pointer.
    static let switchOff = hex(0xC3CDDC)
    static let switchOffHover = hex(0xAEBACD)
    static let line = hex(0xE3E9F3)
    /// The ring around what has the keyboard.
    static let ring = hex(0x4B93EE)
    /// The main action, and what is chosen.
    static let voice = ink
    static let voiceFill = hex(0xF1F6FE)
    static let onVoice = hex(0xFFFFFF)
    static let voiceActive = hex(0x1D3155)
    static let chosen = ink
    /// The other people in a meeting, until speakers have their own colours.
    static let them = hex(0x4A6DA3)
    static let recording = hex(0xEC402A)
    /// Behind a button with white words that stops or deletes. A shade darker than the design's, which gives white
    /// words 4.47 to 1.
    static let stop = hex(0xD9351F)
    static let stopActive = hex(0xC9301C)
    /// Words that say something failed.
    static let error = hex(0xA32412)
    /// The same where it lies on the sky: `error` reads 4.2 to 1 on the sky's top, this 4.8.
    static let errorOnSky = hex(0x941F0D)

    private static func hex(_ value: Int) -> Color {
        Color(
            .sRGB, red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255)
    }
}

extension Font {
    /// Numbers have digits of one width, so they don't move as they change.
    static func number(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight).monospacedDigit()
    }
}

/// The app's buttons, all of them round-ended.
struct AppButtonStyle: ButtonStyle {
    /// `outlined` lies on a card, `onSky` on the sky, `quiet` is words only, `main` is ink and `stop` red.
    /// `action` is the one thing a message offers: words only, in ink. `on` is a quiet tool that is switched on.
    enum Kind { case outlined, main, stop, onSky, quiet, action, on }
    var kind = Kind.outlined

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, kind: kind) }

    private struct Face: View {
        let configuration: Configuration
        let kind: Kind
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let active = isEnabled && (hovering || configuration.isPressed)
            let fill: Color =
                switch kind {
                case .outlined: active ? .softActive : .softFill
                case .main: active ? .voiceActive : .voice
                case .stop: active ? .stopActive : .stop
                case .onSky: active ? .voiceFill : .page
                case .quiet: active ? .softFill : .clear
                case .action: active ? .softActive : .clear
                case .on: active ? .softActive : .softFill
                }
            let words: Color =
                switch kind {
                case .main, .stop: .onVoice
                case .quiet: active ? .ink : .sub
                case .outlined, .onSky, .action, .on: .ink
                }
            configuration.label
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(words)
                .lineLimit(1)
                .padding(.horizontal, kind == .quiet || kind == .action || kind == .on ? 10 : 15)
                .frame(minHeight: kind == .onSky ? 38 : 34)
                .background {
                    Capsule().fill(fill).shadow(color: .black.opacity(kind == .onSky ? 0.14 : 0), radius: 6, y: 3)
                }
                .contentShape(.capsule)
                .clickable()
                .opacity(isEnabled ? 1 : 0.45)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(Motion.press, value: configuration.isPressed)
                .animation(Motion.hover(reduced: reduceMotion), value: hovering)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == AppButtonStyle {
    static var app: Self { Self() }
    static var appMain: Self { Self(kind: .main) }
    static var appQuiet: Self { Self(kind: .quiet) }
    static var appAction: Self { Self(kind: .action) }
    static var appOnSky: Self { Self(kind: .onSky) }
}
