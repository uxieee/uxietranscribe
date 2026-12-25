import AppKit
import SwiftUI

/// A setting with a list: the button says the one in use, and a click opens our own white list under it.
struct PopChoice<Value: Hashable, Label: View>: View {
    let title: String
    @Binding var value: Value
    let options: [(Value, String)]
    @ViewBuilder let label: () -> Label
    @State private var anchor = NSView()

    var body: some View {
        Button {
            PopMenu(PopMenu.choices(options, chosen: value) { value = $0 }).open(under: anchor)
        } label: {
            label()
        }
        .buttonStyle(.bare)
        .background(PopMenuAnchor(view: anchor))
        .fixedSize()
        .accessibilityLabel(title)
        .accessibilityValue(options.first { $0.0 == value }?.1 ?? "")
    }
}
