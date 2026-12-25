import AppKit
import Contracts
import SwiftUI

/// The microphone's name, in a small window of its own by the pill, so the pill keeps its size and motion.
/// It takes no click and no keyboard.
@MainActor final class MicrophoneLabel {
    /// From the label's capsule to the pill's.
    static let gap: CGFloat = 8
    static let height: CGFloat = 24
    /// Round the capsule, for its shadow.
    static let margin: CGFloat = 12

    let window: NSPanel = LabelWindow()
    private var words: String?

    /// What it says now: the note, while there is a pill to stand by.
    static func words(note: String?, pill: PillState) -> String? {
        guard pill != .hidden, let note, !note.isEmpty else { return nil }
        return note
    }

    /// Its window's size for those words, never wider than the screen leaves room for.
    static func size(of words: String, in area: CGRect) -> CGSize {
        let text = (words as NSString).size(withAttributes: [.font: MicrophoneLabelView.font]).width
        let width = min(text.rounded(.up) + 2 * MicrophoneLabelView.side, area.width - 32)
        return CGSize(width: width + 2 * margin, height: height + 2 * margin)
    }

    /// Above the pill, or under it where the pill is at the top of the screen.
    static func origin(size: CGSize, pill: CGRect, placement: PillPlacement) -> CGPoint {
        let body = pill.insetBy(dx: Floating.margin, dy: Floating.margin)
        return CGPoint(
            x: (body.midX - size.width / 2).rounded(),
            y: placement == .bottom ? body.maxY + gap - margin : body.minY - gap - size.height + margin)
    }

    /// Stands by the pill's window and says `words`; with nil it fades away.
    func show(_ words: String?, by pill: CGRect, placement: PillPlacement, in area: CGRect) {
        guard let words else { return hide() }
        let size = Self.size(of: words, in: area)
        let frame = CGRect(origin: Self.origin(size: size, pill: pill, placement: placement), size: size)
        if words != self.words {
            let host = NSHostingView(rootView: MicrophoneLabelView(words: words))
            host.sizingOptions = []
            window.contentView = host
            NSAccessibility.post(
                element: window, notification: .announcementRequested,
                userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        self.words = words
        if window.frame != frame { window.setFrame(frame, display: true) }
        if !window.isVisible { window.alphaValue = 0 }
        window.orderFrontRegardless()
        fade(to: 1)
    }

    private func hide() {
        guard words != nil else { return }
        words = nil
        fade(to: 0) { [weak self] in
            // Said again while it faded, it stays.
            if self?.words == nil { self?.window.orderOut(nil) }
        }
    }

    private func fade(to alpha: CGFloat, then done: @escaping @MainActor () -> Void = {}) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            window.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { done() }
        }
    }
}

/// An ink capsule, smaller than the pill. A long name is cut in the middle.
struct MicrophoneLabelView: View {
    static let font = NSFont.systemFont(ofSize: 11, weight: .medium)
    static let side: CGFloat = 10

    let words: String

    var body: some View {
        Text(words)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, Self.side)
            .frame(maxWidth: .infinity)
            .frame(height: MicrophoneLabel.height)
            .background { Capsule().floating(.ink) }
            .padding(MicrophoneLabel.margin)
    }
}

private final class LabelWindow: NSPanel {
    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: MicrophoneLabel.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        ignoresMouseEvents = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
