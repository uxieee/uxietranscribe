import AppKit
import Contracts
import SwiftUI
import Testing

@testable import Screens

/// The frames of the GitHub page's moving pictures, drawn by the app's own views with made-up words.
/// `UXIE_GIFS=<folder>` writes them; nothing is opened on the screen. They are joined into a GIF at 20 a second.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_GIFS"] != nil), .serialized)
struct ReadmeGifTests {
    let folder = URL(filePath: ProcessInfo.processInfo.environment["UXIE_GIFS"] ?? "/")

    static let frames = 20.0
    /// The frames in pixels, and how many of them go to one of the app's points: large enough that the pill is
    /// read at the width GitHub shows it.
    static let pixels = CGSize(width: 1_600, height: 850), scale: CGFloat = 2.8
    static var size: CGSize { CGSize(width: pixels.width / scale, height: pixels.height / scale) }
    /// Where the key and the pill stand, as one group in the middle: the pill starts just beside the key.
    static let key = CGRect(x: 151, y: 229, width: 52, height: 46), pillStart: CGFloat = 219, pillLine: CGFloat = 252

    // MARK: The made-up voice

    /// How loud the made-up voice is, `seconds` into a sentence: syllables, and a breath after the comma.
    static func level(_ seconds: Double) -> Float {
        guard seconds > 0.15, !(1.55..<1.85).contains(seconds) else { return 0.02 }
        let syllable = abs(sin(seconds * 13)), phrase = 0.55 + 0.45 * abs(sin(seconds * 2.3 + 0.4))
        return Float(min(1, 0.06 + syllable * phrase))
    }

    // MARK: Time

    /// Where a CSS-like curve is at `x`, from 0 to 1 and, for a spring, a little beyond.
    static func curve(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        func point(_ a: Double, _ b: Double, _ t: Double) -> Double {
            3 * a * t * (1 - t) * (1 - t) + 3 * b * t * t * (1 - t) + t * t * t
        }
        var low = 0.0, high = 1.0
        for _ in 0..<40 {
            let middle = (low + high) / 2
            if point(x1, x2, middle) < x { low = middle } else { high = middle }
        }
        return point(y1, y2, low)
    }

    static func part(_ time: Double, from: Double, lasting: Double) -> Double { min(max((time - from) / lasting, 0), 1) }

    // MARK: Dictating

    static let sentence = "Let's move the review to Thursday, and I'll send the draft tonight."
    /// When each thing happens, in seconds. It ends as it starts, on an empty note. The finished text stands
    /// for two seconds after the pill has gone.
    enum At {
        static let press = 0.4, sound = 0.55, again = 3.75, transcribing = 4.0, pasted = 4.45, leave = 5.45,
            clear = 7.65, end = 8.0
        /// How long the key stays down.
        static let down = 0.35
    }

    static func pill(at time: Double) -> PillState? {
        switch time {
        case ..<At.press: nil
        case ..<At.sound: .waitingForSound
        case ..<At.again: .recording
        case ..<At.transcribing: .waitingForSound
        case ..<At.pasted: .transcribing
        case ..<(At.leave + Motion.pillLeaveSeconds): .pasted(words: sentence.split(separator: " ").count)
        default: nil
        }
    }

