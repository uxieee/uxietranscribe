import AppKit
import SwiftUI

extension NSUserInterfaceItemIdentifier {
    /// On an `NSMenuItem`: it removes something, so `PopMenu` draws it in red.
    static let destructive = NSUserInterfaceItemIdentifier("destructive")
}

/// Our own menu and list: white and rounded, `docs/mockup-9.html#meet:menu`. It takes an `NSMenu` for what is in
/// it: the titles, the images, what is off, the lines between, a tick where `state` is `.on`, and `.destructive` on
/// what removes something. It is a window of its own, so no card cuts it off; it stays inside the window it was
/// opened from, scrolls when there is more than fits, and closes with that window.
///
///     PopMenu(menu).open(under: button)
///     PopMenu(PopMenu.choices(options, chosen: value) { value = $0 }).open(under: button)
///
/// `PopMenuAnchor` gives SwiftUI the `button`.
@MainActor final class PopMenu: NSObject {
    /// The one that is open. It is held here for as long as it is.
    private static var current: PopMenu?

    let window: NSPanel
    let view: PopMenuView
    private(set) var isOpen = false
    private var monitor: Any?

    init(_ menu: NSMenu) {
        view = PopMenuView(menu)
        window = PopMenuPanel(
            contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        // The shadow is drawn with the card: the system's own follows the window's corners.
        window.hasShadow = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        view.choose = { [weak self] item in self?.choose(item) }
        view.giveUp = { [weak self] in self?.close() }
    }

    /// The list of a setting: a tick at the one in use.
    static func choices<Value: Hashable>(
        _ options: [(Value, String)], chosen: Value, pick: @escaping @MainActor (Value) -> Void
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (value, title) in options {
            let target = PopMenuPick { pick(value) }
            let item = NSMenuItem(title: title, action: #selector(PopMenuPick.run), keyEquivalent: "")
            item.target = target
            // A menu item keeps its target only weakly.
            item.representedObject = target
            item.state = value == chosen ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    /// Below the view that was clicked, their right edges together.
    func open(under anchor: NSView) {
        guard !isOpen, let parent = anchor.window else { return }
        Self.current?.close()
        Self.current = self
        isOpen = true
        // The menu bar window goes on beyond its card, for the shadow; the list stays inside the card.
        let room = (parent as? MenuPanel).map { parent.convertToScreen($0.card) } ?? parent.frame
        let button = parent.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        // The larger of the room below the button and above it, less the gap and the edge.
        view.fit(height: max(button.minY - room.minY, room.maxY - button.maxY) - 14, width: room.width - 16)
        window.setContentSize(view.frame.size)
        let origin = Self.origin(of: view.card.size, under: button, in: room)
        window.setFrameOrigin(CGPoint(x: origin.x - PopMenuView.margin, y: origin.y - PopMenuView.margin))
        parent.addChildWindow(window, ordered: .above)
        view.showChosen()
        // The keyboard stays with the window, which may close without it (the menu bar window does). Its keys and
        // every click come here first.
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.passOn(event)
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(left), name: NSApplication.didResignActiveNotification, object: nil)
        for name in [
            NSWindow.didResignKeyNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification,
        ] {
            center.addObserver(self, selector: #selector(left), name: name, object: parent)
        }
        NSAccessibility.post(element: view, notification: .focusedUIElementChanged)
    }

    func close() {
        guard isOpen else { return }
        isOpen = false
        NotificationCenter.default.removeObserver(self)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
        if Self.current === self { Self.current = nil }
    }

    @objc private func left() { close() }

    /// A key or a click while the menu is open. Keys are the menu's; one with ⌘ closes it and goes on. A click on
    /// the card goes on to it, any other closes the menu, and in our own two windows then goes nowhere, as with every
    /// menu, so the button under it doesn't open it again.
    func passOn(_ event: NSEvent) -> NSEvent? {
        if event.type == .keyDown {
            if event.modifierFlags.contains(.command) {
                close()
                return event
            }
            view.keyDown(with: event)
            return nil
        }
        if event.window === window, view.card.contains(view.convert(event.locationInWindow, from: nil)) { return event }
        let isOurs = event.window === window || event.window === window.parent
        close()
        return isOurs ? nil : event
    }

    /// Closed before it is done, so what it opens finds the window as it was.
    private func choose(_ item: NSMenuItem) {
        close()
        if let action = item.action { NSApplication.shared.sendAction(action, to: item.target, from: item) }
    }

    /// Where the card goes, in screen points: below the button, or above it when there is no room; right edges
    /// together, so it opens to the left, or left edges together when there is no room there.
    static func origin(of size: CGSize, under button: CGRect, in room: CGRect) -> CGPoint {
        let leftwards = min(button.maxX, room.maxX - 8) - size.width
        let x = leftwards >= room.minX + 8 ? leftwards : max(room.minX + 8, min(button.minX, room.maxX - 8 - size.width))
        let below = button.minY - 6 - size.height
        return CGPoint(x: x, y: below >= room.minY + 8 ? below : button.maxY + 6)
    }
}

/// Where a `PopMenu` opens from, behind a SwiftUI button: `.background(PopMenuAnchor(view: anchor))`.
struct PopMenuAnchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

@MainActor private final class PopMenuPick: NSObject {
    private let pick: @MainActor () -> Void

    init(_ pick: @escaping @MainActor () -> Void) { self.pick = pick }

    @objc func run() { pick() }
}

private final class PopMenuPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The thin bar of `thinScrollBars()`, which is for SwiftUI only. Also where macOS is set to always show scroll bars,
/// which it would put back: that bar's grey track took room in the list and cut the tick in half.
private final class PopMenuScroll: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }
}

/// What scrolls: the entries and the lines between them.
private final class PopMenuList: NSView {
    var lines: [CGFloat] = []
    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(Color.line).setFill()
        for y in lines { CGRect(x: 10, y: y, width: bounds.width - 20, height: 1).fill() }
    }
}

/// The card with its entries, and room around it for the shadow.
final class PopMenuView: NSView {
    static let margin: CGFloat = 44
    private static let pad: CGFloat = 6
    /// A name longer than this allows is shortened.
    private static let widest: CGFloat = 320

