import AppKit
import Contracts
import Storage
import SwiftUI
import Testing

@testable import Screens

/// The folders as they are drawn: what answers the pointer, what VoiceOver gets, and how quick the list stays.
@MainActor @Suite(.serialized) struct FoldersLookTests {
    private static func meeting(_ name: String) -> Meeting {
        Meeting(
            id: UUID(), name: name, startedAt: Date(), seconds: 60, hasVideo: false, missing: [], stopReason: nil,
            state: .done, turns: [], peaksMe: [], peaksThem: [], leftOut: [], triedByItself: false)
    }

    private static func page(meetings: Int, folders names: [String]) throws -> (
        MeetingsModel, FoldersModel, FoldersModelTests.Scratch
    ) {
        let data = FoldersModelTests.Scratch()
        let folders = FoldersModel(store: try data.store())
        for name in names {
            folders.startNew()
            folders.typed = name
            folders.keepName()
        }
        let library = Library()
        library.meetings = (0..<meetings).map { meeting("Made-up meeting \($0)") }
        return (MeetingsModel(library: library, actions: MeetingActions(), folders: folders), folders, data)
    }

    /// The elements VoiceOver is given, all of them.
    private static func elements(_ element: NSObject, depth: Int = 0) -> [NSObject] {
        func ask(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() : nil
        }
        let children = depth > 40 ? [] : (ask("accessibilityChildren") as? [NSObject] ?? [])
        return [element] + children.flatMap { elements($0, depth: depth + 1) }
    }

    private static func text(_ element: NSObject, _ name: String) -> String? {
        let selector = NSSelectorFromString(name)
        return element.responds(to: selector) ? element.perform(selector)?.takeUnretainedValue() as? String : nil
    }

    @Test func voiceOverHearsAFolderAndCanDoWhatARightClickDoes() async throws {
        let (model, folders, data) = try Self.page(meetings: 1, folders: ["Client"])
        _ = data
        folders.put(model.library.meetings[0].id, in: folders.folders[0].id)
        VoiceOver.on()
        defer { VoiceOver.off() }
        let drawn = Drawn(MeetingsPage(model: model), width: 1_080, height: 640)
        defer { drawn.close() }
        try await drawn.read(until: "Client")
        func folder() throws -> NSObject {
            let all = Self.elements(try #require(drawn.window.contentView))
            return try #require(all.first { Self.text($0, "accessibilityLabel") == "Client" }, "no folder")
        }
        #expect(Self.text(try folder(), "accessibilityValue") == "open, 1")
        let actions = try #require(
            try folder().value(forKey: "accessibilityCustomActions") as? [NSAccessibilityCustomAction])
        #expect(actions.map(\.name).sorted() == ["Delete folder", "Rename folder"])
        _ = try folder().perform(NSSelectorFromString("accessibilityPerformPress"))
        await eventually { folders.folders[0].isOpen == false }
        try await drawn.read()
        #expect(Self.text(try folder(), "accessibilityValue") == "closed, 1")
    }

    /// Everything new in the list takes the hover fill, and the rest doesn't answer. The list is pointed at without
    /// its page: in a window off the screen nothing inside the page's scrolling list answers, new or old.
    @Test func everyNewControlInTheListAnswersThePointer() async throws {
        let (model, folders, data) = try Self.page(meetings: 2, folders: ["Client", "Empty"])
        _ = data
        let ids = model.library.meetings.map(\.id)
        folders.put(ids[0], in: folders.folders[0].id)
        let list = VStack(spacing: 1) {
            FolderList(folders: folders, items: ids, others: [], word: "file") { id in
                Row(name: id == ids[0] ? "Made-up inside" : "Made-up loose")
            }
        }
        let shown = try await HoverTests.Pointing(
            list.frame(width: 240).frame(maxHeight: .infinity, alignment: .top).background(Color.sky)
                .foregroundStyle(Color.ink), width: 240, height: 420)
        defer { shown.close() }
        func answers(_ words: String) async throws -> Bool {
            let box = try await shown.find(words)
            try await shown.away()
            let before = try shown.pixels()
            try await shown.settle(at: CGPoint(x: box.midX, y: box.midY)) { try shown.pixels() != before }
            return try shown.pixels() != before
        }
        for words in ["New folder", "Client", "Empty", "Made-up inside", "Made-up loose"] {
            #expect(try await answers(words), "\(words)")
        }
        #expect(try await !answers("Nothing in here yet"), "nothing to click there")
    }

