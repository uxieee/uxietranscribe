import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// Processor time used by a recording pill on screen, fed made-up levels. Run with `UXIE_LOAD=1`.
/// It puts a second pill in the top right corner for a few seconds.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_LOAD"] != nil), .serialized, .keyWindow)
struct PillLoadTests {
    nonisolated static let seconds = 6.0

    static func processorSeconds() -> Double {
        var use = rusage()
        getrusage(RUSAGE_SELF, &use)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return seconds(use.ru_utime) + seconds(use.ru_stime)
    }

    @Test(arguments: [0, 10, 30])
    func processorUse(valuesPerSecond: Int) async throws {
        let model = AppModel()
        model.pill = .recording
        let window = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: PillView.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .statusBar
        window.ignoresMouseEvents = true
        window.backgroundColor = .clear
        window.isOpaque = false
        window.contentView = NSHostingView(rootView: PillView(state: .recording, model: model))
        let area = try #require(NSScreen.main?.visibleFrame)
        window.setFrameOrigin(CGPoint(x: area.maxX - 340, y: area.maxY - 50))
        window.orderFrontRegardless()
        defer { window.close() }
        var step = 0
        let feed = Task {
            while !Task.isCancelled, valuesPerSecond > 0 {
                step += 1
                model.elapsed = Double(step) / Double(valuesPerSecond)
                let level = Float(abs(sin(Double(step) * 0.45) * sin(Double(step) * 0.13)))
                model.levels = Array((model.levels + [level]).suffix(24))
                try? await Task.sleep(for: .seconds(1.0 / Double(valuesPerSecond)))
            }
        }
        defer { feed.cancel() }
        try await Task.sleep(for: .seconds(1))
        let (start, clock) = (Self.processorSeconds(), Date())
        try await Task.sleep(for: .seconds(Self.seconds))
        let used = (Self.processorSeconds() - start) / Date().timeIntervalSince(clock)
        print("LOAD \(valuesPerSecond) values/s: \(String(format: "%.1f", used * 100))% of one core")
    }
}
