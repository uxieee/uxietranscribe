import AppKit
import CoreML
import SwiftUI
import Synchronization
import Testing
import Vision

@testable import Screens

/// Holds back everyone who waits until it is opened.
@MainActor final class Gate {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// Waits for something that happens in another task. Gives up after about 2 seconds.
@MainActor func eventually(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
}

/// Lets other tasks run, to check that nothing happens.
@MainActor func settle() async {
    for _ in 0..<20 { await Task.yield() }
}

/// The open and save window checks put up real file panels. A panel that closes can stop the main run loop
/// and end the whole test process with no failure, so they run only when asked, one to a process:
/// `UXIE_PANELS=1 swift test --filter <name>`.
let panelChecks = ProcessInfo.processInfo.environment["UXIE_PANELS"] == "1"

/// Closes the file panel on a window without saving or choosing.
///
/// A file panel that closes stops the main run loop, which would end the whole test process. So it is
/// closed inside a short loop of its own, started from a block of the run loop, and that loop takes the stop.
@MainActor func cancel(_ panel: NSSavePanel, on window: NSWindow) async {
    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
        RunLoop.main.perform {
            MainActor.assumeIsolated {
                RunLoop.main.perform { MainActor.assumeIsolated { window.endSheet(panel, returnCode: .cancel) } }
                // Until the panel is gone, and a while longer: on a busy Mac the stop comes late.
                let limit = Date(timeIntervalSinceNow: 20)
                while window.attachedSheet != nil && limit > Date() {
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
                }
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 3))
                done.resume()
            }
        }
    }
    #expect(window.attachedSheet == nil)
}

@MainActor func render(_ view: some View) throws -> NSBitmapImageRep {
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    return NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
}

/// Where the clearly red pixels are.
func redPixels(in image: NSBitmapImageRep) -> [CGPoint] {
    var found: [CGPoint] = []
    for x in 0..<image.pixelsWide {
        for y in 0..<image.pixelsHigh {
            guard let c = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if c.alphaComponent > 0.5, c.redComponent > 0.6, c.greenComponent < 0.5, c.blueComponent < 0.5 {
                found.append(CGPoint(x: x, y: y))
            }
        }
    }
    return found
}

/// For tests that open a window with the keyboard. They take turns, because one taking the keyboard
/// closes another's menu bar panel. A test whose suite already takes the turn just goes on, or it would wait for itself.
struct KeyWindowTrait: TestTrait, SuiteTrait, TestScoping {
    var isRecursive: Bool { true }
    @TaskLocal private static var hasTurn = false

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        guard !Self.hasTurn else { return try await function() }
        await Turn.take()
        do {
            try await Self.$hasTurn.withValue(true) { try await function() }
            await Turn.pass()
        } catch {
            await Turn.pass()
            throw error
        }
    }

    @MainActor private enum Turn {
        static var isTaken = false
        static var waiting: [CheckedContinuation<Void, Never>] = []

        static func take() async {
            guard isTaken else { return isTaken = true }
            await withCheckedContinuation { waiting.append($0) }
        }

        static func pass() {
            if waiting.isEmpty { isTaken = false } else { waiting.removeFirst().resume() }
        }
    }
}

extension Trait where Self == KeyWindowTrait {
    static var keyWindow: Self { Self() }
}

/// The turn asked for by both the suite and the test, which once stopped a whole run.
@Suite(.timeLimit(.minutes(5))) struct TwiceTheTurnTests {
    @Test func aTurnAskedForTwiceIsTakenOnce() async throws {
        let turn = KeyWindowTrait()
        let test = try #require(Test.current)
        let ran = Mutex(false)
        try await turn.provideScope(for: test, testCase: nil) {
            try await turn.provideScope(for: test, testCase: nil) { ran.withLock { $0 = true } }
        }
        #expect(ran.withLock { $0 })
    }
}

