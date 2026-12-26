import AVFoundation
import AppKit
import Contracts
import Platform
import Screens
import Vision
import os

/// `--self-test <kind>`: the whole app with sound fed in instead of a microphone.
/// It uses a temporary history and settings, pastes with a real ⌘V, and puts the clipboard back as it was.
/// Prints numbers and yes or NO, never text.
@MainActor final class SelfTest {
    enum Kind: String, CaseIterable { case speech, clipboard, secure, panel, busy, history, pages, setup, handover, gate, files, fields, meeting, speakers, oldfile }

    static let phrase = "The quick brown fox jumps over the lazy dog while seven sailors sing by the harbour."

    private let folder = URL.temporaryDirectory.appending(path: "uxietranscribe-self-test-\(UUID().uuidString)")
    private let recorder = FedRecorder()
    /// What was on the clipboard before the test.
    private let clipboard = Contents(.general)
    /// What the test itself has put on it since.
    private static var copied: [Contents] = []
    private let parts: AppParts
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 560, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
    private let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 190))
    private let password = NSSecureTextField()
    private var failures = 0
    private let hook = Hook()
    @MainActor private final class Hook {
        var sent = 0
        var then: () -> Void = {}
        /// The process of another app the check brought to the front itself, which may be pasted into.
        var expected: pid_t?
    }
    /// Made-up speech, made once before any window opens.
    private var sound: [Float] = []

    init() {
        let clipboard = clipboard, folder = folder, hook = hook
        parts = AppParts(places: .other(folder), recorder: recorder, prepareMicrophone: { _ in }) {
            // The last moment before a real ⌘V. Anything else in front ends the whole test at once.
            guard NSApp.isActive || OtherApp.isInFront
                || (hook.expected != nil && NSWorkspace.shared.frontmostApplication?.processIdentifier == hook.expected)
            else {
                Self.giveUp(
                    "STOPPED: another window came to the front (\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "unknown")), so nothing was pasted",
                    clipboard, folder)
            }
            // In the check that takes over the screen, never once a person is there.
            if Self.watchesForPeople { Self.beforeOwnInput(clipboard, folder) }
            OwnKeys.sendPaste()
            hook.sent += 1
            hook.then()
        }
    }

    static func run() async {
        guard let kind = LaunchArgument.value(after: "--self-test").flatMap(Kind.init(rawValue:)) else {
            print("Use --self-test with one of: \(Kind.allCases.map(\.rawValue).joined(separator: ", "))")
            return NSApp.terminate(nil)
        }
        if kind == .handover {
            await Handover().run()
            return NSApp.terminate(nil)
        }
        if kind == .meeting {
            await MeetingTest.run()
            return NSApp.terminate(nil)
        }
        if kind == .speakers {
            await SpeakerTest.run()
            return NSApp.terminate(nil)
        }
        if kind == .gate {
            await gate()
            return NSApp.terminate(nil)
        }
        let test = SelfTest()
        // Whatever goes wrong, no test keeps the screen for longer than this.
        let limit: Duration = kind == .pages ? .seconds(150) : kind == .files ? .seconds(240) : kind == .fields ? .seconds(60) : .seconds(120)
        let timer = Task {
            try? await Task.sleep(for: limit)
            if !Task.isCancelled { giveUp("FAILED: took longer than \(limit)", kind == .speech || kind == .pages || kind == .oldfile ? nil : test.clipboard, test.folder) }
        }
        await test.run(kind)
        timer.cancel()
        print(test.failures == 0 ? "PASSED" : "FAILED: \(test.failures)")
        fflush(stdout)
        cleanUp(test.folder)
        NSApp.terminate(nil)
    }

    private func run(_ kind: Kind) async {
        if kind == .pages { return await pages() }
        if kind == .files { return await files() }
        if kind == .oldfile { return await oldFile() }
        sound = await Voice.says(Self.phrase)
        guard !sound.isEmpty else { return report("made-up speech", false) }
        if kind == .speech { return await speech() }
        if kind == .setup { return await setup() }
        // Before the first window: it takes over the screen only on a Mac left alone. `clipboard` does the same when
        // told how long that is, so a stop still gives the clipboard back.
        if kind == .fields || kind == .clipboard && LaunchArgument.value(after: "--idle") != nil {
            // 2 minutes, unless whoever starts it has been told less will do; never under 30 s.
            let quiet = max(30, LaunchArgument.value(after: "--idle").flatMap(Double.init) ?? 120)
            guard Self.idle >= quiet else {
                failures += 1
                return print("NOT FINISHED: the Mac was used in the last \(Int(quiet)) s")
            }
            Self.watchesForPeople = true
            Self.lastOwnInput = .now
            Self.wasInFront = NSWorkspace.shared.frontmostApplication
        }
        parts.start(listens: false)
        showWindow()
        guard Permissions.canPost() else { return report("full access", false) }
        guard await wait(120, until: { await self.parts.engine.isReady() }) else { return report("model is ready", false) }
        switch kind {
        case .clipboard: await clipboardComesBack()
        case .secure: await passwordFieldGetsTheText()
        case .panel: await panelDoesNotCatchThePaste()
        case .busy: await mainThreadStaysFree()
        case .history: await historyKeepsFive()
        case .fields: await whatStaysWhere()
        case .speech, .pages, .setup, .handover, .gate, .files, .meeting, .speakers, .oldfile: break
        }
        // The last paste may still be waiting to give the clipboard back.
        try? await Task.sleep(for: .seconds(3.5))
        Self.giveBack(clipboard)
    }

    /// Puts back what was there before the test, only over what the test or its paster put there: what someone who
    /// came has copied since stays. The paster's own are the test's copies, given back, and the made-up sentence.
    private static func giveBack(_ clipboard: Contents) {
        let board = NSPasteboard.general
        if board.pasteboardItems?.isEmpty != false || copied.contains(Contents(board)) { return clipboard.put(on: board) }
        let made = Set(words(phrase)), there = words(board.string(forType: .string) ?? "")
        if there.filter(made.contains).count * 2 > there.count { clipboard.put(on: board) }
    }

    /// Without `clipboard`, it is left alone: the test never used it.
    private static func giveUp(_ why: String, _ clipboard: Contents?, _ folder: URL) -> Never {
        print(why)
        fflush(stdout)
        if let clipboard { giveBack(clipboard) }
        cleanUp(folder)
        exit(2)
    }

    /// Browser instances this check started, each with an empty profile of its own in the check's folder.
    private static var browsers: [Process] = []

    private static func endBrowsers() {
        for browser in browsers where browser.isRunning { browser.terminate() }
        let limit = Date(timeIntervalSinceNow: 5)
        while browsers.contains(where: \.isRunning), Date() < limit { usleep(100_000) }
        browsers = []
    }

    /// `fields` takes over the screen: it starts only when nobody has used the Mac for 2 minutes, and stops the moment
    /// somebody does.
    private static var watchesForPeople = false
    private static var lastOwnInput = ContinuousClock.now
    private static var wasInFront: NSRunningApplication?

    /// Seconds since the mouse or keyboard themselves were last used.
    private static var idle: Double {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!)
    }

    /// Input more recent than this check's own last click or key is a person's.
    private static var personIsThere: Bool {
        idle < lastOwnInput.duration(to: .now) / .seconds(1) - 0.3
    }

    /// Before every click and key.
    private static func beforeOwnInput(_ clipboard: Contents?, _ folder: URL) {
        if personIsThere { giveUp("NOT FINISHED: someone is using the Mac", clipboard, folder) }
        lastOwnInput = .now
    }

    static func cleanUp(_ folder: URL) {
        endBrowsers()
        // Back to where they were.
        wasInFront?.activate()
        wasInFront = nil
        try? FileManager.default.removeItem(at: folder)
        UserDefaults.standard.removePersistentDomain(forName: "com.xanderroque.uxietranscribe.check")
    }

    // MARK: The tests

    /// Everything up to the paste, without a window and without touching the clipboard.
    private func speech() async {
        parts.start(listens: false)
        report("model is ready", await wait(60) { await self.parts.engine.isReady() })
        report("the shortcut may start a dictation, though setup was never opened", !parts.setupIsFinished && parts.answer(to: .start) == .act)
        let session = await parts.engine.makeSession()
        await session.append(sound)
        let outcome = await session.finish()
        var words = 0
        if case .text(let spoken) = outcome { words = spoken.text.split(separator: " ").count }
        print(String(format: "%.1f s of speech, %d words recognised of %d", Double(sound.count) / 16_000, words, Self.phrase.split(separator: " ").count))
        report("words were recognised", words > 0)
    }

    /// `--files <folder>`: each of `fox.mp4`, `.mov`, `.mp3`, `.m4a` and `.wav` goes through the Files page's queue.
    /// No window and no clipboard. Prints how many of the words came out right, never the text.
    /// With `--windows`, then opens and cancels the page's open and save windows and dictates once, which takes the
    /// keyboard.
    private func files() async {
        guard let folder = LaunchArgument.value(after: "--files").map({ URL(filePath: $0) }) else {
            return report("--files", false)
        }
        let names = ["mp4", "mov", "mp3", "m4a", "wav"].map { "fox.\($0)" }
        func bytes(_ name: String) -> Data? { try? Data(contentsOf: folder.appending(path: name)) }
        let before = names.map(bytes)
        guard before.allSatisfy({ $0 != nil }) else { return report("the five files are there", false) }
        parts.start(listens: false)
        parts.files.add(names.map { folder.appending(path: $0) })
        func row(_ name: String) -> FileText? { parts.library.files.first { $0.url.lastPathComponent == name } }
        report(
            "every file is finished",
            await wait(90) {
                names.allSatisfy { name in
                    switch row(name)?.state {
                    case .done, .failed: true
                    default: false
                    }
                }
            })
        let expected = Self.words(Self.phrase)
        for name in names {
            let got = Self.words(row(name)?.text ?? "")
            // Named from the made-up sentence, never from what was written.
            // Insertions are what `expected` has and `got` lacks. Removals would be words from the transcript.
            let missed = expected.difference(from: got).insertions.compactMap {
                if case .insert(_, let word, _) = $0 { word } else { nil }
            }
            report(
                "\(name): \(expected.count - missed.count) of \(expected.count) words, \(got.count) written"
                    + (missed.isEmpty ? "" : ", missed \(missed.joined(separator: " "))"), got == expected)
        }
        report("the files are unchanged", names.map(bytes) == before)
        if CommandLine.arguments.contains("--windows") { await fileWindows() }
    }

    /// A file added earlier whose original lies elsewhere, as on another disk: the start and the file's page, with
    /// nothing pressed, are not to make macOS ask for that disk. Nothing here looks at the file either. What was asked
    /// is read from macOS' own log by whoever starts this, under an id macOS has never seen.
    private func oldFile() async {
        guard let path = LaunchArgument.value(after: "--file") else { return report("--file", false) }
        // The window comes to the front: only on a Mac left alone.
        guard Self.idle >= 120 else {
            failures += 1
            return print("NOT FINISHED: the Mac was used in the last 120 s")
        }
        let file = FileText(
            id: UUID(), url: URL(filePath: path), addedAt: Date(), state: .done, text: "Made up.",
            original: FileFacts(size: 1, changed: Date()))
        guard let store = parts.store, (try? store.save(file)) != nil else { return report("the made-up row is saved", false) }
        parts.start(listens: false)
        parts.show(.files)
        report("the Files page is open", await wait(10) { NSApp.windows.contains { $0.isVisible && $0.title == "Files" } })
        report("the file is listed", parts.library.files.map(\.id) == [file.id])
        // What the page starts by itself has had its time.
        try? await Task.sleep(for: .seconds(8))
    }

    /// Closing a file window can end a test process, so it is tried in the app itself.
    private func fileWindows() async {
        sound = await Voice.says(Self.phrase)
        parts.show(.files)
        let isMain = { (window: NSWindow) in window.isVisible && window.title == "Files" }
        guard await wait(10, until: { NSApp.windows.contains(where: isMain) }), let main = NSApp.windows.first(where: isMain),
            await comesToFront(main)
        else { return report("the Files page is in front", false) }
        for (name, button) in [("open", "click to choose one"), ("save", "Save to file")] {
            try? await Task.sleep(for: .seconds(1))
            guard click(button, in: main) else { return report("the \(name) window's button is there", false) }
            guard await wait(10, until: { main.attachedSheet is NSSavePanel }), let panel = main.attachedSheet as? NSSavePanel
            else { return report("the \(name) window opens", false) }
            try? await Task.sleep(for: .seconds(2))
            panel.cancel(nil)
            report("the \(name) window closes when cancelled", await wait(10) { main.attachedSheet == nil })
            // A stop asked of the app comes late.
            try? await Task.sleep(for: .seconds(3))
            report("the app is still running", NSApp.isRunning)
        }
        showWindow()
        guard Permissions.canPost() else { return report("full access", false) }
        guard await front(text) else { return report("the test window is in front", false) }
        await say(sound)
        report("a dictation afterwards is pasted", await wait(15) { !self.text.string.isEmpty })
        try? await Task.sleep(for: .seconds(3.5))
        clipboard.put(on: .general)
    }

    /// A real click in the middle of those words, found by reading the window's picture.
    private func click(_ words: String, in window: NSWindow) -> Bool {
        guard let view = window.contentView,
            let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return false }
        view.cacheDisplay(in: view.bounds, to: image)
        let request = VNRecognizeTextRequest()
        request.usesLanguageCorrection = false
        guard let picture = image.cgImage, (try? VNImageRequestHandler(cgImage: picture).perform([request])) != nil,
            let box = request.results?.first(where: {
                $0.topCandidates(1).first?.string.localizedCaseInsensitiveContains(words) == true
            })?.boundingBox
        else { return false }
        // The picture counts up from the bottom; a flipped view counts down from the top.
        let inView = NSPoint(
            x: box.midX * view.bounds.width, y: (view.isFlipped ? 1 - box.midY : box.midY) * view.bounds.height)
        let at = view.convert(inView, to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
            else { return false }
            window.sendEvent(event)
        }
        return true
    }

    /// The models write American spelling; the sentence is British.
    private static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "harbour", with: "harbor")
            .split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private func clipboardComesBack() async {
        let image = NSImage(size: NSSize(width: 40, height: 40), flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
        let copies: [(String, any NSPasteboardWriting)] = [
            ("text", "Made-up text that was copied earlier" as NSString), ("image", image),
            ("copied file", URL(filePath: "/System/Library/CoreServices/SystemVersion.plist") as NSURL),
        ]
        for (name, copy) in copies {
            for round in 1...5 {
                text.string = ""
                guard await front(text) else { return report("the test window is in front", false) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([copy])
                let before = Contents(.general)
                Self.copied.append(before)
                await say(sound)
                let arrived = await wait(10) { !self.text.string.isEmpty }
                let back = await wait(5) { Contents(.general) == before }
                report("\(name), round \(round): pasted", arrived)
                report("\(name), round \(round): the clipboard is the same, byte for byte", back)
            }
        }
    }

    /// A password field is pasted into like any other.
    private func passwordFieldGetsTheText() async {
        for round in 1...5 {
            text.string = ""
            password.stringValue = ""
            guard await front(text) else { return report("the test window is in front", false) }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("Made-up text that was copied earlier", forType: .string)
            let before = Contents(.general), saved = dictations
            Self.copied.append(before)
            parts.controller.handle(.start)
            await recorder.feed(sound, atRealSpeed: false)
            window.makeFirstResponder(password)
            try? await Task.sleep(for: .milliseconds(300))
            parts.controller.handle(.stop)
            report("round \(round): saved to History", await wait(10) { self.dictations == saved + 1 })
            try? await Task.sleep(for: .seconds(1))
            report("round \(round): the text is in the password field", !password.stringValue.isEmpty)
            report("round \(round): nothing in the normal field", text.string.isEmpty)
            report("round \(round): the clipboard is the same, byte for byte", await wait(5) { Contents(.general) == before })
        }
    }

    /// `fields`: a dictation into a text field, a password field and made-up pages in Brave and Chrome, with restoring
    /// on and off. Prints what the pill said and whose text is on the clipboard.
    ///
    /// Nothing of the user's is touched: each browser is a copy of its own with an empty profile, started and ended
    /// here and known by its process. It clicks only while that process is in front.
    private func whatStaysWhere() async {
        let earlier = "Made-up text that was copied earlier"
        let name = "uxietranscribe check \(UUID().uuidString.prefix(8))"
        let full = "width:100%;height:80vh"
        let pages: [(kind: String, body: String)] = [
            ("no field", "<p style='\(full)'>A made-up page with no field.</p>"),
            ("text field", "<textarea style='\(full)'></textarea>"),
            ("editor", "<div contenteditable style='\(full)'></div>"),
            ("framed editor", "<iframe style='\(full)' srcdoc=\"<body contenteditable style='height:100vh'></body>\"></iframe>"),
        ]
        for page in pages {
            try? Data("<meta charset=utf-8><title>\(name)</title>\(page.body)".utf8)
                .write(to: folder.appending(path: "\(name) \(page.kind).html"))
        }

        /// That process is in front, with a window of this title.
        func isInFront(_ process: pid_t, _ title: String) -> Bool {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == process,
                let window = Self.element(AXUIElementCreateApplication(process), kAXFocusedWindowAttribute)
            else { return false }
            var found: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &found)
            return (found as? String)?.contains(title) == true
        }
        func brought(_ process: pid_t) async -> Bool {
            await wait(20, every: .milliseconds(200)) {
                if Self.personIsThere { Self.giveUp("NOT FINISHED: someone is using the Mac", self.clipboard, self.folder) }
                FrontApp.bring(process)
                return isInFront(process, name)
            }
        }
        /// A click in the middle of the window that is in front, as someone would before dictating.
        func clickInside(_ process: pid_t) {
            guard isInFront(process, name),
                let window = Self.element(AXUIElementCreateApplication(process), kAXFocusedWindowAttribute)
            else {
                Self.giveUp("STOPPED: this check's browser isn't in front, so nothing was clicked", clipboard, folder)
            }
            var position: CFTypeRef?, size: CFTypeRef?
            AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position)
            AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &size)
            var at = CGPoint.zero, extent = CGSize.zero
            guard let position, let size, AXValueGetValue(position as! AXValue, .cgPoint, &at),
                AXValueGetValue(size as! AXValue, .cgSize, &extent)
            else { return }
            let middle = CGPoint(x: at.x + extent.width / 2, y: at.y + extent.height * 0.55)
            // Another window may float over it, such as a small video of the user's own browser, and take the click.
            // Accessibility doesn't say what is there for Chromium, so the window list is asked, front to back.
            let top = Self.topWindow(at: middle)
            guard top?.process == process else {
                Self.giveUp(
                    "STOPPED: \(top?.name ?? "nothing") (layer \(top?.layer ?? -1)) is over this check's browser, so nothing was clicked",
                    clipboard, folder)
            }
            Self.beforeOwnInput(clipboard, folder)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: middle, mouseButton: .left)?
                    .post(tap: .cgSessionEventTap)
            }
        }

        var targets: [(name: String, open: () async -> Bool, shut: () -> Void)] = [
            ("text field", { await self.front(self.text) }, {}),
            ("password field", { await self.front(self.password) }, {}),
        ]
        for (title, bundle) in [("Brave", "com.brave.Browser"), ("Chrome", "com.google.Chrome")] {
            guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle),
                let program = Bundle(url: app)?.executableURL
            else { continue }
            for page in pages {
                let url = folder.appending(path: "\(name) \(page.kind).html")
                targets.append(
                    (
                        "\(title), \(page.kind)",
                        {
                            // Its own profile, empty; no first-run questions, keychain or sync.
                            let browser = Process()
                            browser.executableURL = program
                            browser.arguments = [
                                "--user-data-dir=\(self.folder.appending(path: "profile \(UUID().uuidString)").path)",
                                "--no-first-run", "--no-default-browser-check", "--use-mock-keychain", "--disable-sync",
                                // It doesn't go online by itself.
                                "--disable-background-networking", "--disable-component-update",
                                url.absoluteString,
                            ]
                            browser.standardOutput = FileHandle.nullDevice
                            browser.standardError = FileHandle.nullDevice
                            guard (try? browser.run()) != nil else { return false }
                            Self.browsers.append(browser)
                            self.hook.expected = browser.processIdentifier
                            guard await brought(browser.processIdentifier) else { return false }
                            try? await Task.sleep(for: .seconds(2))
                            clickInside(browser.processIdentifier)
                            return true
                        }, { Self.endBrowsers() }
                    ))
            }
        }
        let only = LaunchArgument.value(after: "--only")
        for target in targets where only == nil || target.name.hasPrefix(only ?? "") {
            let isPage = target.name.hasPrefix("Brave") || target.name.hasPrefix("Chrome")
            for restore in isPage ? [true] : [true, false] {
                let label = "\(target.name), restore \(restore ? "on" : "off")"
                parts.settings.value.restoreClipboard = restore
                text.string = ""
                password.stringValue = ""
                hook.expected = nil
                guard await target.open() else {
                    report("\(label): brought to the front", false)
                    continue
                }
                try? await Task.sleep(for: .seconds(1))
                if CommandLine.arguments.contains("--probe") {
                    // `--rounds`: ask again and again, as a way counts only if it is right every time.
                    if isPage, let process = hook.expected {
                        for _ in 0..<(LaunchArgument.value(after: "--rounds").flatMap(Int.init) ?? 1) {
                            if Self.personIsThere { Self.giveUp("NOT FINISHED: someone is using the Mac", clipboard, folder) }
                            print("\(label): \(await Self.probe(process))")
                            fflush(stdout)
                        }
                    }
                    target.shut()
                    try? await Task.sleep(for: .seconds(1))
                    break
                }
                let field = FocusedField.current()
                print("\(label): \(Self.focused())")
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(earlier, forType: .string)
                Self.copied.append(Contents(.general))
                await say(sound)
                var said = ""
                _ = await wait(12) {
                    switch self.parts.model.pill {
                    case .message(let sentence): said = sentence
                    case .pasted(let words): said = "Pasted \(words) words"
                    default: break
                    }
                    return !said.isEmpty
                }
                try? await Task.sleep(for: .seconds(3.5))
                let now = NSPasteboard.general.string(forType: .string) ?? ""
                let holds = now == earlier ? "what was there before" : now.contains("quick brown") ? "the dictation" : "something else"
                print("\(label): certainly no text field: \(field.isCertainlyNoTextField ? "yes" : "no") · pill \"\(said)\" · clipboard holds \(holds)")
                let isTypedInto = ["text field", "password field", "editor"].contains { target.name.hasSuffix($0) }
                let copied = said.hasPrefix("Copied too") || said.hasPrefix("Nowhere to paste")
                // A browser that doesn't say what has the focus is unsure: the text counts as pasted, as before.
                if isPage, !isTypedInto, said.hasPrefix("Pasted") {
                    print("\(label): UNSURE, so treated as pasted")
                    target.shut()
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                // Restoring off, a pasted text stays as before.
                report("\(label): the clipboard is right", holds == (isTypedInto && restore ? "what was there before" : "the dictation"))
                report(
                    "\(label): the pill is right",
                    isTypedInto ? said.hasPrefix("Pasted") : copied)
                target.shut()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The topmost window at a point, in screen coordinates from the top left. The Dock and Notification Center each
    /// keep a clear window over a whole screen that lets clicks through; those two are passed over.
    private static func topWindow(at point: CGPoint) -> (process: pid_t, name: String, layer: Int)? {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        for window in windows {
            guard let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                (window[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                let process = window[kCGWindowOwnerPID as String] as? pid_t
            else { continue }
            let id = NSRunningApplication(processIdentifier: process)?.bundleIdentifier
            if id == "com.apple.dock" || id == "com.apple.notificationcenterui",
                NSScreen.screens.contains(where: { $0.frame.size == frame.size })
            {
                continue
            }
            return (process, window[kCGWindowOwnerName as String] as? String ?? "?", window[kCGWindowLayer as String] as? Int ?? 0)
        }
        return nil
    }

    /// What each of the three ways says about the app in front, and how long asking takes.
    private static func probe(_ process: pid_t) async -> String {
        // Only ever a browser this check started, and only while it is in front.
        guard browsers.contains(where: { $0.processIdentifier == process }),
            NSWorkspace.shared.frontmostApplication?.processIdentifier == process
        else { return "not this check's browser in front" }
        let element = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(element, 0.05)
        func describe(_ field: AXUIElement?) -> String {
            guard let field else { return "nothing" }
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role)
            var yes = DarwinBoolean(false)
            AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &yes)
            var ancestor: CFTypeRef?
            AXUIElementCopyAttributeValue(field, "AXEditableAncestor" as CFString, &ancestor)
            return "\(role as? String ?? "no role")\(yes.boolValue ? ", settable" : "")\(ancestor != nil ? ", in an editor" : "")"
        }
        func paste() -> String {
            guard let bar = Self.element(element, kAXMenuBarAttribute) else { return "no menu bar" }
            func children(_ of: AXUIElement) -> [AXUIElement] {
                var value: CFTypeRef?
                AXUIElementCopyAttributeValue(of, kAXChildrenAttribute as CFString, &value)
                return value as? [AXUIElement] ?? []
            }
            for menu in children(bar) {
                for item in children(menu).flatMap(children) {
                    var key: CFTypeRef?, with: CFTypeRef?, enabled: CFTypeRef?
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdCharAttribute as CFString, &key)
                    AXUIElementCopyAttributeValue(item, kAXMenuItemCmdModifiersAttribute as CFString, &with)
                    guard key as? String == "V", (with as? Int ?? 0) == 0 else { continue }
                    AXUIElementCopyAttributeValue(item, kAXEnabledAttribute as CFString, &enabled)
                    return (enabled as? Bool) == true ? "enabled" : "greyed out"
                }
            }
            return "not found"
        }
        var began = ContinuousClock.now
        func took() -> Int {
            defer { began = .now }
            return Int(began.duration(to: .now) / .milliseconds(1))
        }
        let one = describe(Self.element(element, kAXFocusedUIElementAttribute))
        let oneTook = took()
        let two = paste()
        let twoTook = took()
        var switched: [(name: String, was: CFBoolean)] = []
        for name in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, name as CFString, &value)
            let was: CFBoolean = (value as? Bool) == true ? kCFBooleanTrue : kCFBooleanFalse
            if AXUIElementSetAttributeValue(element, name as CFString, kCFBooleanTrue) == .success {
                switched.append((name, was))
            }
        }
        try? await Task.sleep(for: .seconds(1))
        began = .now
        let three = describe(Self.element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute))
        let threeTook = took()
        for (name, was) in switched { AXUIElementSetAttributeValue(element, name as CFString, was) }
        return "1 app's focus: \(one) (\(oneTook) ms) · 2 Paste: \(two) (\(twoTook) ms) · 3 switched on \(switched.count): \(three) (\(threeTook) ms)"
    }

    /// What the focused element says it is: its role, and whether text in it can be changed.
    private static func focused() -> String {
        guard let field = element(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute) else { return "nothing focused" }
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &role)
        let settable = [kAXValueAttribute, kAXSelectedTextAttribute].map { attribute in
            var yes = DarwinBoolean(false)
            let code = AXUIElementIsAttributeSettable(field, attribute as CFString, &yes).rawValue
            return "\(attribute) \(code == 0 ? (yes.boolValue ? "settable" : "fixed") : "error \(code)")"
        }
        return "\(role as? String ?? "no role") · \(settable.joined(separator: " · "))"
    }

    private static func element(_ of: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(of, attribute as CFString, &value) == .success, let value,
            CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        return (value as! AXUIElement)
    }

    private func panelDoesNotCatchThePaste() async {
        guard let other = await OtherApp.open(in: folder) else { return report("TextEdit is in front", false) }
        for round in 1...5 {
            let before = await other.length()
            parts.controller.handle(.start)
            await recorder.feed(sound, atRealSpeed: false)
            parts.controller.handle(.stop)
            // Straight away, while the text is still on its way.
            let opened = pressMenuBarIcon()
            report("round \(round): the panel opened while transcribing", opened)
            report("round \(round): the text arrived in TextEdit", await wait(10) { await other.length() > before })
            // The panel ignores a click right after it was closed.
            try? await Task.sleep(for: .milliseconds(800))
        }
        other.close()
    }

    /// How long another app could wait for the text, because macOS asks for it on this app's main thread.
    /// Each text is followed from the dictation to TextEdit.
    private func mainThreadStaysFree() async {
        guard let other = await OtherApp.open(in: folder) else { return report("TextEdit is in front", false) }
        let watch = MainThreadWatch()
        var longest = 0.0, arrived = 0
        for round in 1...20 {
            let before = await other.length(), sent = hook.sent, saved = dictations
            recorder.usesMicrophone = false
            // The next recording opens the real microphone at the moment the text goes out.
            hook.then = { [unowned self] in
                watch.begin()
                recorder.usesMicrophone = true
                DispatchQueue.main.async { MainActor.assumeIsolated { self.parts.controller.handle(.start) } }
            }
            await say(sound)
            let isThere = await wait(10) { await other.length() > before }
            let waited = watch.end()
            longest = max(longest, waited)
            if isThere { arrived += 1 }
            let isSaved = await wait(5) { self.dictations == saved + 1 }
            let after = await other.length()
            print(
                "round \(round): sent \(hook.sent - sent), arrived \(isThere ? "yes" : "NO") (\(before) to \(after) characters in TextEdit), saved \(isSaved ? "yes" : "NO"), main thread wait \(Int(waited)) ms"
            )
            fflush(stdout)
            hook.then = {}
            try? await Task.sleep(for: .milliseconds(300))
            parts.controller.handle(.discard)
            try? await Task.sleep(for: .milliseconds(700))
        }
        print("dictated 20, sent \(hook.sent), arrived \(arrived), saved \(dictations), characters in TextEdit at the end \(await other.length())")
        report("every text arrived and was saved", hook.sent == 20 && arrived == 20 && dictations == 20)
        other.close()
        print(String(format: "longest main thread wait while a text was on its way: %.0f ms", longest))
        report("never more than 100 ms", longest <= 100)
    }

    private func historyKeepsFive() async {
        guard await front(text) else { return report("the test window is in front", false) }
        for n in 1...7 {
            await say(sound)
            if await !wait(10, until: { self.dictations == n }) { report("dictation \(n) saved", false) }
        }
        let texts = (try? parts.store?.recent(100).count) ?? 0
        print("dictations counted: \(dictations), texts kept: \(texts)")
        report("seven counted, five kept", dictations == 7 && texts == 5)
    }

    /// The first run, from nothing done to a sentence pasted into the setup window.
    private func setup() async {
        parts.start(listens: true)
        guard await wait(120, until: { await self.parts.engine.isReady() }) else { return report("model is ready", false) }
        report("setup shows on the first run", !parts.setupIsFinished && NSApp.windows.contains { $0.isVisible && $0.title.hasPrefix("Set up") })
        // F19: a real key event for the permission step, which does nothing in any app.
        for down in [true, false] { CGEvent(keyboardEventSource: nil, virtualKey: 80, keyDown: down)?.post(tap: .cgSessionEventTap) }
        report("four steps done, one left", await wait(20) { self.parts.setupStepsDone == 4 } && !parts.setupIsFinished)
        func field(_ view: NSView?) -> NSView? {
            if let text = view as? NSTextField, text.isEditable { return text }
            if let text = view as? NSTextView, text.isEditable { return text }
            return view?.subviews.lazy.compactMap(field).first
        }
        let setupWindow = NSApp.windows.first { $0.isVisible && $0.title.hasPrefix("Set up") }
        guard let sentence = field(setupWindow?.contentView) else { return report("the sentence field is there", false) }
        guard let setupWindow, await comesToFront(setupWindow) else {
            return report("the setup window is in front", false)
        }
        setupWindow.makeFirstResponder(sentence)
        await say(sound)
        report(
            "the sentence appears in the setup window",
            await wait(10) { !((sentence as? NSTextField)?.stringValue ?? (sentence as? NSTextView)?.string ?? "").isEmpty })
        report("setup is finished", await wait(10) { self.parts.setupIsFinished })
        print("setup window \(setupWindow.windowNumber)")
        fflush(stdout)
        try? await Task.sleep(for: .seconds(4))
        clipboard.put(on: .general)
    }

    /// Each page in light and dark with made-up texts, "Delete all" with its question, and Settings closed halfway.
    /// Everything stays far off the screen and the app can't take the focus. For each picture it prints
    /// `shoot <name> <window>` and waits until the file `<name>.done` appears in `--shots <folder>`.
    private func pages() async {
        guard let shots = LaunchArgument.value(after: "--shots").map({ URL(filePath: $0) }) else { return report("--shots", false) }
        NSApp.setActivationPolicy(.prohibited)
        let made = [
            "The harbour walk starts at nine, so bring a warm coat.", "Seven sailors sing by the old lighthouse.",
            "Remember to water the plants before the weekend.", "The quick brown fox jumps over the lazy dog.",
            "A short note about the blue bicycle.",
        ]
        for (n, words) in made.enumerated() {
            try? parts.store?.save(
                Dictation(
                    id: UUID(), createdAt: Date(timeIntervalSinceNow: Double(n - 5) * 9_000), seconds: 6,
                    words: words.split(separator: " ").count, text: words))
        }
        parts.start(listens: false)
        func hide() { for window in NSApp.windows where window.styleMask.contains(.titled) { window.setFrameOrigin(NSPoint(x: -6_000, y: 200)) } }
        func shoot(_ name: String, _ window: NSWindow?) async {
            print("shoot \(name) \(window?.windowNumber ?? 0)")
            fflush(stdout)
            report("picture of \(name)", await wait(10) { FileManager.default.fileExists(atPath: shots.appending(path: "\(name).done").path) })
        }
        // macOS doesn't draw a sheet that is off the screen, so the app draws this one itself.
        func draw(_ name: String, _ window: NSWindow?) {
            let view = window?.contentView?.superview ?? window?.contentView
            let bitmap = view.flatMap { view in
                view.bitmapImageRepForCachingDisplay(in: view.bounds).map { view.cacheDisplay(in: view.bounds, to: $0); return $0 }
            }
            var shades: Set<Int> = []
            if let bitmap {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 3) {
                    for y in stride(from: 0, to: bitmap.pixelsHigh, by: 3) {
                        let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                        shades.insert(Int((color?.brightnessComponent ?? 0) * 50) * 100 + Int((color?.alphaComponent ?? 0) * 50))
                    }
                }
                try? bitmap.representation(using: .png, properties: [:])?.write(to: shots.appending(path: "\(name).png"))
            }
            report("picture of \(name), not blank", shades.count > 5)
        }
        var page: NSWindow? { NSApp.windows.first { $0.isVisible && $0.styleMask.contains(.titled) && $0.sheetParent == nil } }
        hide()
        for look in [NSAppearance.Name.aqua, .darkAqua] {
            NSApp.appearance = NSAppearance(named: look)
            let name = look == .aqua ? "light" : "dark"
            for which in [Page.home, .files, .models, .settings] {
                parts.show(which)
                hide()
                try? await Task.sleep(for: .seconds(1))
                await shoot("\(which)-\(name)", page)
                guard which == .home else { continue }
                report("Delete all can be pressed", await Self.press("Delete all"))
                report("it asks first", await wait(5) { page?.attachedSheet != nil })
                try? await Task.sleep(for: .milliseconds(600))
                draw("delete-all-\(name)", page?.attachedSheet)
                report("Cancel can be pressed", await Self.press("Cancel"))
                report("nothing was deleted", await wait(5) { page?.attachedSheet == nil } && (try? parts.store?.recent(10).count) == 5)
            }
        }
        report("Change can be pressed", await Self.press("Change"))
        report("the shortcut is paused while Settings asks for a new one", await wait(3) { self.parts.tap.isPaused })
        page?.close()
        report("closing Settings halfway switches it back on", await wait(3) { !self.parts.tap.isPaused })
        report("the app never took the focus", !NSApp.isActive)
    }

    /// Presses a button by its label through macOS's accessibility. For its own windows that runs on the calling thread,
    /// so it has to be the main one.
    private static func press(_ label: String) async -> Bool {
        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        func read<T>(_ element: AXUIElement, _ attribute: String) -> T? {
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value as? T : nil
        }
        func find(_ element: AXUIElement, _ depth: Int = 0) -> AXUIElement? {
            let texts = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { read(element, $0) as String? }
            if (read(element, kAXRoleAttribute) as String?) == kAXButtonRole, texts.contains(label) { return element }
            guard depth < 25 else { return nil }
            for child in (read(element, kAXChildrenAttribute) as [AXUIElement]?) ?? [] {
                if let found = find(child, depth + 1) { return found }
            }
            return nil
        }
        for _ in 0..<20 {
            for window in (read(app, kAXWindowsAttribute) as [AXUIElement]?) ?? [] {
                if let button = find(window) { return AXUIElementPerformAction(button, kAXPressAction as CFString) == .success }
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    /// Without a model on the Mac, a press opens setup and records nothing. Off the screen and without the focus.
    private static func gate() async {
        NSApp.setActivationPolicy(.prohibited)
        let folder = URL.temporaryDirectory.appending(path: "uxietranscribe-self-test-\(UUID().uuidString)")
        let recorder = FedRecorder()
        let parts = AppParts(
            places: .other(folder, models: folder.appending(path: "Models")), recorder: recorder, prepareMicrophone: { _ in },
            sendPaste: {})
        parts.start(listens: false)
        var setup: NSWindow? { NSApp.windows.first { $0.title.hasPrefix("Set up") } }
        func check(_ name: String, _ ok: Bool) {
            print("\(name): \(ok ? "yes" : "NO")")
            fflush(stdout)
        }
        func press() async {
            setup?.setFrameOrigin(NSPoint(x: -6_000, y: 200))
            parts.shortcut(.start)
            setup?.setFrameOrigin(NSPoint(x: -6_000, y: 200))
            try? await Task.sleep(for: .milliseconds(700))
        }
        try? await Task.sleep(for: .seconds(1))
        check("setup is closed at first", !parts.setupIsOpen)
        await press()
        check("a press opens setup", parts.setupIsOpen)
        check("it records nothing", !parts.model.isRecording)
        await press()
        check("a press inside setup does nothing", parts.setupIsOpen && !parts.model.isRecording)
        setup?.close()
        try? await Task.sleep(for: .milliseconds(300))
        check("setup is closed again", !parts.setupIsOpen)
        await press()
        check("the next press opens it again", parts.setupIsOpen && !parts.model.isRecording)
        check("the app never took the focus", !NSApp.isActive)
        cleanUp(folder)
    }

    // MARK: Helpers

    private var dictations: Int {
        (try? parts.store?.report(now: Date()).lastSevenDays.reduce(0) { $0 + $1.dictations }) ?? 0
    }

    private func say(_ sound: [Float]) async {
        parts.controller.handle(.start)
        await recorder.feed(sound, atRealSpeed: false)
        parts.controller.handle(.stop)
    }

    private func front(_ view: NSView) async -> Bool {
        if Self.watchesForPeople, Self.personIsThere { Self.giveUp("NOT FINISHED: someone is using the Mac", clipboard, folder) }
        let isFront = await comesToFront(window)
        window.makeFirstResponder(view)
        return isFront
    }

    /// macOS doesn't always let an app that was opened from a script come forward by itself. With full access it can.
    private func comesToFront(_ window: NSWindow) async -> Bool {
        for _ in 0..<10 {
            if NSApp.isActive, window.isKeyWindow { return true }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            if await wait(0.5, until: { NSApp.isActive && window.isKeyWindow }) { return true }
            FrontApp.bring(ProcessInfo.processInfo.processIdentifier)
            if await wait(1, until: { NSApp.isActive && window.isKeyWindow }) { return true }
        }
        return false
    }

    /// The same as a click on the icon.
    private func pressMenuBarIcon() -> Bool {
        guard let button = parts.menuBarButton, let action = button.action else { return false }
        let before = NSApp.windows.filter(\.isVisible).count
        NSApp.sendAction(action, to: button.target, from: button)
        return NSApp.windows.filter(\.isVisible).count > before
    }

    private func wait(
        _ seconds: Double, every pause: Duration = .milliseconds(10), until done: () async -> Bool
    ) async -> Bool {
        let end = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < end {
            if await done() { return true }
            try? await Task.sleep(for: pause)
        }
        return await done()
    }

    private func report(_ check: String, _ ok: Bool) {
        if !ok { failures += 1 }
        print("\(check): \(ok ? "yes" : "NO")")
        fflush(stdout)
    }

    private func showWindow() {
        password.placeholderString = "Password field"
        password.frame = NSRect(x: 20, y: 20, width: 520, height: 24)
        text.frame.origin = NSPoint(x: 20, y: 70)
        text.isRichText = false
        let content = NSView(frame: window.contentLayoutRect)
        content.addSubview(text)
        content.addSubview(password)
        window.contentView = content
        window.title = "Self-test: please leave the keyboard alone"
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}

/// Made-up speech, in memory, as 16 kHz mono. Empty if it fails or takes longer than 30 seconds.
@MainActor enum Voice {
    /// `by` is the name of a voice of this Mac; nil is its usual one.
    static func says(_ words: String, by name: String? = nil) async -> [Float] {
        let (buffers, feed) = AsyncStream.makeStream(of: Buffer.self)
        let speaker = AVSpeechSynthesizer(), ending = Ending(feed)
        speaker.delegate = ending
        // The empty buffer that should mark the end doesn't always come, so the delegate decides.
        let utterance = AVSpeechUtterance(string: words)
        if let name {
            guard let voice = AVSpeechSynthesisVoice.speechVoices().first(where: { $0.name.hasPrefix(name) && $0.language.hasPrefix("en") })
            else { return [] }
            utterance.voice = voice
        }
        speaker.write(utterance) { buffer in
            if let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 { feed.yield(Buffer(pcm: pcm)) }
        }
        let timer = Task {
            try? await Task.sleep(for: .seconds(30))
            feed.finish()
        }
        var all: [AVAudioPCMBuffer] = []
        for await buffer in buffers { all.append(buffer.pcm) }
        timer.cancel()
        withExtendedLifetime((speaker, ending)) {}
        return converted(all)
    }

    private struct Buffer: @unchecked Sendable { let pcm: AVAudioPCMBuffer }

    private final class Ending: NSObject, AVSpeechSynthesizerDelegate {
        private let feed: AsyncStream<Buffer>.Continuation
        init(_ feed: AsyncStream<Buffer>.Continuation) { self.feed = feed }
        nonisolated func speechSynthesizer(_: AVSpeechSynthesizer, didFinish _: AVSpeechUtterance) { feed.finish() }
        nonisolated func speechSynthesizer(_: AVSpeechSynthesizer, didCancel _: AVSpeechUtterance) { feed.finish() }
    }

    private static func converted(_ all: [AVAudioPCMBuffer]) -> [Float] {
        guard let format = all.first?.format,
            let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
            let converter = AVAudioConverter(from: format, to: target)
        else { return [] }
        let frames = all.reduce(0) { $0 + Double($1.frameLength) } * 16_000 / format.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(frames) + 1_024) else { return [] }
        nonisolated(unsafe) var next = all.makeIterator()
        converter.convert(to: out, error: nil) { _, status in
            let buffer = next.next()
            status.pointee = buffer == nil ? .endOfStream : .haveData
            return buffer
        }
        return Array(UnsafeBufferPointer(start: out.floatChannelData![0], count: Int(out.frameLength)))
    }
}

/// Hands over given sound as if it came from a microphone.
@MainActor final class FedRecorder: Recording {
    var onSamples: (@Sendable ([Float]) -> Void)? { didSet { microphone.onSamples = onSamples } }
    var onInterrupted: (() -> Void)?
    /// Opens the real microphone for the next recording. Its sound goes the usual way and is then thrown away.
    var usesMicrophone = false
    private(set) var seconds = 0.0
    private let microphone = Recorder()
    private var isMicrophoneOpen = false

    func start(microphoneUID: String?) throws -> String {
        seconds = 0
        guard usesMicrophone else { return "Self-test" }
        isMicrophoneOpen = true
        return try microphone.start(microphoneUID: microphoneUID)
    }

    func startAnother() throws -> String { try microphone.startAnother() }

    func stop() async {
        guard isMicrophoneOpen else { return }
        isMicrophoneOpen = false
        await microphone.stop()
    }

    func feed(_ sound: [Float], atRealSpeed: Bool) async {
        seconds = Double(sound.count) / 16_000
        let began = ContinuousClock.now
        for start in stride(from: 0, to: sound.count, by: 1_600) {
            if atRealSpeed {
                try? await Task.sleep(until: began + .seconds(Double(start + 1_600) / 16_000), clock: .continuous)
            }
            onSamples?(Array(sound[start..<min(start + 1_600, sound.count)]))
        }
    }
}

/// Everything on a clipboard, to compare it and to put it back.
@MainActor private struct Contents: Equatable {
    private let items: [[String: Data]]

    init(_ board: NSPasteboard) {
        items = (board.pasteboardItems ?? []).map { item in
            // The app's own text says so. Reading it here would count as the app in front having read it.
            if item.types.contains(.init("org.nspasteboard.TransientType")) { return ["transient": Data()] }
            return Dictionary(uniqueKeysWithValues: item.types.map { ($0.rawValue, item.data(forType: $0) ?? Data()) })
        }
    }

    func put(on board: NSPasteboard) {
        board.prepareForNewContents(with: .currentHostOnly)
        board.writeObjects(
            items.map { saved in
                let item = NSPasteboardItem()
                for (type, data) in saved { item.setData(data, forType: .init(type)) }
                return item
            })
    }
}

private enum FrontApp {
    static func bring(_ process: pid_t) {
        let element = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(element, 0.5)
        AXUIElementSetAttributeValue(element, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    }
}

/// An empty TextEdit document, to paste into another app.
@MainActor final class OtherApp {
    private let app: NSRunningApplication

    /// A new name each time, so an older document is never taken for this one.
    private static let name = "uxietranscribe self-test \(UUID().uuidString.prefix(8))"

    /// TextEdit is in front, with this test's own document and no other.
    static var isInFront: Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.bundleIdentifier == "com.apple.TextEdit" else { return false }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.05)
        var window: CFTypeRef?, title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedWindowAttribute as CFString, &window) == .success,
            let window, CFGetTypeID(window) == AXUIElementGetTypeID()
        else { return false }
        AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title)
        return (title as? String)?.hasPrefix(name) ?? false
    }

    static func open(in folder: URL) async -> OtherApp? {
        let file = folder.appending(path: "\(Self.name).txt")
        guard (try? Data().write(to: file)) != nil,
            let editor = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit")
        else { return nil }
        guard let app = try? await NSWorkspace.shared.open([file], withApplicationAt: editor, configuration: .init()) else {
            return nil
        }
        let other = OtherApp(app)
        for n in 0..<100 {
            if n % 20 == 19 { FrontApp.bring(app.processIdentifier) }
            if isInFront, await other.text() != nil { return other }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    private init(_ app: NSRunningApplication) {
        self.app = app
    }

    /// How much text there is. Only the length is ever used.
    func length() async -> Int { await text()?.count ?? 0 }

    /// Asked away from the main thread: TextEdit may itself be waiting for our main thread to hand over a text.
    private func text() async -> String? {
        let process = app.processIdentifier
        return await Task.detached { Self.text(of: process) }.value
    }

    private nonisolated static func text(of process: pid_t) -> String? {
        let element = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(element, 0.5)
        var field: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &field) == .success,
            let field, CFGetTypeID(field) == AXUIElementGetTypeID()
        else { return nil }
        var text: CFTypeRef?
        AXUIElementCopyAttributeValue(field as! AXUIElement, kAXValueAttribute as CFString, &text)
        return text as? String
    }

    /// ⌘W closes this check's own document and nothing else, and only while it is the one in front; otherwise it is
    /// left open. TextEdit is never quit: it may hold other documents.
    func close() {
        guard Self.isInFront else { return print("The check's TextEdit document was left open.") }
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 13, keyDown: down)
            event?.flags = .maskCommand
            event?.setIntegerValueField(.eventSourceUserData, value: OwnKeys.marker)
            event?.post(tap: .cgSessionEventTap)
        }
    }
}

/// The longest time a piece of work had to wait for the main thread.
final class MainThreadWatch: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (isOn: false, longest: 0.0, over: 0))

    func begin() {
        state.withLock { $0 = (true, 0, $0.over) }
        Thread.detachNewThread { [state] in
            while state.withLock({ $0.isOn }) {
                let asked = ContinuousClock.now
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                answered.wait()
                let waited = asked.duration(to: .now) / .milliseconds(1)
                state.withLock {
                    guard $0.isOn else { return }
                    $0.longest = max($0.longest, waited)
                    if waited > 100 { $0.over += 1 }
                }
                usleep(1_000)
            }
        }
    }

    /// How many waits were over 100 ms, in all.
    var over: Int { state.withLock { $0.over } }

    func end() -> Double {
        state.withLock {
            $0.isOn = false
            return $0.longest
        }
    }
}
