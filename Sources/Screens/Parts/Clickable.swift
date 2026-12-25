import SwiftUI

/// The hand pointer over what can be clicked. Not over what is switched off.
struct Clickable: ViewModifier {
    var isOn = true
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View { content.pointerStyle(isOn && isEnabled ? .link : nil) }
}

extension View {
    func clickable(_ isOn: Bool = true) -> some View { modifier(Clickable(isOn: isOn)) }
}

/// Tells its content whether the pointer is on it. Never for what is switched off.
struct Pointed<Content: View>: View {
    var isOn = true
    @ViewBuilder let content: (Bool) -> Content
    @State private var isOver = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content(isOver && isOn && isEnabled)
            .onHover { isOver = $0 }
            .animation(Motion.hover(reduced: reduceMotion), value: isOver)
    }
}

extension View {
    /// The fill behind what answers the pointer: `resting` until it is pointed at, then `colour`. Nothing moves:
    /// a fill that reaches past its view does so only in the drawing.
    /// - Parameter words: The colour of the words, resting and pointed at, for words that set none themselves.
    func hoverFill(
        _ colour: Color = .softFill, resting: Color = .clear, in shape: some Shape = Capsule(),
        spill: CGSize = .zero, words: (resting: Color, pointed: Color)? = nil, isOn: Bool = true
    ) -> some View {
        Pointed(isOn: isOn) { isPointed in
            Group {
                if let words { foregroundStyle(isPointed ? words.pointed : words.resting) } else { self }
            }
            .background {
                shape.fill(isPointed ? colour : resting)
                    .padding(.horizontal, -spill.width)
                    .padding(.vertical, -spill.height)
            }
        }
    }
}

/// A button that is only its label. Use it where `.plain` would be: it shows the hand.
struct BareButtonStyle: ButtonStyle {
    var hand = true

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.clickable(hand).opacity(configuration.isPressed ? 0.7 : 1)
    }
}

extension ButtonStyle where Self == BareButtonStyle {
    static var bare: Self { Self() }
}