private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// macOS's text recognition, which can fail to answer at all. It runs on the processor, because the Neural Engine
/// stalls on a busy Mac. A reading gets ten seconds and one more try, and then the test fails and says so. Only two
/// run at once.
enum TextReader {
    struct NoAnswer: Error, CustomStringConvertible {
        var description: String { "macOS's text recognition didn't answer" }
    }

    private static let turns = Turns(2)

    /// The first reading of a process sets the model up on the processor, which once took 39 seconds on a busy Mac.
    private static let ready = Task<Void, any Error> {
        let context = CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let blank = context?.makeImage() else { return }
        _ = try await once(blank, within: 120)
    }

    static func read(_ image: CGImage) async throws -> [(String, CGRect)] {
        let asked = Date()
        try await ready.value
        await turns.take()
        defer { Task { await turns.give() } }
        let started = Date()
        defer { note(waited: started.timeIntervalSince(asked), took: -started.timeIntervalSinceNow, image) }
        do {
            return try await once(image, within: 10)
        } catch is NoAnswer {
            return try await once(image, within: 10)
        }
    }

    /// The reader sometimes writes a Latin letter as the Cyrillic one that looks the same, as in "Copy".
    private static func latin(_ text: String) -> String {
        let same: [Character: Character] = [
            "А": "A", "В": "B", "Е": "E", "К": "K", "М": "M", "Н": "H", "О": "O", "Р": "P", "С": "C", "Т": "T",
            "Х": "X", "а": "a", "е": "e", "о": "o", "р": "p", "с": "c", "х": "x", "у": "y",
        ]
        return String(text.map { same[$0] ?? $0 })
    }

    /// With `UXIE_READS=<file>`, one line per reading: how long it waited its turn, how long it took, its size.
    private static func note(waited: Double, took: Double, _ image: CGImage) {
        guard let path = ProcessInfo.processInfo.environment["UXIE_READS"] else { return }
        let line = Data(String(format: "%.2f %.2f %dx%d\n", waited, took, image.width, image.height).utf8)
        if let file = FileHandle(forWritingAtPath: path) {
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: line)
            try? file.close()
        } else {
            try? line.write(to: URL(filePath: path))
        }
    }

    private static func once(_ image: CGImage, within seconds: Double) async throws -> [(String, CGRect)] {
        try await withCheckedThrowingContinuation { done in
            let answered = Mutex(false)
            let answer: @Sendable (Result<[(String, CGRect)], any Error>) -> Void = { result in
                let isFirst = answered.withLock { was in
                    defer { was = true }
                    return !was
                }
                if isFirst { done.resume(with: result) }
            }
            // A thread of its own, so one that hangs takes nothing else with it.
            Thread.detachNewThread {
                answer(
                    Result {
                        let request = VNRecognizeTextRequest()
                        request.recognitionLevel = .accurate
                        request.usesLanguageCorrection = false
                        request.recognitionLanguages = ["en-US"]
                        for (stage, devices) in try request.supportedComputeStageDevices {
                            if let processor = devices.first(where: { if case .cpu = $0 { true } else { false } }) {
                                request.setComputeDevice(processor, for: stage)
                            }
                        }
                        try VNImageRequestHandler(cgImage: image).perform([request])
                        return (request.results ?? []).compactMap { found in
                            found.topCandidates(1).first.map { (latin($0.string), found.boundingBox) }
                        }
                    })
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { answer(.failure(NoAnswer())) }
        }
    }

    private actor Turns {
        private var free: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(_ free: Int) { self.free = free }

        func take() async {
            guard free == 0 else { return free -= 1 }
            await withCheckedContinuation { waiting.append($0) }
        }

        func give() {
            if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
        }
    }
}

/// What a view draws, read back from its pixels. SwiftUI gives no list of its own views, so this is how
/// a test sees what the user sees. Works with the screen locked.
@MainActor final class Drawn {
    let window: NSWindow
    private(set) var lines: [(text: String, at: CGPoint)] = []
    private var lastRead: Data?

