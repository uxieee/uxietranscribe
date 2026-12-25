import SwiftUI

extension View {
    /// A white card that floats on the sky.
    func card() -> some View {
        // On the shape only, so what is on the card casts none.
        background {
            RoundedRectangle(cornerRadius: 20).fill(Color.page)
                .shadow(color: .black.opacity(0.11), radius: 16, y: 10)
                .shadow(color: .black.opacity(0.05), radius: 1, y: 1)
        }
    }
}

/// The sky behind every page.
struct Sky: View {
    var body: some View {
        LinearGradient(
            stops: [.init(color: .sky, location: 0), .init(color: .sky2, location: 0.5), .init(color: .skyEnd, location: 1)],
            startPoint: .top, endPoint: .bottom)
    }
}

/// Something to read: an icon for its subject, one line, and at most one thing to do, in words.
struct MessageLine: View {
    let text: String
    var more: String?
    var icon = "info.circle"
    var action: (title: String, run: @MainActor () -> Void)?

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon).font(.system(size: 15)).foregroundStyle(Color.sub).accessibilityHidden(true)
            (Text(text).fontWeight(.medium) + Text(more.map { " " + $0 } ?? "").foregroundStyle(Color.sub))
                .font(.system(size: 14))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let action {
                Button(action.title) { action.run() }.buttonStyle(.appAction).fixedSize()
            }
        }
    }
}

/// A question before something is removed: over the page, with what it will do in red.
struct Question: View {
    let title: String
    let detail: String
    let answer: String
    /// A second answer, under the first.
    var other: (title: String, run: @MainActor () -> Void)?
    /// Whether the first answer removes or replaces something, which is what red is for.
    var destructive = true
    let yes: @MainActor () -> Void
    let no: @MainActor () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shownAt: ContinuousClock.Instant?

    /// The second click of a double click lands beside the card, and is no answer.
    static var deaf: Duration { .milliseconds(500) }

    var body: some View {
        ZStack {
            // A button, not a tap: in the strip where the window's title bar lies, only a button gets the click.
            Button { if let shownAt, ContinuousClock.now - shownAt >= Self.deaf { no() } } label: { Color.ink.opacity(0.24).contentShape(.rect) }
                .buttonStyle(Veil())
                .focusable(false)
                .accessibilityHidden(true)
            VStack(spacing: 5) {
                Text(title).font(.system(size: 15, weight: .semibold))
                Text(detail).foregroundStyle(Color.sub).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 8) {
                    Button { yes() } label: { Text(answer).frame(maxWidth: .infinity) }
                        .buttonStyle(AppButtonStyle(kind: destructive ? .stop : .main))
                    if let other {
                        Button { other.run() } label: { Text(other.title).frame(maxWidth: .infinity) }
                            .buttonStyle(.app)
                    }
                    Button { no() } label: { Text("Cancel").frame(maxWidth: .infinity) }
                        .buttonStyle(.app)
                        .keyboardShortcut(.cancelAction)
                }
                .padding(.top, 13)
            }
            .font(.system(size: 14))
            .foregroundStyle(Color.ink)
            .padding(22)
            .frame(width: 300)
            .background {
                RoundedRectangle(cornerRadius: 24).fill(Color.page)
                    .shadow(color: .black.opacity(0.3), radius: 30, y: 20)
            }
            .accessibilityAddTraits(.isModal)
        }
        .onAppear { shownAt = .now }
    }
}

/// Drawn the same while it is pressed.
private struct Veil: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.clickable() }
}