    @Test func dictate() async throws {
        let out = folder.appending(path: "dictate")
        try? FileManager.default.removeItem(at: out)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let model = AppModel()
        let pill = PillPicture(model: model)
        defer { pill.close() }
        var width: CGFloat = 0, oldWidth: CGFloat = 0, changed = 0.0, state: PillState?

        for number in 0..<Int(At.end * Self.frames) {
            let time = Double(number) / Self.frames
            model.elapsed = max(0, min(time, At.again) - At.sound)
            let now = Self.pill(at: time)
            var picture: (image: CGImage, size: CGSize)?
            if let now {
                picture = try await pill.draw(now, at: time - At.sound)
                if now != state {
                    (oldWidth, changed, state) = (width, time, now)
                    width = picture?.size.width ?? 0
                }
            }
            let typed = time >= At.pasted && time < At.clear + 0.25
            let scene = Scene(
                text: typed ? Self.sentence : "", textShows: 1 - Self.part(time, from: At.clear, lasting: 0.25),
                cursorShows: Int(time / 0.53) % 2 == 0 || (At.pasted..<At.pasted + 0.6).contains(time),
                keyDown: (At.press..<At.press + At.down).contains(time) || (At.again..<At.again + At.down).contains(time))
            let image = try Self.compose(scene) { context in
                guard let picture, let now else { return }
                // As `PillMotion` does it on the window's layer: in from below with a spring, out again faster.
                let entering = Self.curve(0.3, 1.35, 0.5, 1, Self.part(time, from: At.press, lasting: Motion.pillSeconds))
                let leaving = Self.curve(0.42, 0, 1, 1, Self.part(time, from: At.leave, lasting: Motion.pillLeaveSeconds))
                let scale = (0.86 + 0.14 * entering) * (1 - 0.08 * leaving)
                let lower = 7 * (1 - entering) + 7 * leaving
                var opacity = (0.5 + 0.5 * min(1, entering)) * (1 - leaving)
                // New words fade in.
                let since = time - changed
                if oldWidth > 0, PillText.label(now) != nil, since < 0.12 { opacity *= 0.5 + 0.5 * since / 0.12 }
                let margin = Floating.margin
                let centre = CGPoint(x: Self.pillStart - margin + picture.size.width / 2, y: Self.pillLine + lower)
                context.saveGState()
                defer { context.restoreGState() }
                context.translateBy(x: centre.x, y: centre.y)
                context.scaleBy(x: scale, y: scale)
                context.setAlpha(opacity)
                // A wider pill opens from the narrower one.
                let grown = Self.curve(0.3, 1.35, 0.5, 1, Self.part(time, from: changed, lasting: Motion.pillWidthSeconds))
                if oldWidth > 0, picture.size.width > oldWidth + 1, grown < 1 {
                    let open = oldWidth - 2 * margin + (picture.size.width - oldWidth) * grown
                    let capsule = CGRect(
                        x: -picture.size.width / 2 + margin, y: -PillView.height / 2, width: open, height: PillView.height)
                    context.addPath(
                        CGPath(
                            roundedRect: capsule.insetBy(dx: -1, dy: -1), cornerWidth: PillView.height / 2 + 1,
                            cornerHeight: PillView.height / 2 + 1, transform: nil))
                    context.clip()
                }
                Self.draw(
                    picture.image,
                    in: CGRect(
                        x: -picture.size.width / 2, y: -picture.size.height / 2, width: picture.size.width,
                        height: picture.size.height), context)
            }
            try Self.write(image, to: out.appending(path: String(format: "%04d.png", number)))
        }
    }

    // MARK: Drawing

    /// The pill as the app draws it, in a window of its own that is never shown.
    @MainActor final class PillPicture {
        private let window: NSWindow
        private let model: AppModel
        private var host: NSHostingView<AnyView>?
        private var state: PillState?

        init(model: AppModel) {
            self.model = model
            window = NSWindow(
                contentRect: CGRect(x: -6_000, y: 200, width: 320, height: 80), styleMask: .borderless,
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.appearance = NSAppearance(named: .aqua)
            window.orderFrontRegardless()
        }

        func close() { window.close() }

        private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

        /// - Parameter sound: Seconds since the microphone first heard something: the wave and the dot follow it.
        func draw(_ now: PillState, at sound: Double) async throws -> (image: CGImage, size: CGSize) {
            if now != state {
                state = now
                let view = NSHostingView(
                    rootView: AnyView(PillView(state: now, model: model).padding(Floating.margin)))
                view.frame = CGRect(origin: .zero, size: view.fittingSize)
                window.setContentSize(view.frame.size)
                window.contentView = view
                host = view
                try await Task.sleep(for: .milliseconds(120))
            }
            let view = try #require(host)
            try await Task.sleep(for: .milliseconds(15))
            view.layoutSubtreeIfNeeded()
            if now == .recording {
                // The wave as its own layer draws it: thirty values a second, gliding one bar between two.
                let wave = try #require(all(view).compactMap { $0 as? WaveLayerView }.first)
                let values = max(0, sound) * 30
                var bars = WaveBars()
                for step in 0..<Int(values) { bars.append([ReadmeGifTests.level(Double(step) / 30)]) }
                let offset = 1 - (values - values.rounded(.down))
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                for (index, (bar, value)) in zip(wave.track.sublayers ?? [], bars.values).enumerated() {
                    let height = Wave.height(value)
                    bar.frame = CGRect(
                        x: (CGFloat(index - (WaveBars.kept - Wave.bars)) + offset) * Wave.pitch,
                        y: (Wave.tallest - height) / 2, width: Wave.barWidth, height: height)
                }
                // The dot breathes between full and 0.45.
                let breath = sound.truncatingRemainder(dividingBy: 2 * Motion.breathSeconds) / Motion.breathSeconds
                let gone = ReadmeGifTests.curve(0.42, 0, 0.58, 1, breath > 1 ? 2 - breath : breath)
                for dot in all(view) where dot.layer?.cornerRadius == 4.5 { dot.layer?.opacity = Float(1 - 0.55 * gone) }
                CATransaction.commit()
            }
            return (try ReadmeGifTests.picture(of: view), view.bounds.size)
        }
    }

    /// What doesn't move by itself: the sky, a note made for this, and the key that is pressed.
    struct Scene: View {
        let text: String
        let textShows: Double
        let cursorShows: Bool
        let keyDown: Bool