    /// A window that animates as it comes or goes holds a thread until the display has drawn it. With the
    /// display off that never happens, and the threads run out: the whole run hangs.
    static let noWindowAnimations: Void = UserDefaults.standard.register(defaults: ["NSAutomaticWindowAnimationsEnabled": false])

    /// - Parameter takesKey: A window that can take the keyboard without activating the app, for a button
    ///   whose open or save window goes on the key window. Use the `.keyWindow` trait with it.
    init(_ view: some View, width: CGFloat, height: CGFloat, takesKey: Bool = false) {
        Self.noWindowAnimations
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        window = takesKey
            ? KeyPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            : NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.appearance = NSAppearance(named: .aqua)
        let hosting = NSHostingView(rootView: view.frame(width: width, height: height, alignment: .top))
        window.contentView = hosting
        // Shown far off the screen, so a question it asks has a window to open on.
        window.setFrameOrigin(NSPoint(x: -6_000, y: 200))
        window.orderFrontRegardless()
    }

    /// A window the app made, moved far off the screen without taking the keyboard.
    init(_ window: NSWindow) {
        Self.noWindowAnimations
        window.animationBehavior = .none
        self.window = window
        window.appearance = NSAppearance(named: .aqua)
        window.setFrameOrigin(NSPoint(x: -6_000, y: 200))
        window.orderFrontRegardless()
    }

    /// Draws the view again and reads the words in it.
    func read() async throws {
        try await Task.sleep(for: .milliseconds(150))
        let view = try #require(window.contentView)
        let image = try self.picture()
        // A picture that hasn't changed keeps what was read in it.
        let picture = image.data
        if let picture, picture == lastRead { return }
        lines = try await Self.words(in: image.cgImage, size: view.bounds.size)
        // Only once it was read: a failed reading must not leave the old words standing for the new picture.
        lastRead = picture
    }

    /// Read in one go, a large page has small words read wrong: "Restore" came out as "testore". So a tall one is
    /// read in bands of 500 points, each reaching 60 into the next. A line in the shared part is taken from the
    /// band that holds its middle.
    private static func words(in image: CGImage, size: CGSize) async throws -> [(text: String, at: CGPoint)] {
        let band: CGFloat = size.height > 760 ? 500 : size.height, shared: CGFloat = 60
        var found: [(text: String, at: CGPoint)] = []
        var top: CGFloat = 0
        repeat {
            // The last band ends at the bottom, and is no lower than the others.
            let start = max(0, min(top, size.height - band))
            let height = band
            let isLast = start + height >= size.height
            let part = try #require(
                image.cropping(to: CGRect(x: 0, y: start * 2, width: CGFloat(image.width), height: height * 2)))
            for (text, box) in try await TextReader.read(part) {
                // The reader counts from the bottom, a picture from the top.
                let fromTop = start + (1 - box.midY) * height
                if start > 0, fromTop < start + shared / 2 { continue }
                if !isLast, fromTop >= start + height - shared / 2 { continue }
                found.append((text, CGPoint(x: box.midX * size.width, y: size.height - fromTop)))
            }
            if isLast { return found }
            top += band - shared
        } while true
    }

    /// Reads until those words are drawn: a page fades in, which takes longer on a busy Mac. After ten tries the
    /// caller's own check says what was there instead.
    func read(until words: String) async throws {
        for _ in 0..<10 {
            try await read()
            if shows(words) { return }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    /// Reads until those words are gone: the page that leaves is still drawn while it fades.
    func read(untilGone words: String) async throws {
        for _ in 0..<10 {
            try await read()
            if !shows(words) { return }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    /// Reads until two pictures alike: nothing is still fading. After ten tries the last one stands.
    func settle() async throws {
        try await read()
        for _ in 0..<10 {
            let before = lastRead
            try await Task.sleep(for: .milliseconds(300))
            try await read()
            if lastRead == before { return }
        }
    }

    func shows(_ words: String) -> Bool { lines.contains { $0.text.localizedCaseInsensitiveContains(words) } }

    /// A real click in the middle of those words.
    func click(_ words: String) throws {
        let line = try #require(
            lines.first { $0.text.localizedCaseInsensitiveContains(words) }, "\(words) is not there: \(lines.map(\.text))")
        try click(at: line.at)
    }

    /// Where a word stands in a part of the view, read from that part alone: at some heights the reader takes words
    /// that stand side by side for one line. The part is in the window's own measure, from the bottom left.
    func find(_ word: String, within box: CGRect) async throws -> CGPoint {
        let height = try #require(window.contentView).bounds.height
        let part = try #require(
            try picture().cgImage.cropping(
                to: CGRect(x: box.minX * 2, y: (height - box.maxY) * 2, width: box.width * 2, height: box.height * 2)))
        let lines = try await TextReader.read(part)
        let found = try #require(lines.first { $0.0 == word }, "\(word) is not there: \(lines.map(\.0))").1
        return CGPoint(x: box.minX + found.midX * box.width, y: box.minY + found.midY * box.height)
    }

    func click(at point: CGPoint, count: Int = 1) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(
                try #require(
                    NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
        }
    }

    func close() { window.close() }

    /// With `UXIE_PICTURES=<folder>`, the view as `name`.png, two pixels to a point.
    func keep(_ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["UXIE_PICTURES"] else { return }
        let png = NSBitmapImageRep(cgImage: try picture().cgImage).representation(using: .png, properties: [:])
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try #require(png).write(to: URL(filePath: folder).appending(path: "\(name).png"))
    }

    /// The view as it is now, two pixels to a point.
    private func picture() throws -> (cgImage: CGImage, data: Data?) {
        let view = try #require(window.contentView)
        view.layoutSubtreeIfNeeded()
        // Two pixels to a point: small words are still read whole, in half the time three took.
        let image = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        image.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: image)
        return (try #require(image.cgImage), image.tiffRepresentation)
    }

    func find<T: NSView>(_ type: T.Type) -> [T] {
        func all(_ view: NSView) -> [T] { (view as? T).map { [$0] } ?? view.subviews.flatMap(all) }
        return window.contentView.map(all) ?? []
    }
}

