import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// Pictures of the pill and its wave before and after its wave was redrawn. Run with `UXIE_PICTURES=<folder>`.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), .serialized, .keyWindow)
struct WavePictureTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_PICTURES"] ?? "/")

    /// A made-up voice.
    static func level(_ step: Int) -> Float { Float(abs(sin(Double(step) * 0.45) * sin(Double(step) * 0.13))) }

    /// The pill as it was, for comparison only.
    struct OldPill: View {
        let heights: [CGFloat]
        var body: some View {
            HStack(spacing: 12) {
                Circle().fill(Color(red: 1, green: 0x5A / 255, blue: 0x42 / 255)).frame(width: 8, height: 8)
                Text("0:13")
                HStack(spacing: 2) {
                    ForEach(Array(heights.enumerated()), id: \.offset) { Capsule().frame(width: 2.5, height: $1) }
                }
                .frame(height: 16)
                Text("esc to cancel").foregroundStyle(Color(red: 0xC3 / 255, green: 0xC6 / 255, blue: 0xCB / 255))
            }
            .font(.system(size: 13, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .frame(height: 38)
            .background(Color(red: 0x17 / 255, green: 0x18 / 255, blue: 0x1A / 255), in: .capsule)
            .overlay { Capsule().strokeBorder(.white.opacity(0.12)) }
            .fixedSize()
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func drawOldAndNewPill(appearance: NSAppearance.Name) async throws {
        let model = AppModel()
        model.elapsed = 13
        model.levels = (0..<24).map(Self.level)
        let view = NSHostingView(
            rootView: VStack(alignment: .leading, spacing: 14) {
                Text("Before").foregroundStyle(.secondary)
                OldPill(heights: Wave.heights(model.levels))
                Text("After").foregroundStyle(.secondary)
                PillView(state: .recording, model: model)
            }
            .padding(24)
            .frame(width: 380, alignment: .leading)
            .background(Color.page))
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: .borderless, backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(600))
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        try #require(image.representation(using: .png, properties: [:])).write(
            to: folder.appending(path: "pill-\(appearance == .aqua ? "light" : "dark").png"))
    }

    /// One row for each 1/60 s. Each bar is a place across the wave and a height.
    @Test func drawFrames() async throws {
        let frames = 18
        let model = AppModel()
        model.levels = (0..<24).map(Self.level)
        let view = WaveLayerView(model: model)
        let window = NSWindow(
            contentRect: CGRect(x: 200, y: 200, width: Wave.width, height: Wave.tallest), styleMask: .borderless,
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.close() }
        let feed = Task {
            var step = 24
            while !Task.isCancelled {
                model.levels = Array((model.levels + [Self.level(step)]).suffix(24))
                step += 1
                try? await Task.sleep(for: .seconds(1.0 / 30))
            }
        }
        defer { feed.cancel() }
        try await Task.sleep(for: .seconds(1))
        var after: [(ms: Double, bars: [CGRect])] = []
        let start = ContinuousClock.now
        for _ in 0..<frames {
            let passed = (ContinuousClock.now - start) / .milliseconds(1)
            let moved = view.track.presentation()?.position.x ?? 0
            after.append((passed, (view.track.sublayers ?? []).map { $0.frame.offsetBy(dx: moved, dy: 0) }))
            try await Task.sleep(for: .seconds(1.0 / 60))
        }

        // As it was: 10 values a second, each bar changing height in place over 0.08 s.
        let before = (0..<frames).map { frame -> (ms: Double, bars: [CGRect]) in
            let time = Double(frame) / 60
            let step = Int(time / 0.1)
            let part = CGFloat(min((time - Double(step) * 0.1) / 0.08, 1))
            let old = Wave.heights((step..<step + 24).map(Self.level))
            let new = Wave.heights((step + 1..<step + 25).map(Self.level))
            let bars = zip(old, new).enumerated().map { index, pair in
                let height = pair.0 + (pair.1 - pair.0) * part
                return CGRect(x: CGFloat(index) * 4.5, y: (16 - height) / 2, width: 2.5, height: height)
            }
            return (time * 1_000, bars)
        }

        let strip = VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 30) {
                column("Before (redrawn from the old code)", before)
                column("After (read from the screen)", after)
            }
        }
        .padding(20)
        .background(Color.black)
        let renderer = ImageRenderer(content: strip)
        renderer.scale = 3
        let image = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
        try #require(image.representation(using: .png, properties: [:])).write(
            to: folder.appending(path: "frames.png"))
    }

    private func column(_ title: String, _ frames: [(ms: Double, bars: [CGRect])]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 9)).foregroundStyle(.white)
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                HStack(spacing: 8) {
                    Text("\(Int(frame.ms)) ms").font(.system(size: 8).monospacedDigit()).foregroundStyle(.gray)
                        .frame(width: 34, alignment: .trailing)
                    Canvas { context, _ in
                        for bar in frame.bars {
                            context.fill(Path(roundedRect: bar, cornerRadius: 1.25), with: .color(.white))
                        }
                    }
                    .frame(width: Wave.width, height: Wave.tallest)
                }
            }
        }
    }
}
