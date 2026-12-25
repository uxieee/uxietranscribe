import AppKit
import Contracts
import Testing

@testable import Screens

/// macOS draws its own edge round a window it shadows. The pills and the menu bar window have only our shadow.
@MainActor struct OwnShadowTests {
    @Test func thePillsAndTheMenuHaveNoShadowFromMacOS() {
        let item = StatusItem(model: AppModel(), open: { _ in }, fix: { _ in }, stop: {})
        defer { NSStatusBar.system.removeStatusItem(item.item) }
        #expect(!PillPanel(model: AppModel()).window.hasShadow)
        #expect(!MeetingPillPanel(library: Library(), actions: MeetingActions()).window.hasShadow)
        #expect(!item.panel.hasShadow)
    }

    /// The window is bigger than what is in it, for the shadow. The capsule stays 16 from the screen's edge.
    @Test func theCapsuleStaysWhereItWasInItsLargerWindow() {
        let area = CGRect(x: -2000, y: 100, width: 2000, height: 1000)
        let window = CGSize(width: 200 + 2 * Floating.margin, height: 40 + 2 * Floating.margin)
        let bottom = PillPanel.origin(size: window, in: area, placement: .bottom)
        let top = PillPanel.origin(size: window, in: area, placement: .top)
        #expect(bottom.y + Floating.margin == area.minY + 16)
        #expect(top.y + window.height - Floating.margin == area.maxY - 16)
        #expect(bottom.x + window.width / 2 == area.midX)
    }

    @Test func thePanelsCardStaysUnderItsIconAndEightFromTheScreensEdge() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let edges = MenuPanel.margins
        let size = CGSize(width: PanelView.width + edges.left + edges.right, height: 400 + edges.top + edges.bottom)
        let icon = CGRect(x: 1490, y: 950, width: 22, height: 24)
        let frame = StatusItem.frame(size: size, under: icon, in: screen)
        #expect(frame.maxX - edges.right == screen.maxX - 8)
        #expect(frame.maxY - edges.top == icon.minY - 5)
        // The part above the card is no taller than the gap, so it never lies over the menu bar.
        #expect(edges.top <= 5)
    }
}
