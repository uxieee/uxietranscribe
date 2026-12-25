import AppKit
import Contracts
import Observation
import SwiftUI

/// Copies a text and remembers for a second which one, so its button can say "Copied".
@MainActor @Observable final class Copier {
    static let copiedTime = Motion.copied

    private var copied: UUID?
    @ObservationIgnored private var reset: Task<Void, Never>?
    @ObservationIgnored private let pasteboard: NSPasteboard
    @ObservationIgnored private let delay: @Sendable () async -> Void

    init(
        pasteboard: NSPasteboard = .general,
        delay: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: copiedTime) }
    ) {
        self.pasteboard = pasteboard
        self.delay = delay
    }

    func label(for id: UUID) -> String { copied == id ? "Copied" : "Copy" }

    func copy(_ dictation: Dictation) { copy(dictation.text, id: dictation.id) }

    func copy(_ text: String, id: UUID) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copied = id
        reset?.cancel()
        reset = Task { [weak self, delay] in
            await delay()
            guard !Task.isCancelled else { return }
            self?.copied = nil
        }
    }
}

struct CopyButton: View {
    let dictation: Dictation
    let copier: Copier

    var body: some View {
        Button { copier.copy(dictation) } label: {
            CopyFace(word: copier.label(for: dictation.id))
        }
        .buttonStyle(.appQuiet)
        .room(for: CopyFace(word: "Copied"), alignment: .leading)
    }
}

extension View {
    /// Keeps the room a quiet button would take with `widest` in it, outside the button: its fill hugs what it says,
    /// and nothing beside it moves when the word changes.
    func room(for widest: some View, alignment: Alignment) -> some View {
        ZStack(alignment: alignment) {
            // As a quiet button sets its label.
            widest.font(.system(size: 14, weight: .medium)).lineLimit(1).padding(.horizontal, 10).fixedSize()
                .hidden().accessibilityHidden(true)
            self
        }
    }
}

/// The icon and the word of a Copy button: a tick for a moment after it worked.
struct CopyFace: View {
    let word: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: word == "Copied" ? "checkmark" : "square.on.square")
                .contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
                // Its own width: the fill keeps the same room on both sides.
                .fixedSize()
            Text(word)
        }
        .animation(Motion.when(reduceMotion, Motion.copy), value: word)
    }
}
