import AppKit
import SwiftUI

/// A small label that says something once: it goes at the next click anywhere, at Esc, when the page goes and by
/// itself after a while.
struct ClosesByItself: ViewModifier {
    @Binding var isShown: Bool
    var after = Duration.seconds(4)
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onChange(of: isShown) { _, isShown in isShown ? watch() : stop() }
            .task(id: isShown) {
                guard isShown else { return }
                try? await Task.sleep(for: after)
                if !Task.isCancelled { isShown = false }
            }
            .onDisappear {
                isShown = false
                stop()
            }
    }

    private func watch() {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            // Esc is spent on the label; a click goes on to what it was on.
            let isKey = event.type == .keyDown
            if isKey, event.keyCode != 53 { return event }
            MainActor.assumeIsolated { isShown = false }
            return isKey ? nil : event
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}
