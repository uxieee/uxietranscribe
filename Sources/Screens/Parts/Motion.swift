import QuartzCore
import SwiftUI

/// Every time and curve of the app's movement, from the redesign's table. Nothing else holds one.
enum Motion {
    private static func ease(_ seconds: Double) -> Animation { .timingCurve(0.2, 0.85, 0.25, 1, duration: seconds) }

    /// Another page: the marker slides to it and the card comes up.
    static let page = ease(0.32)
    /// Another row in a list.
    static let row = ease(0.24)
    /// The statistics open: the top folds away and the card grows.
    static let stats = ease(0.55)
    /// A bar of the statistics, the `index`th one after the first.
    static func bar(_ index: Int) -> Animation {
        .timingCurve(0.2, 0.9, 0.25, 1.08, duration: 0.7).delay(Double(index) * 0.04)
    }
    static let press = Animation.easeOut(duration: 0.15)
    /// The menu bar window drops in; Settings slides in from the side.
    static let panelSeconds = 0.22
    static let panel = ease(panelSeconds)
    /// The pill springs in from its edge.
    static let pill = Animation.timingCurve(0.3, 1.35, 0.5, 1, duration: 0.28)
    /// The talk bar's wave opens from the middle, once.
    static let wave = Animation.timingCurve(0.3, 1.35, 0.5, 1, duration: 0.42)
    static let copy = ease(0.3)
    /// One turn of the spinner.
    static let spinSeconds = 0.9
    /// The next step of the setup slides in and its icon springs.
    static let setup = ease(0.34)
    static let setupIcon = Animation.timingCurve(0.3, 1.35, 0.5, 1, duration: 0.34)
    /// The pill's own movements are on its layer, which takes seconds.
    static let pillSeconds = 0.28
    static let pillWidthSeconds = 0.26
    static let pillLeaveSeconds = 0.2
    /// One way of the red dot's breath.
    static let breathSeconds = 0.8
    static var pillSpring: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.3, 1.35, 0.5, 1) }
    /// How long "Copied" stays.
    static let copied = Duration.milliseconds(1_200)
    /// With Reduce Motion there are only fades.
    private static let fade = Animation.linear(duration: 0.15)

    /// The fade of what answers the pointer: none with Reduce Motion.
    static func hover(reduced: Bool) -> Animation? { reduced ? nil : press }

    static func when(_ reduce: Bool, _ animation: Animation) -> Animation { reduce ? fade : animation }
}

/// The shape behind the chosen one of several. It slides from one to the next; with Reduce Motion it fades
/// out of one and into the other.
struct Chosen<Mark: Shape>: View {
    let isOn: Bool
    let id: String
    let marker: Namespace.ID
    let shape: Mark
    let colour: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            shape.fill(colour).opacity(isOn ? 1 : 0)
        } else if isOn {
            shape.fill(colour).matchedGeometryEffect(id: id, in: marker)
        }
    }
}
