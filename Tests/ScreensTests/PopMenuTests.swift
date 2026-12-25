import AppKit
import Testing

@testable import Screens

/// The white menu of `docs/mockup-9.html#meet:menu`. It never takes the keyboard from its window, nor do these tests.
@MainActor @Suite(.timeLimit(.minutes(5)), .serialized) struct PopMenuTests {
    /// What was chosen, in order.
    final class Chosen: NSObject {
        var titles: [String] = []
        @objc func choose(_ item: NSMenuItem) { titles.append(item.title) }
    }

    /// Rename, Find speakers (off), a line, Delete.
    static func menu(_ chosen: Chosen) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: #selector(Chosen.choose), keyEquivalent: "")
            item.target = chosen
            item.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: nil)
            menu.addItem(item)
            return item
        }
        _ = item("Rename")
        item("Find speakers").isEnabled = false
        menu.addItem(.separator())
        item("Delete").identifier = .destructive
        return menu
    }

    private func key(_ code: UInt16) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    private let down: UInt16 = 125, up: UInt16 = 126, enter: UInt16 = 36, escape: UInt16 = 53, tab: UInt16 = 48

    /// A window well away from the screens, with a button near its top right corner.
    private func window() -> (NSWindow, NSView) {
        let window = NSWindow(
            contentRect: CGRect(x: -4000, y: -4000, width: 800, height: 600), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let button = NSView(frame: CGRect(x: 730, y: 540, width: 30, height: 30))
        window.contentView?.addSubview(button)
        window.orderFrontRegardless()
        return (window, button)
    }

    @Test func theArrowsGoOverTheEntriesThatCanBeChosen() {
        let menu = PopMenu(Self.menu(Chosen()))
        #expect(menu.view.rows.count == 3)
        #expect(menu.view.selected == nil)
        menu.view.keyDown(with: key(down))
        #expect(menu.view.selected == 0)
        menu.view.keyDown(with: key(down))
        #expect(menu.view.selected == 2, "the one that is off is passed over")
        menu.view.keyDown(with: key(down))
        #expect(menu.view.selected == 0, "round again")
        menu.view.keyDown(with: key(up))
        #expect(menu.view.selected == 2)
    }

    @Test func upFromNothingIsTheLast() {
        let menu = PopMenu(Self.menu(Chosen()))
        menu.view.keyDown(with: key(up))
        #expect(menu.view.selected == 2)
    }

    @Test func returnDoesTheChosenOneAndClosesFirst() {
        let chosen = Chosen()
        let (window, button) = window()
        defer { window.close() }
        let menu = PopMenu(Self.menu(chosen))
        menu.open(under: button)
        menu.view.keyDown(with: key(enter))
        #expect(menu.isOpen, "nothing chosen yet")
        menu.view.keyDown(with: key(down))
        menu.view.keyDown(with: key(enter))
        #expect(chosen.titles == ["Rename"])
        #expect(!menu.isOpen)
    }

    @Test(arguments: [UInt16(53), 48]) func escAndTabCloseItAndDoNothing(code: UInt16) {
        let chosen = Chosen()
        let (window, button) = window()
        defer { window.close() }
        let menu = PopMenu(Self.menu(chosen))
        menu.open(under: button)
        menu.view.keyDown(with: key(down))
        menu.view.keyDown(with: key(code))
        #expect(!menu.isOpen)
        #expect(!menu.window.isVisible)
        #expect(window.childWindows?.isEmpty != false)
        #expect(chosen.titles.isEmpty)
    }

    @Test func itOpensAsAWindowOfItsOwnSoNothingCutsIt() {
        let (window, button) = window()
        defer { window.close() }
        let menu = PopMenu(Self.menu(Chosen()))
        menu.open(under: button)
        defer { menu.close() }
        #expect(menu.isOpen)
        #expect(window.childWindows == [menu.window])
        #expect(!menu.window.isOpaque)
        #expect(menu.window.appearance?.name == .aqua, "light also in dark mode")
        // The card itself, without the room around it for the shadow, is inside the window, below the button.
        let card = menu.window.convertToScreen(menu.view.convert(menu.view.card, to: nil))
        let under = window.convertToScreen(button.convert(button.bounds, to: nil))
        #expect(window.frame.contains(card))
        #expect(card.maxY <= under.minY)
        #expect(abs(card.maxX - under.maxX) <= 6)
        #expect(card.width == 206)
    }

    @Test func aClickOutsideClosesItAndGoesNowhereElse() throws {
        let chosen = Chosen()
        let (window, button) = window()
        defer { window.close() }
        let menu = PopMenu(Self.menu(chosen))
        menu.open(under: button)
        func click(_ point: CGPoint, in target: NSWindow) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: target.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let inside = menu.view.convert(CGPoint(x: menu.view.card.midX, y: menu.view.card.midY), to: nil)
        #expect(menu.passOn(try click(inside, in: menu.window)) != nil)
        #expect(menu.isOpen)
        #expect(menu.passOn(try click(CGPoint(x: 20, y: 20), in: window)) == nil)
        #expect(!menu.isOpen)
        #expect(chosen.titles.isEmpty)
    }

    @Test func voiceOverReadsAMenu() {
        let chosen = Chosen()
        let menu = PopMenu(Self.menu(chosen))
        #expect(menu.view.isAccessibilityElement())
        #expect(menu.view.accessibilityRole() == .menu)
        let rows = menu.view.accessibilityChildren() as? [PopMenuRow] ?? []
        #expect(rows.count == 3, "the line says nothing")
        #expect(rows.map { $0.accessibilityRole() } == [.menuItem, .menuItem, .menuItem])
        #expect(rows.map { $0.accessibilityLabel() } == ["Rename", "Find speakers", "Delete"])
        #expect(rows.map { $0.isAccessibilityEnabled() } == [true, false, true])
        #expect(rows.last?.accessibilityPerformPress() == true)
        #expect(chosen.titles == ["Delete"])
        #expect(rows.dropFirst().first?.accessibilityPerformPress() == false)
        #expect(chosen.titles == ["Delete"])
    }

    @Test func onlyDeleteIsRed() {
        let menu = PopMenu(Self.menu(Chosen()))
        #expect(menu.view.rows.map(\.isDestructive) == [false, false, true])
    }

    @Test func aLongEntryMakesItWider() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Find speakers: the recording is gone", action: nil, keyEquivalent: ""))
        #expect(PopMenu(menu).view.card.width > 206)
    }

    /// Right edges together and just below; above when there is no room below; to the other side when none at the left.
    @Test func whereItGoes() {
        let size = CGSize(width: 206, height: 190)
        let room = CGRect(x: 0, y: 0, width: 800, height: 600)
        let high = PopMenu.origin(of: size, under: CGRect(x: 730, y: 540, width: 30, height: 30), in: room)
        #expect(high == CGPoint(x: 760 - 206, y: 540 - 6 - 190))
        let low = PopMenu.origin(of: size, under: CGRect(x: 730, y: 40, width: 30, height: 30), in: room)
        #expect(low == CGPoint(x: 554, y: 70 + 6))
        // No room to the left: the left edges together instead.
        let left = PopMenu.origin(of: size, under: CGRect(x: 40, y: 540, width: 90, height: 30), in: room)
        #expect(left.x == 40)
    }

    @Test func theKeysGoToItAndNowhereElse() {
        let (window, button) = window()
        defer { window.close() }
        let menu = PopMenu(Self.menu(Chosen()))
        menu.open(under: button)
        defer { menu.close() }
        #expect(!menu.window.isKeyWindow)
        #expect(menu.passOn(key(down)) == nil)
        #expect(menu.view.selected == 0)
        // A letter does nothing, and doesn't reach what is behind either.
        #expect(menu.passOn(key(0)) == nil)
        #expect(menu.isOpen)
        let quit = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
            characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12)!
        #expect(menu.passOn(quit) != nil)
        #expect(!menu.isOpen)
    }

    /// The menu bar window goes away when something else takes the keyboard: the list goes with it.
    @Test func itClosesWithItsWindow() {
        let (window, button) = window()
        defer { window.close() }
        let menu = PopMenu(Self.menu(Chosen()))
        menu.open(under: button)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        #expect(!menu.isOpen)
        #expect(window.childWindows?.isEmpty != false)
    }

    /// A list to choose from, as for the microphone.
    private func list(_ names: [String], chosen: Int, picked: @escaping @MainActor (Int) -> Void = { _ in }) -> PopMenu {
        PopMenu(PopMenu.choices(names.enumerated().map { ($0.offset, $0.element) }, chosen: chosen, pick: picked))
    }

    @Test func theChosenOneHasATickAndTheArrowsStartThere() {
        var picked: [Int] = []
        let menu = list(["Top", "Bottom"], chosen: 1) { picked.append($0) }
        #expect(menu.view.rows.map(\.isChosen) == [false, true])
        #expect(menu.view.rows.map { $0.isAccessibilitySelected() } == [false, true])
        menu.view.keyDown(with: key(down))
        #expect(menu.view.selected == 1)
        menu.view.keyDown(with: key(up))
        menu.view.keyDown(with: key(enter))
        #expect(picked == [0])
    }

    @Test func aVeryLongNameIsShortened() {
        let name = String(repeating: "Studio Microphone ", count: 6)
        let menu = list([name, "Built-in"], chosen: 0)
        #expect(menu.view.card.width == 320)
        #expect(menu.view.rows.map(\.isShortened) == [true, false])
        // Each row ends inside the card, where its "…" and its tick can be seen.
        #expect(menu.view.rows.map(\.frame.width) == [308, 308])
        // VoiceOver still says all of it.
        #expect(menu.view.rows.first?.accessibilityLabel() == name)
    }

    @Test func moreThanFitScrollInside() {
        let (window, button) = window()
        defer { window.close() }
        let menu = list((1...30).map { "Microphone \($0)" }, chosen: 24)
        menu.open(under: button)
        defer { menu.close() }
        let card = menu.window.convertToScreen(menu.view.convert(menu.view.card, to: nil))
        #expect(window.frame.contains(card))
        #expect(card.height < 30 * PopMenuRow.height)
        // The part of a row that shows: AppKit doesn't clip `visibleRect` to the row itself.
        func seen(_ i: Int) -> CGRect { menu.view.rows[i].visibleRect.intersection(menu.view.rows[i].bounds) }
        #expect(!seen(24).isEmpty, "opens where the chosen one is")
        #expect(seen(0).isEmpty)
        menu.view.keyDown(with: key(down))
        for _ in 0..<6 { menu.view.keyDown(with: key(down)) }
        #expect(menu.view.selected == 0, "round from the end")
        #expect(seen(0).height == PopMenuRow.height)
    }

    /// The last row in sight is cut in half, so one sees that the list goes on.
    @Test(arguments: [0, 1, 14]) func halfARowSaysThereIsMore(chosen: Int) {
        let (window, button) = window()
        defer { window.close() }
        let menu = list((1...30).map { "Microphone \($0)" }, chosen: chosen)
        menu.open(under: button)
        defer { menu.close() }
        /// How much of the lowest row in sight shows.
        func last() -> CGFloat {
            menu.view.rows.map { $0.visibleRect.intersection($0.bounds).height }.last { $0 > 0 } ?? 0
        }
        #expect(last() == PopMenuRow.height / 2)
        #expect(menu.view.rows[chosen].visibleRect.intersection(menu.view.rows[chosen].bounds).height == PopMenuRow.height)
        // Also as the arrows move down it.
        for _ in 0..<12 { menu.view.keyDown(with: key(down)) }
        #expect(last() == PopMenuRow.height / 2)
    }

    /// macOS set to always show scroll bars, in this process only and only for the length of the body. It must not
    /// wait for anything: every other test would see the setting too.
    private func withBarsAlwaysShown(_ body: () throws -> Void) throws {
        let method = try #require(
            class_getClassMethod(NSScroller.self, #selector(getter: NSScroller.preferredScrollerStyle)))
        let answer: @convention(block) (AnyObject) -> Int = { _ in NSScroller.Style.legacy.rawValue }
        let before = method_setImplementation(method, imp_implementationWithBlock(answer))
        defer { method_setImplementation(method, before) }
        #expect(NSScroller.preferredScrollerStyle == .legacy)
        try body()
    }

    /// A grey track stood in the list and cut the tick in half.
    @Test(arguments: [3, 30]) func noTrackWhereBarsAlwaysShow(count: Int) throws {
        try withBarsAlwaysShown {
            let (window, button) = window()
            defer { window.close() }
            let menu = list((1...count).map { "Microphone \($0)" }, chosen: 1)
            menu.open(under: button)
            defer { menu.close() }
            let scroll = try #require(menu.view.subviews.compactMap { $0 as? NSScrollView }.first)
            // What macOS does when the setting is changed while the list is open.
            scroll.scrollerStyle = .legacy
            scroll.tile()
            menu.view.layoutSubtreeIfNeeded()
            #expect(scroll.scrollerStyle == .overlay)
            #expect(scroll.contentView.frame.width == scroll.frame.width, "no track takes room")
            // Where all of them fit there is nothing to scroll, and no bar at all.
            #expect(scroll.hasVerticalScroller == (count == 30))
            if count == 3 { #expect(scroll.documentView?.frame.height == scroll.contentView.bounds.height) }
        }
    }

    @Test func itOpensUpwardsWhenThereIsNoRoomBelow() {
        let (window, button) = window()
        defer { window.close() }
        button.setFrameOrigin(CGPoint(x: 10, y: 10))
        let menu = PopMenu(Self.menu(Chosen()))
        menu.open(under: button)
        defer { menu.close() }
        let card = menu.window.convertToScreen(menu.view.convert(menu.view.card, to: nil))
        let under = window.convertToScreen(button.convert(button.bounds, to: nil))
        #expect(card.minY >= under.maxY)
        #expect(card.minX == under.minX)
        #expect(window.frame.contains(card))
    }
}

/// For the orchestrator: `UXIE_PICTURES=<folder>`.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["UXIE_PICTURES"] != nil), .serialized)
struct PopMenuPictures {
    private var folder: URL { URL(filePath: ProcessInfo.processInfo.environment["UXIE_PICTURES"] ?? "/") }

    private func draw(_ view: NSView, as name: String) throws {
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * 2, pixelsHigh: Int(view.bounds.height) * 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = view.bounds.size
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appending(path: name))
    }

    /// The microphone list, with one very long name and more than fit.
    @Test func theMicrophones() throws {
        let names = [
            "System default", "MacBook Pro Microphone", "Studio Display Microphone",
            "A very long name of a conference speakerphone in the meeting room", "AirPods",
        ] + (1...12).map { "Made-up input \($0)" }
        let window = NSWindow(
            contentRect: CGRect(x: -4000, y: -4000, width: 700, height: 420), styleMask: [.titled],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let button = NSView(frame: CGRect(x: 420, y: 340, width: 180, height: 34))
        window.contentView?.addSubview(button)
        window.orderFrontRegardless()
        let menu = PopMenu(PopMenu.choices(names.map { ($0, $0) }, chosen: "MacBook Pro Microphone") { _ in })
        menu.open(under: button)
        defer { menu.close() }
        menu.view.layoutSubtreeIfNeeded()
        try draw(menu.view, as: "microphones.png")
    }

    @Test func theSmallChoice() throws {
        let menu = PopMenu(PopMenu.choices([(0, "Hold to talk"), (1, "Toggle")], chosen: 0) { _ in })
        try draw(menu.view, as: "choice.png")
    }

    @Test func theMenu() throws {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, icon) in [
            ("Rename", "pencil"), ("Find speakers", "person.2"), ("Show in Finder", "macwindow"),
            ("Transcribe again", "arrow.triangle.2.circlepath"), ("", ""), ("Delete", "trash"),
        ] {
            if title.isEmpty {
                menu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            if title == "Delete" { item.identifier = .destructive }
            menu.addItem(item)
        }
        let shown = PopMenu(menu)
        shown.view.selected = 0
        try draw(shown.view, as: "menu.png")
    }
}