extension Drawn {
    /// How a patch of one colour comes out of a picture made the same way, as red, green and blue of 255. The display
    /// in use moves every colour, so what is drawn is compared with this and never with a number.
    static func patch(_ hex: Int) throws -> (Int, Int, Int) {
        func part(_ shift: Int) -> Double { Double(hex >> shift & 0xFF) / 255 }
        let drawn = Drawn(Color(.sRGB, red: part(16), green: part(8), blue: part(0)), width: 20, height: 20)
        defer { drawn.close() }
        let view = try #require(drawn.window.contentView)
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let c = try #require(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB))
        // Nothing drawn reads as clear black, which would match whatever else wasn't drawn.
        try #require(c.alphaComponent == 1)
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}

extension Drawn {
    /// Presses the button VoiceOver is given by that name. It needs `VoiceOver.on()`, and one `read` after that.
    func press(_ name: String) throws {
        func button(in element: NSObject, depth: Int) -> (() -> Void)? {
            func ask(_ name: String) -> Any? {
                let selector = NSSelectorFromString(name)
                return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
            }
            if ask("accessibilityRole") as? String == NSAccessibility.Role.button.rawValue,
                (ask("accessibilityLabel") as? String ?? ask("accessibilityTitle") as? String) == name
            {
                return { _ = element.perform(NSSelectorFromString("accessibilityPerformPress")) }
            }
            let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
            return children.lazy.compactMap { button(in: $0, depth: depth + 1) }.first
        }
        let content = try #require(window.contentView)
        let found = button(in: content, depth: 0)
        try #require(found != nil, "no button \(name)")
        found?()
    }

    /// The three dots, and the list they open. As `press`, it needs VoiceOver.
    func openMore() async throws -> PopMenuView {
        try press("More")
        await eventually { window.childWindows?.isEmpty == false }
        return try #require(window.childWindows?.first?.contentView as? PopMenuView)
    }
}