    private(set) var rows: [PopMenuRow] = []
    private let list = PopMenuList()
    private let scroll = PopMenuScroll()
    private(set) var card = CGRect.zero
    var choose: (NSMenuItem) -> Void = { _ in }
    var giveUp: () -> Void = {}

    /// The entry the arrows or the pointer are on.
    var selected: Int? {
        didSet {
            guard selected != oldValue else { return }
            rows.forEach { $0.needsDisplay = true }
            if let selected { NSAccessibility.post(element: rows[selected], notification: .focusedUIElementChanged) }
        }
    }

    init(_ menu: NSMenu) {
        super.init(frame: .zero)
        let items = menu.items.filter { !$0.isHidden }
        let icons = items.contains { $0.image != nil }
        let ticks = items.contains { $0.state == .on }
        let needed = items.map { PopMenuRow.width(of: $0, icons: icons, ticks: ticks) + 2 * Self.pad }.max() ?? 0
        let width = min(Self.widest, max(206, needed)).rounded(.up)
        var y: CGFloat = 0
        for item in items {
            if item.isSeparatorItem {
                list.lines.append(y + 5)
                y += 11
                continue
            }
            let row = PopMenuRow(item, at: rows.count, in: self, icons: icons, ticks: ticks)
            row.frame = CGRect(x: 0, y: y, width: width - 2 * Self.pad, height: PopMenuRow.height)
            list.addSubview(row)
            rows.append(row)
            y += PopMenuRow.height
        }
        list.frame = CGRect(x: 0, y: 0, width: width - 2 * Self.pad, height: y)
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.scrollerStyle = .overlay
        scroll.verticalScrollElasticity = .none
        addSubview(scroll)
        size(to: CGSize(width: width, height: y + 2 * Self.pad))
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityChildren(rows)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// No taller and no wider than this; what is over scrolls.
    func fit(height: CGFloat, width: CGFloat) {
        let natural = list.frame.height + 2 * Self.pad
        var tall = natural
        if natural > height {
            // Whole rows and half of one more, which says that the list goes on.
            let rows = max(1, ((height - 2 * Self.pad) / PopMenuRow.height - 0.5).rounded(.down))
            tall = (rows + 0.5) * PopMenuRow.height + 2 * Self.pad
        }
        size(to: CGSize(width: min(card.width, width), height: tall))
    }

    private func size(to size: CGSize) {
        card = CGRect(origin: CGPoint(x: Self.margin, y: Self.margin), size: size)
        frame = CGRect(x: 0, y: 0, width: size.width + 2 * Self.margin, height: size.height + 2 * Self.margin)
        scroll.frame = card.insetBy(dx: Self.pad, dy: Self.pad)
        // No bar at all where everything fits.
        scroll.hasVerticalScroller = list.frame.height > scroll.frame.height
        list.setFrameSize(CGSize(width: scroll.frame.width, height: list.frame.height))
        for row in rows { row.setFrameSize(CGSize(width: scroll.frame.width, height: PopMenuRow.height)) }
        needsDisplay = true
    }

    /// The chosen one is in sight from the start.
    func showChosen() {
        guard let chosen = rows.first(where: \.isChosen) else { return }
        layoutSubtreeIfNeeded()
        reveal(chosen)
    }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 30
        shadow.shadowOffset = NSSize(width: 0, height: -12)
        shadow.set()
        NSColor(Color.page).setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.black.withAlphaComponent(0.08).setStroke()
        NSBezierPath(roundedRect: card.insetBy(dx: -0.5, dy: -0.5), xRadius: 16.5, yRadius: 16.5).stroke()
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: move(by: 1)
        case 126: move(by: -1)
        // Return, Enter, space.
        case 36, 76, 49: if let selected { press(selected) }
        // Esc, Tab.
        case 53, 48: giveUp()
        default: break
        }
    }

