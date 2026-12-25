import SwiftUI

/// The mockup's mark for Settings: two lines, each with a knob. macOS has no symbol with two.
struct SettingsMark: View {
    var body: some View {
        Lines().stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            .frame(width: 17, height: 17)
            .accessibilityHidden(true)
    }

    /// Drawn on 24 by 24, as in `docs/mockup-9.html`.
    struct Lines: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            for (from, to, y) in [(3.0, 13.0, 7.0), (19, 21, 7), (3, 5, 17), (11, 21, 17)] {
                path.move(to: CGPoint(x: from, y: y))
                path.addLine(to: CGPoint(x: to, y: y))
            }
            path.addEllipse(in: CGRect(x: 13, y: 4, width: 6, height: 6))
            path.addEllipse(in: CGRect(x: 5, y: 14, width: 6, height: 6))
            return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
        }
    }
}
