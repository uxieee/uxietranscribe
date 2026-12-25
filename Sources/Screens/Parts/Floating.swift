import SwiftUI

/// Our own shadow for what floats over other apps. macOS's shadow comes with an edge of its own, so the pills'
/// and the menu bar window's are switched off, and each window leaves room round its content for this one.
enum Floating {
    /// Round a pill, on every side.
    static let margin: CGFloat = 20
}

extension Shape {
    /// The pills' shape in one colour, with its shadow: `--dark` in the mockup.
    func floating(_ fill: Color) -> some View {
        self.fill(fill).shadow(color: .black.opacity(0.3), radius: 8, y: 5)
    }
}