    /// To the next one that can be chosen, round from the end to the start. The first step is to the ticked one.
    private func move(by step: Int) {
        let count = rows.count
        if selected == nil, let chosen = rows.firstIndex(where: \.isChosen) { return select(chosen) }
        var next = selected ?? (step > 0 ? -1 : 0)
        for _ in 0..<count {
            next = (next + step + count) % count
            if rows[next].item.isEnabled { return select(next) }
        }
    }

    private func select(_ index: Int) {
        selected = index
        reveal(rows[index])
    }

    /// Scrolls to it, with half of its neighbour beyond.
    private func reveal(_ row: PopMenuRow) {
        row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -PopMenuRow.height / 2))
    }

    @discardableResult fileprivate func press(_ index: Int) -> Bool {
        guard rows[index].item.isEnabled else { return false }
        choose(rows[index].item)
        return true
    }
}

/// One entry: its icon, its words, and its tick.
final class PopMenuRow: NSView {
    static let height: CGFloat = 34
    let item: NSMenuItem
    private let index: Int
    private let icons, ticks: Bool
    private weak var menuView: PopMenuView?

    var isDestructive: Bool { item.identifier == .destructive }
    var isChosen: Bool { item.state == .on }
    /// The words don't fit and end in "…".
    var isShortened: Bool { Self.width(of: item, icons: icons, ticks: ticks) > bounds.width + 0.5 }

    /// Where the words start, and what the tick takes after them.
    private static func before(_ icons: Bool) -> CGFloat { icons ? 34 : 10 }
    private static func after(_ ticks: Bool) -> CGFloat { ticks ? 34 : 10 }

    static func width(of item: NSMenuItem, icons: Bool, ticks: Bool) -> CGFloat {
        before(icons) + (item.title as NSString).size(withAttributes: [.font: font]).width + after(ticks)
    }

    private static var font: NSFont { .systemFont(ofSize: 14, weight: .medium) }

    init(_ item: NSMenuItem, at index: Int, in menuView: PopMenuView, icons: Bool, ticks: Bool) {
        self.item = item
        self.index = index
        self.menuView = menuView
        self.icons = icons
        self.ticks = ticks
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel(item.title)
        setAccessibilityEnabled(item.isEnabled)
        setAccessibilitySelected(isChosen)
        setAccessibilityParent(menuView)
        // All of a shortened name, on hover.
        toolTip = Self.width(of: item, icons: icons, ticks: ticks) > 308 ? item.title : nil
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityFocused() -> Bool { menuView?.selected == index }
    override func accessibilityPerformPress() -> Bool { menuView?.press(index) ?? false }

    override func draw(_ dirtyRect: NSRect) {
        let colour = NSColor(isDestructive ? Color.error : Color.ink).withAlphaComponent(item.isEnabled ? 1 : 0.4)
        if menuView?.selected == index {
            NSColor(Color.ink).withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        }
        if let image = item.image { draw(image, at: 18, in: colour) }
        if isChosen, let tick = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil) {
            draw(tick, at: bounds.width - 18, in: colour)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let words = NSAttributedString(
            string: item.title,
            attributes: [.font: Self.font, .foregroundColor: colour, .paragraphStyle: paragraph])
        let tall = words.size().height
        words.draw(
            in: CGRect(
                x: Self.before(icons), y: (bounds.height - tall) / 2,
                width: bounds.width - Self.before(icons) - Self.after(ticks), height: tall))
    }

    private func draw(_ image: NSImage, at middle: CGFloat, in colour: NSColor) {
        let looks = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            .applying(.init(paletteColors: [colour]))
        guard let image = image.withSymbolConfiguration(looks) else { return }
        let size = image.size
        image.draw(
            in: CGRect(x: middle - size.width / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height),
            from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { menuView?.press(index) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        // Its window never has the keyboard, so "cursor update" would not come: the hand is set as the pointer moves.
        addTrackingArea(
            NSTrackingArea(
                rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                owner: self))
    }

    override func mouseEntered(with event: NSEvent) {
        if item.isEnabled { menuView?.selected = index }
        mouseMoved(with: event)
    }
    override func mouseMoved(with event: NSEvent) { (item.isEnabled ? NSCursor.pointingHand : .arrow).set() }
    override func mouseExited(with event: NSEvent) {
        if menuView?.selected == index { menuView?.selected = nil }
        NSCursor.arrow.set()
    }
}