        var body: some View {
            let key = ReadmeGifTests.key
            ZStack(alignment: .topLeading) {
                Sky()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Note").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.sub)
                    Color.line.frame(height: 1)
                    // The cursor stands after the last word, wherever the lines break.
                    Text(
                        "\(Text(text).foregroundStyle(Color.ink.opacity(textShows)))\(Text("▏").foregroundStyle(cursorShows ? Color.voice : .clear))"
                    )
                    .font(.system(size: 24))
                    .lineSpacing(6)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 20)
                .frame(width: 520, height: 176)
                // The card's own shadow; on the whole card every letter would throw one too.
                .background {
                    RoundedRectangle(cornerRadius: 20).fill(Color.page)
                        .shadow(color: .black.opacity(0.11), radius: 16, y: 10)
                }
                .offset(x: (ReadmeGifTests.size.width - 520) / 2, y: 24)

                // A key with a side to it: pressed, its top goes down into the side and turns darker.
                RoundedRectangle(cornerRadius: 11).fill(Self.keySide)
                    .frame(width: key.width, height: key.height)
                    .shadow(color: .black.opacity(0.16), radius: 3, y: 2)
                    .offset(x: key.minX, y: key.minY + 5)
                Text("fn")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: key.width, height: key.height)
                    .background(keyDown ? Self.keyPressed : Color.page, in: .rect(cornerRadius: 11))
                    .offset(x: key.minX, y: key.minY + (keyDown ? 5 : 0))
            }
            .foregroundStyle(Color.ink)
            .frame(width: ReadmeGifTests.size.width, height: ReadmeGifTests.size.height, alignment: .topLeading)
            .clipped()
            .environment(\.colorScheme, .light)
        }

        private static let keySide = Color(.sRGB, red: 0x8F / 255, green: 0xA9 / 255, blue: 0xCF / 255)
        private static let keyPressed = Color(.sRGB, red: 0xB4 / 255, green: 0xCD / 255, blue: 0xF6 / 255)
    }

    private static func context(_ size: CGSize) throws -> CGContext {
        try #require(
            CGContext(
                data: nil, width: Int((size.width * scale).rounded()), height: Int((size.height * scale).rounded()),
                bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    }

    /// The pill at the frames' scale. Drawing off the screen throws a shadow upwards, because a shadow's offset
    /// doesn't follow the context; drawing the layers upside down and turning the picture back puts it below, as
    /// on the screen, but loses symbols. So the shadow comes from that picture, and the capsule from the view's
    /// own drawing.
    static func picture(of view: NSView) throws -> CGImage {
        let size = view.bounds.size
        let layer = try #require(view.layer)
        let under = try context(size)
        under.scaleBy(x: scale, y: scale)
        under.translateBy(x: 0, y: size.height)
        under.scaleBy(x: 1, y: -1)
        if layer.contentsAreFlipped() {
            under.translateBy(x: 0, y: size.height)
            under.scaleBy(x: 1, y: -1)
        }
        layer.render(in: under)
        let shadowed = try #require(under.makeImage())
        let front = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: shadowed.width, pixelsHigh: shadowed.height, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 0))
        front.size = size
        view.cacheDisplay(in: view.bounds, to: front)

        let whole = CGRect(x: 0, y: 0, width: shadowed.width, height: shadowed.height)
        let both = try context(size)
        both.translateBy(x: 0, y: whole.height)
        both.scaleBy(x: 1, y: -1)
        both.draw(shadowed, in: whole)
        both.concatenate(both.ctm.inverted())
        let capsule = whole.insetBy(dx: Floating.margin * scale, dy: Floating.margin * scale)
        both.addPath(
            CGPath(roundedRect: capsule, cornerWidth: capsule.height / 2, cornerHeight: capsule.height / 2, transform: nil))
        both.clip()
        both.clear(whole)
        both.draw(try #require(front.cgImage), in: whole)
        return try #require(both.makeImage())
    }

    /// The right way up in a context that counts from the top.
    static func draw(_ image: CGImage, in rect: CGRect, _ context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
    }

    /// The scene with round corners, so it stands on a light and on a dark page, and what moves drawn over it.
    static func compose(_ scene: some View, over: (CGContext) -> Void) throws -> CGImage {
        let renderer = ImageRenderer(content: scene)
        renderer.scale = scale
        let under = try #require(renderer.cgImage)
        let context = try context(size)
        // In points, from the top.
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: scale, y: -scale)
        context.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: 17, cornerHeight: 17, transform: nil))
        context.clip()
        draw(under, in: CGRect(origin: .zero, size: size), context)
        over(context)
        return try #require(context.makeImage())
    }

    static func write(_ image: CGImage, to file: URL) throws {
        let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        try #require(png).write(to: file)
    }
}
