import AppKit
import Contracts
import Observation
import SwiftUI

/// The list's own window, by the pill's button. It never takes the keyboard from the app in front.
@MainActor final class FilmListPanel {
    static let width: CGFloat = 312
    let window: NSPanel = Window()
    /// Where the button is that the list was opened from, the pill round it, the free area of its screen, and which edge
    /// the pill is at.
    var anchor: () -> (button: CGRect, pill: CGRect, area: CGRect, placement: PillPlacement)? = { nil }
    /// A mouse press anywhere while the list is up.
    var clicked: (CGPoint) -> Void = { _ in }
    private var size = CGSize.zero
    private var monitors: [Any] = []

    init(chooser: FilmChooser) {
        let card = Card(chooser: chooser) { [weak self] in self?.resize(to: $0) }
        let hosting = FirstClickHostingView(rootView: card)
        hosting.sizingOptions = []
        window.contentView = hosting
        Task { [weak self, chooser] in
            for await isRead in Observations({ chooser.filmable != nil }) {
                guard let self else { return }
                if isRead { self.show() } else { self.hide() }
            }
        }
    }

    /// The card on the screen, without the room round it for its shadow. Empty while it is away.
    var card: CGRect {
        window.isVisible ? window.frame.insetBy(dx: Floating.margin, dy: Floating.margin) : .zero
    }

    private func show() {
        if let fitting = window.contentView?.fittingSize, fitting.width > 0 { size = fitting }
        place()
        window.orderFrontRegardless()
        guard monitors.isEmpty else { return }
        let presses: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown]
        // Another app's presses, and then this app's own, which go on to where they were meant.
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: presses) { [weak self] _ in
                MainActor.assumeIsolated { self?.clicked(NSEvent.mouseLocation) }
            },
            NSEvent.addLocalMonitorForEvents(matching: presses) { [weak self] event in
                MainActor.assumeIsolated { self?.clicked(NSEvent.mouseLocation) }
                return event
            },
        ].compactMap(\.self)
    }

    private func hide() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        window.orderOut(nil)
    }

    private func resize(to newSize: CGSize) {
        guard newSize.width > 0, newSize.height > 0, newSize != size else { return }
        size = newSize
        place()
    }

    func place() {
        guard let anchor = anchor(), size.width > 0 else { return }
        let margin = Floating.margin
        let card = CGSize(width: size.width - 2 * margin, height: size.height - 2 * margin)
        let origin = Self.origin(
            size: card, by: anchor.button, past: anchor.pill, in: anchor.area, placement: anchor.placement)
        let frame = CGRect(origin: CGPoint(x: origin.x - margin, y: origin.y - margin), size: size)
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    /// Over the pill for one at the bottom, under it for one at the top, however tall the pill is; in the middle of the
    /// button as far as the screen's edges let it.
    static func origin(
        size: CGSize, by button: CGRect, past pill: CGRect, in area: CGRect, placement: PillPlacement
    ) -> CGPoint {
        let gap: CGFloat = 8
        let x = min(max(button.midX - size.width / 2, area.minX + 8), area.maxX - 8 - size.width)
        let y = placement == .bottom ? pill.maxY + gap : pill.minY - gap - size.height
        return CGPoint(x: x, y: min(max(y, area.minY), area.maxY - size.height))
    }

    private struct Card: View {
        let chooser: FilmChooser
        let onResize: (CGSize) -> Void

        var body: some View {
            if let filmable = chooser.filmable {
                FilmList(filmable: filmable, canStop: true, choose: { chooser.choose($0) })
                    .padding(6)
                    .frame(width: FilmListPanel.width)
                    .background {
                        RoundedRectangle(cornerRadius: 16).fill(Color.page)
                            .shadow(color: .black.opacity(0.25), radius: 14, y: 8)
                    }
                    .padding(Floating.margin)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { onResize($0) }
            }
        }
    }

    private final class Window: NSPanel {
        init() {
            super.init(
                contentRect: CGRect(x: 0, y: 0, width: FilmListPanel.width, height: 100),
                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
            level = .statusBar
            // As the menu bar panel's: the card is light whatever macOS is set to.
            appearance = NSAppearance(named: .aqua)
            collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            hidesOnDeactivate = false
            isReleasedWhenClosed = false
            isOpaque = false
            backgroundColor = .clear
            hasShadow = false
            animationBehavior = .none
        }

        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
}
