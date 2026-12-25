import AppKit
import SwiftUI

/// Something is being got ready. Drawn here, in ink: macOS's own turns grey when the window is behind.
struct Spinner: NSViewRepresentable {
    var colour = Color.ink
    static let key = "spin"
    static let size: CGFloat = 16

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: Self.size, height: Self.size))
        view.wantsLayer = true
        let arc = CAShapeLayer()
        arc.frame = view.bounds
        arc.path = CGPath(ellipseIn: view.bounds.insetBy(dx: 2, dy: 2), transform: nil)
        arc.fillColor = nil
        arc.lineWidth = 2
        arc.lineCap = .round
        arc.strokeEnd = 0.7
        view.layer?.addSublayer(arc)
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.busyIndicator)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let arc = view.layer?.sublayers?.first as? CAShapeLayer else { return }
        arc.strokeColor = NSColor(colour).cgColor
        // With Reduce Motion it stands still.
        guard !context.environment.accessibilityReduceMotion else { return arc.removeAnimation(forKey: Self.key) }
        guard arc.animation(forKey: Self.key) == nil else { return }
        let turn = CABasicAnimation(keyPath: "transform.rotation.z")
        (turn.fromValue, turn.toValue) = (0.0, -2 * Double.pi)
        turn.duration = Motion.spinSeconds
        turn.repeatCount = .infinity
        arc.add(turn, forKey: Self.key)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: Self.size, height: Self.size)
    }
}
