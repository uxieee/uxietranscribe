import AppKit
import Contracts
import Storage
import QuartzCore
import SwiftUI

/// How a pill moves: it springs in from its edge, opens to a wider state and leaves. All of it happens on the
/// layer, after the window is already where it belongs, so nothing waits for it.
@MainActor enum PillMotion {
    static let enterKey = "enter"
    static let widenKey = "widen"
    static let leaveKey = "leave"

    static var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// The layer drawn smaller about its own middle, and `lift` points up.
    private static func smaller(_ layer: CALayer, by scale: CGFloat, lift: CGFloat) -> CATransform3D {
        let x = layer.bounds.width * (0.5 - layer.anchorPoint.x), y = layer.bounds.height * (0.5 - layer.anchorPoint.y)
        var t = CATransform3DMakeTranslation(x, y + lift, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -x, -y, 0)
    }

    private static func change(_ layer: CALayer, entering: Bool, at edge: PillPlacement, reduce: Bool) -> CAAnimation {
        let fade = CABasicAnimation(keyPath: "opacity")
        // Half there already on the way in: it is readable from the first frame.
        (fade.fromValue, fade.toValue) = entering ? (0.5, 1.0) : (1.0, 0.0)
        var parts: [CAAnimation] = [fade]
        if !reduce {
            let move = CABasicAnimation(keyPath: "transform")
            let away = smaller(layer, by: entering ? 0.86 : 0.92, lift: edge == .bottom ? -7 : 7)
            move.fromValue = NSValue(caTransform3D: entering ? away : CATransform3DIdentity)
            move.toValue = NSValue(caTransform3D: entering ? CATransform3DIdentity : away)
            parts.append(move)
        }
        let group = CAAnimationGroup()
        group.animations = parts
        group.duration = entering ? Motion.pillSeconds : Motion.pillLeaveSeconds
        group.timingFunction = entering ? Motion.pillSpring : CAMediaTimingFunction(name: .easeIn)
        return group
    }

    static func enter(_ layer: CALayer?, at edge: PillPlacement, reduce: Bool = reducesMotion) {
        guard let layer else { return }
        layer.removeAnimation(forKey: leaveKey)
        layer.add(change(layer, entering: true, at: edge, reduce: reduce), forKey: enterKey)
    }

    static func leave(_ layer: CALayer?, at edge: PillPlacement, reduce: Bool = reducesMotion) {
        guard let layer else { return }
        layer.removeAnimation(forKey: enterKey)
        let gone = change(layer, entering: false, at: edge, reduce: reduce)
        // Stays gone until the window is taken off the screen.
        gone.fillMode = .forwards
        gone.isRemovedOnCompletion = false
        layer.add(gone, forKey: leaveKey)
    }

    /// The pill that was there before stays put; a capsule opens from it to the new width.
    static func widen(_ layer: CALayer?, from old: CGFloat, reduce: Bool = reducesMotion) {
        guard let layer else { return }
        layer.removeAnimation(forKey: widenKey)
        layer.mask = nil
        let new = layer.bounds.size
        guard !reduce, old > 0, new.width > old + 1 else { return }
        // The mask is the capsule itself, inside the room left for its shadow. Its own shadow lets the pill's
        // show through while it opens.
        let edge = Floating.margin
        let mask = CALayer()
        mask.backgroundColor = CGColor(gray: 0, alpha: 1)
        mask.frame = CGRect(origin: .zero, size: new).insetBy(dx: edge, dy: edge)
        mask.cornerRadius = min(mask.frame.height, 40) / 2
        mask.shadowOpacity = 1
        mask.shadowRadius = edge / 2
        mask.shadowOffset = .zero
        layer.mask = mask
        let grow = CABasicAnimation(keyPath: "bounds.size.width")
        grow.fromValue = old - 2 * edge
        grow.toValue = mask.frame.width
        grow.duration = Motion.pillWidthSeconds
        grow.timingFunction = Motion.pillSpring
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak layer, weak mask] in
            MainActor.assumeIsolated { if let layer, layer.mask === mask { layer.mask = nil } }
        }
        mask.add(grow, forKey: widenKey)
        CATransaction.commit()
    }
}

/// The red dot of a recording. It breathes, on its own layer, so it costs the app nothing.
struct RecordingDot: NSViewRepresentable {
    var breathes = true
    static let key = "breathe"

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 9, height: 9))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor(Color.recording).cgColor
        view.layer?.cornerRadius = 4.5
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard breathes, !context.environment.accessibilityReduceMotion else {
            view.layer?.removeAnimation(forKey: Self.key)
            return
        }
        guard view.layer?.animation(forKey: Self.key) == nil else { return }
        let breath = CABasicAnimation(keyPath: "opacity")
        (breath.fromValue, breath.toValue) = (1.0, 0.45)
        breath.duration = Motion.breathSeconds
        breath.autoreverses = true
        breath.repeatCount = .infinity
        breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        view.layer?.add(breath, forKey: Self.key)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        CGSize(width: 9, height: 9)
    }
}
