import AppKit
import SwiftUI

extension View {
    /// On what a `ScrollView` holds: its bar lies over the content and shows while scrolling, also when macOS is
    /// set to always show scroll bars. A grey track in a white card is not the look.
    func thinScrollBars() -> some View { background(ThinScrollBars()) }
}

private struct ThinScrollBars: NSViewRepresentable {
    final class Finder: NSView {
        private var told: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // macOS puts its own style back when the setting changes.
            told = told ?? NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.later() } }
            later()
        }

        override func layout() {
            super.layout()
            apply()
        }

        /// After macOS and SwiftUI have set the scroll view up.
        private func later() { DispatchQueue.main.async { [weak self] in self?.apply() } }

        private func apply() {
            guard let scroll = enclosingScrollView, scroll.scrollerStyle != .overlay else { return }
            scroll.scrollerStyle = .overlay
            // What was laid out beside macOS's wide bar stays that narrow until the view's size changes.
            let size = scroll.frame.size
            scroll.setFrameSize(NSSize(width: size.width - 1, height: size.height))
            scroll.setFrameSize(size)
        }
    }

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {}
}
