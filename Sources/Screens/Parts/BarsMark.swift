import SwiftUI

/// The mockup's mark for the statistics: three slim bars. macOS's bars are thick blocks.
struct BarsMark: View {
    var body: some View {
        Lines().stroke(style: StrokeStyle(lineWidth: 2.1, lineCap: .round))
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
    }

    /// Drawn on 24 by 24, as in `docs/mockup-9.html`.
    struct Lines: Shape {
        func path(in rect: CGRect) -> Path {
            var path = Path()
            for (x, top) in [(5.0, 13.0), (12, 4), (19, 9)] {
                path.move(to: CGPoint(x: x, y: 20))
                path.addLine(to: CGPoint(x: x, y: top))
            }
            return path.applying(CGAffineTransform(scaleX: rect.width / 24, y: rect.height / 24))
        }
    }
}
