import AppKit
import SwiftUI

extension View {
    /// A field that takes the keyboard as it appears, however it was opened.
    func takesKeyboard() -> some View { modifier(TakesKeyboard()) }
}

private struct TakesKeyboard: ViewModifier {
    @FocusState private var has: Bool
    /// Stands where the field does, to ask its window who has the keyboard: `has` says nothing in a window that
    /// isn't the key one.
    @State private var place = NSView()

    func body(content: Content) -> some View {
        content
            .focused($has)
            .background(Place(view: place))
            // As it appears, the field may not be in its window yet, and a request is dropped while another control
            // has the keyboard. So it asks until it has it, and then never again: a Tab right after stays.
            .task {
                for _ in 0..<10 {
                    has = true
                    try? await Task.sleep(for: .milliseconds(50))
                    if isTyping || Task.isCancelled { return }
                }
            }
    }

    /// The window's typing is in this field, not another.
    private var isTyping: Bool {
        guard let field = (place.window?.firstResponder as? NSTextView)?.delegate as? NSView else { return false }
        return field.convert(field.bounds, to: nil).intersects(place.convert(place.bounds, to: nil))
    }

    private struct Place: NSViewRepresentable {
        let view: NSView

        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }
}