    private struct Row: View {
        let name: String
        @Namespace private var marker

        var body: some View { ListRow(title: name, detail: "Today", isChosen: false, marker: marker) {} }
    }

    /// Every line of the two new menus shows the hand as the pointer moves on it, and every line is one of them.
    @Test func theMenusLinesShowTheHand() throws {
        let (_, folders, data) = try Self.page(meetings: 1, folders: ["Client"])
        _ = data
        let item = UUID()
        folders.put(item, in: folders.folders[0].id)
        defer { NSCursor.arrow.set() }
        for (menu, titles) in [
            (folders.menu(for: folders.folders[0]), ["Rename folder", "Delete folder"]),
            (folders.moveMenu(for: item), ["Client", "No folder", "New folder"]),
        ] {
            let view = PopMenuView(menu)
            #expect(view.rows.map(\.item.title) == titles)
            for row in view.rows {
                NSCursor.arrow.set()
                let move = try #require(
                    NSEvent.mouseEvent(
                        with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                        context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
                row.mouseMoved(with: move)
                #expect(NSCursor.current === NSCursor.pointingHand, "\(row.item.title)")
            }
        }
    }

    /// macOS gives no way to ask a SwiftUI view for its pointer (`NoticeTests`), so this reads where the new
    /// controls are made: each button takes the style that sets the hand.
    @Test func everyNewButtonInTheListHasTheHand() throws {
        let source = try NoticeTests.source("Sources/Screens/Window/FolderList.swift")
        let buttons = source.components(separatedBy: "Button {").count + source.components(separatedBy: "Button(action:").count - 2
        #expect(buttons == 2, "New folder and a folder; a new button needs its hand and a line here")
        #expect(source.components(separatedBy: ".buttonStyle(.bare)").count - 1 == buttons)
    }

    /// A name cut off with dots is whole under a resting pointer.
    @Test func aFoldersWholeNameIsItsHelp() throws {
        #expect(try NoticeTests.source("Sources/Screens/Window/FolderList.swift").contains(".help(folder.name)"))
    }

    /// Read the same way, since no event handed to a window off the screen makes SwiftUI set a pointer: every field
    /// that appears takes the keyboard through the one place that also says its pointer.
    @Test func everyFieldThatAppearsSaysItsPointer() throws {
        let said = try NoticeTests.source("Sources/Screens/Parts/TakesKeyboard.swift")
        #expect(said.contains(".pointerStyle(.horizontalText)"))
        for name in ["FolderList", "ReaderHeader", "NameField", "SpeakersSettings"] {
            let source = try NoticeTests.source("Sources/Screens/Window/\(name).swift")
            let fields = source.components(separatedBy: "TextField(").count - 1
            #expect(fields == 1, "\(name)")
            #expect(source.components(separatedBy: ".takesKeyboard()").count - 1 == fields, "\(name)")
        }
    }

    /// With macOS's keyboard navigation: Tab reaches a folder, Space opens and shuts it, Control and Return open
    /// what a right click opens, and Delete asks to delete it.
    @Test(.keyWindow, .enabled(if: NSApplication.shared.isFullKeyboardAccessEnabled))
    func aFolderIsWorkedByTheKeyboard() async throws {
        let (_, folders, data) = try Self.page(meetings: 0, folders: ["Client"])
        _ = data
        let list = VStack { FolderList(folders: folders, items: [], others: [], word: "file") { _ in EmptyView() } }
        let drawn = Drawn(list.frame(width: 240), width: 240, height: 200, takesKey: true)
        defer { drawn.close() }
        // As in `RingAndHandTests`: a test's window gets the keyboard only in an app that may be active.
        _ = NSApplication.shared.setActivationPolicy(.accessory)
        let opener = Drawn(Color.clear, width: 2, height: 2, takesKey: true)
        defer { opener.close() }
        opener.window.alphaValue = 0.01
        opener.window.setFrameOrigin(NSPoint(x: 40, y: 40))
        opener.window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        drawn.window.makeKeyAndOrderFront(nil)
        await eventually { drawn.window.isKeyWindow }
        try #require(drawn.window.isKeyWindow)
        try await drawn.read(until: "Client")
        func press(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                NSApp.sendEvent(
                    try #require(
                        NSEvent.keyEvent(
                            with: type, location: .zero, modifierFlags: flags,
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: drawn.window.windowNumber,
                            context: nil, characters: characters, charactersIgnoringModifiers: characters,
                            isARepeat: false, keyCode: code)))
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        // "New folder" has the keyboard first, one Tab on the folder.
        try await press(48, "\t")
        try await press(49, " ")
        await eventually { folders.folders[0].isOpen == false }
        #expect(folders.folders[0].isOpen == false, "Space")
        try await press(36, "\r", .control)
        await eventually { drawn.window.childWindows?.first != nil }
        let menu = drawn.window.childWindows?.first?.contentView as? PopMenuView
        #expect(menu?.rows.map(\.item.title) == ["Rename folder", "Delete folder"], "Control and Return")
        try await press(53, "\u{1B}")
        await eventually { drawn.window.childWindows?.isEmpty != false }
        try await press(51, "\u{7F}")
        await eventually { folders.deleting != nil }
        #expect(folders.deleting == folders.folders[0].id, "Delete")
    }

    /// 500 items in 30 folders: the longest the main thread is held by the page opening, by one step of a scroll and
    /// by a folder shutting or opening. Each is timed in one piece with no wait in it, so no other test gets in between.
    @Test func fiveHundredItemsInThirtyFoldersStayQuick() async throws {
        let (model, folders, data) = try Self.page(meetings: 500, folders: (1...30).map { "Folder \($0)" })
        _ = data
        for (n, meeting) in model.library.meetings.enumerated() where n % 31 != 30 {
            folders.put(meeting.id, in: folders.folders[n % 31].id)
        }
        // What is paid once, in any app, is paid first.
        let (small, _, other) = try Self.page(meetings: 1, folders: ["One"])
        _ = other
        let warm = Drawn(MeetingsPage(model: small), width: 1_080, height: 640)
        try await warm.settle()
        warm.close()

        let clock = ContinuousClock()
        var load = [0.0, 0, 0]
        getloadavg(&load, 3)
        // Far more work waiting than the Mac has cores says nothing about the page: the times are only printed then.
        let counts = load[0] < Double(ProcessInfo.processInfo.activeProcessorCount) * 3
        var drawn: Drawn?
        defer { drawn?.close() }
        func held(_ work: () -> Void) -> Duration {
            clock.measure {
                work()
                drawn?.window.layoutIfNeeded()
                drawn?.window.displayIfNeeded()
            }
        }
        func check(_ name: String, _ worst: Duration) {
            print("QUICK \(name): \(worst), load \(Int(load[0]))")
            if counts { #expect(worst < .milliseconds(100), "\(name)") }
        }
        check("open", held { drawn = Drawn(MeetingsPage(model: model), width: 1_080, height: 640) })
        try await drawn?.read(until: "Folder 1")
        #expect(drawn?.shows("Folder 1") == true, "the list is there")
        func lists(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(lists)
        }
        let content = try #require(drawn?.window.contentView)
        let list = try #require(
            lists(content).min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX })
        var worst = Duration.zero
        for step in 1...40 {
            let height = list.documentView?.frame.height ?? 0
            worst = max(
                worst,
                held {
                    list.contentView.scroll(to: CGPoint(x: 0, y: (height - list.bounds.height) * CGFloat(step) / 40))
                    list.reflectScrolledClipView(list.contentView)
                })
            try await Task.sleep(for: .milliseconds(20))
        }
        check("scroll", worst)
        #expect(list.contentView.bounds.origin.y > 1_000, "it went down the list")
        list.contentView.scroll(to: .zero)
        try await Task.sleep(for: .milliseconds(300))
        worst = .zero
        for folder in folders.folders.prefix(6) {
            for _ in 0..<2 {
                worst = max(worst, held { folders.toggle(folder.id) })
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        check("close and open a folder", worst)
    }
}
