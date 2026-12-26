import AppKit
import Observation
import SwiftUI

/// An open text: it can be selected, and a right click on its words offers Delete too. SwiftUI's own
/// selectable text shows its own menu there, without it.
struct SelectableText: NSViewRepresentable {
    let text: String
    let onDelete: @MainActor () -> Void
    /// A text shown in pieces: Select All in one takes them all.
    var all: All?
    var isAllSelected = false
    /// What a click does that selects nothing, where the page has something for it.
    var onClick: (@MainActor () -> Void)?

    /// Words are selected in the text that has the keyboard.
    @MainActor static func hasSelection() -> Bool {
        ((NSApp?.keyWindow?.firstResponder as? MenuTextView)?.selectedRange().length ?? 0) > 0
    }

    /// Whether the pieces of the page are selected as one.
    @MainActor @Observable final class Selection {
        var isAll = false
    }

    struct All {
        let selection: Selection
        /// Puts the whole text on the clipboard.
        let copy: @MainActor () -> Void
    }

    func makeNSView(context: Context) -> MenuTextView {
        // The older layout engine, so the height can be asked of one that lays out exactly as the view does.
        let view = MenuTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        // Plain text only, so a copy doesn't carry this app's font and colour into another one.
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        return view
    }

    func updateNSView(_ view: MenuTextView, context: Context) {
        view.onDelete = onDelete
        view.all = all
        if (view.onClick == nil) != (onClick == nil) { view.window?.invalidateCursorRects(for: view) }
        view.onClick = onClick
        if view.string != text { view.textStorage?.setAttributedString(Self.styled(text)) }
        let whole = NSRange(location: 0, length: view.textStorage?.length ?? 0)
        if isAllSelected {
            if view.selectedRange() != whole { view.setSelectedRange(whole) }
            view.hasAll = true
        } else if view.hasAll {
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.hasAll = false
        }
    }

    /// Remembers the last height, so a page that redraws doesn't lay a long text out again.
    final class Measured {
        var text = ""
        var width: CGFloat = -1
        var size = CGSize.zero
    }

    func makeCoordinator() -> Measured { Measured() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MenuTextView, context: Context) -> CGSize? {
        let width = proposal.width.map { $0.isFinite ? $0 : 10_000 } ?? 10_000
        let last = context.coordinator
        if last.width != width || last.text != text {
            (last.width, last.text, last.size) = (width, text, Self.size(of: text, width: width))
        }
        return CGSize(width: proposal.width ?? last.size.width, height: last.size.height)
    }

    private static func size(of text: String, width: CGFloat) -> CGSize {
        let storage = NSTextStorage(attributedString: styled(text))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: used.maxX.rounded(.up), height: used.maxY.rounded(.up))
    }

    /// Where the first line's words stand, from the top: AppKit's view says none to SwiftUI. The line is 22 high,
    /// the words sit on its foot, raised by the offset below.
    static let firstBaseline: CGFloat = 22 + NSFont.systemFont(ofSize: 14).descender - 2.5

    private static func styled(_ text: String) -> NSAttributedString {
        // As large as the row it came from, in lines of 22: the mockup's 14 points at 1.55.
        let lines = NSMutableParagraphStyle()
        (lines.minimumLineHeight, lines.maximumLineHeight) = (22, 22)
        return NSAttributedString(
            string: text,
            attributes: [
                .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor(Color.ink), .paragraphStyle: lines,
                // A taller line puts the whole of its extra room above the words; half of it goes back under.
                .baselineOffset: 2.5,
            ])
    }
}

final class MenuTextView: NSTextView {
    var onDelete: @MainActor () -> Void = {}
    var all: SelectableText.All?
    /// Its selection is the page's: it goes when that goes.
    fileprivate var hasAll = false

    override func selectAll(_ sender: Any?) {
        super.selectAll(sender)
        hasAll = all != nil
        all?.selection.isAll = true
    }

    override func copy(_ sender: Any?) {
        if let all, all.selection.isAll { all.copy() } else { super.copy(sender) }
    }

    var onClick: (@MainActor () -> Void)?

    override func mouseDown(with event: NSEvent) {
        all?.selection.isAll = false
        // A click that takes a selection away is for that alone.
        let had = selectedRange().length > 0
        // Returns once the button is up again.
        super.mouseDown(with: event)
        if !had, event.clickCount == 1, !event.modifierFlags.contains(.control), selectedRange().length == 0 { onClick?() }
    }

    // A line that a click plays from shows the hand, not the text cursor.
    override func resetCursorRects() {
        if onClick == nil { super.resetCursorRects() } else { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func cursorUpdate(with event: NSEvent) {
        if onClick == nil { super.cursorUpdate(with: event) } else { NSCursor.pointingHand.set() }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if onClick != nil { NSCursor.pointingHand.set() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        // Without a selection it copies the whole text.
        menu.addItem(withTitle: "Copy", action: #selector(copySelectionOrAll), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Delete", action: #selector(deleteText), keyEquivalent: "").target = self
        return menu
    }

    @objc private func copySelectionOrAll() {
        if selectedRange().length == 0 { selectAll(nil) }
        copy(nil)
    }

    @objc private func deleteText() { onDelete() }
}
