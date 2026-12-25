import SwiftUI

/// Meetings, Files and Settings: a list that lies on the sky, and beside it a card with what is chosen.
struct SplitPage<Items: View, Reader: View>: View {
    /// The list gets narrower before the text does.
    static func listWidth(in width: CGFloat) -> CGFloat { min(244, max(196, width * 0.226)) }
    /// Between the list and the card, under the card and after it.
    static var margin: CGFloat { 12 }
    /// Before the list's column, and inside it on both sides: the mockup's `.sb`.
    static var leading: CGFloat { 8 }
    static var inset: CGFloat { 10 }
    /// The list's top stands this much above the card's: the mockup's `.sb` starts higher than `.rd`.
    static var rise: CGFloat { 4 }

    @ViewBuilder let list: () -> Items
    @ViewBuilder let reader: () -> Reader

    var body: some View {
        GeometryReader { space in
            HStack(spacing: Self.margin) {
                list()
                    .padding(.horizontal, Self.inset)
                    .frame(width: Self.listWidth(in: space.size.width))
                    .padding(.top, -Self.rise)
                reader()
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .clipShape(.rect(cornerRadius: 20))
                    .card()
            }
            .padding(EdgeInsets(top: 0, leading: Self.leading, bottom: Self.margin, trailing: Self.margin))
        }
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
    }
}
