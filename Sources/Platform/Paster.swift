import AppKit
import Contracts

/// Puts text into the app in front with ⌘V, then gives the clipboard back.
@MainActor public final class Paster: Pasting {
    private static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    private static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    /// The clipboard is never given back sooner. A clipboard manager may read the text before the app in front does.
    private static let shortestOffer = Duration.milliseconds(500)
    /// An app may read more than once for a single paste.
    private static let pauseAfterReading = Duration.milliseconds(100)

    /// If nobody has read the text by now, nobody will.
    private let longestOffer: Duration
    /// How long the next text waits for this one to be read.
    private let longestWaitForLast: Duration

    private let pasteboard: NSPasteboard
    private let sendPaste: () -> Void
    private let field: () -> FocusedField
    private let canPost: () -> Bool
    private let isShortcutDown: () -> Bool
    private let needsLeadingSpace: (Character?) -> Bool
    private let canRead: () -> Bool
    private let isLocked: () -> Bool
    private let newContents: (NSPasteboard, NSPasteboard.ContentsOptions) -> Void

    /// What to give back, and the clipboard's change count when it was taken.
    private var original: ClipboardSnapshot?
    private var originalCount: Int?
    /// The change count after the app's own text went on. While it still matches, the clipboard is ours.
    private var ownCount: Int?
    /// The text on the clipboard, which knows whether it has been read.
    private var offered: OfferedText?
    private var restoring: Task<Void, Never>?

    /// `isShortcutDown` should be false when the key is held for the next recording, so the paste doesn't wait for it.
    public convenience init(
        pasteboard: NSPasteboard, sendPaste: @escaping () -> Void, field: @escaping () -> FocusedField,
        canPost: @escaping () -> Bool, isShortcutDown: @escaping () -> Bool,
        needsLeadingSpace: @escaping (Character?) -> Bool
    ) {
        let screen = ScreenState.shared
        self.init(
            pasteboard: pasteboard, sendPaste: sendPaste, field: field, canPost: canPost, isShortcutDown: isShortcutDown,
            needsLeadingSpace: needsLeadingSpace, canRead: { pasteboard.accessBehavior != .alwaysDeny },
            isLocked: { screen.isLocked }, newContents: { $0.prepareForNewContents(with: $1) })
    }

    init(
        pasteboard: NSPasteboard, sendPaste: @escaping () -> Void, field: @escaping () -> FocusedField,
        canPost: @escaping () -> Bool, isShortcutDown: @escaping () -> Bool,
        needsLeadingSpace: @escaping (Character?) -> Bool, canRead: @escaping () -> Bool,
        isLocked: @escaping () -> Bool,
        newContents: @escaping (NSPasteboard, NSPasteboard.ContentsOptions) -> Void,
        longestWaitForLast: Duration = .seconds(1), longestOffer: Duration = .seconds(3)
    ) {
        self.longestWaitForLast = longestWaitForLast
        self.longestOffer = longestOffer
        self.pasteboard = pasteboard
        self.sendPaste = sendPaste
        self.field = field
        self.canPost = canPost
        self.isShortcutDown = isShortcutDown
        self.needsLeadingSpace = needsLeadingSpace
        self.canRead = canRead
        self.isLocked = isLocked
        self.newContents = newContents
    }

    public func prepare() {
        let count = pasteboard.changeCount
        // While the clipboard still holds our last text, what to give back is what was there before it.
        guard count != ownCount, count != originalCount else { return }
        original = canRead() ? ClipboardSnapshot(pasteboard) : nil
        originalCount = count
        ownCount = nil
    }

    public func paste(_ text: String, restore: Bool) async -> PasteResult {
        await waitForLastText()
        var target = field()
        if isLocked() { return keep(text, concealed: target.isSecure) }
        guard canPost() else {
            forget()
            leave(text, concealed: target.isSecure)
            return .noPermission
        }
        if isShortcutDown() {
            while isShortcutDown() { try? await Task.sleep(for: .milliseconds(5)) }
            // The focus may have moved to another field during the wait.
            target = field()
            if isLocked() { return keep(text, concealed: target.isSecure) }
        }
        if restore { prepare() }
        // Where it is secret, the text goes in exactly as spoken.
        offer(
            needsLeadingSpace(target.isSecure ? nil : target.characterBefore) ? " " + text : text,
            concealed: target.isSecure)
        offered?.staysAnyway = target.isCertainlyNoTextField
        offered?.isSecret = target.isSecure
        offered?.spoken = text
        sendPaste()
        if !restore { original = nil }
        finishLater()
        return .pasted
    }

    /// A clipboard manager that ignores the transient marker also counts: from here it looks the same as the app in front.
    public func outcome() async -> PasteOutcome {
        guard let text = offered else { return .replaced }
        // One that stays even when read is answered once it is there, so the answer is true.
        while !text.isOver, text.staysAnyway || text.readAt == nil { try? await Task.sleep(for: .milliseconds(5)) }
        if text.staysAnyway, text.readAt != nil { return text.isLeft ? .readAndLeft : .replaced }
        if text.readAt != nil { return .read }
        return text.isLeft ? .leftOnClipboard : .replaced
    }

    /// Nothing is pasted onto a locked screen. The text is copied, to be pasted by hand afterwards.
    private func keep(_ text: String, concealed: Bool) -> PasteResult {
        forget()
        leave(text, concealed: concealed)
        return .locked
    }

    /// Puts the text there for good, on this Mac only, as ordinary text that a clipboard manager keeps. A concealed
    /// one, from where secure input was on, it skips; ⌘V pastes it all the same.
    private func leave(_ text: String, concealed: Bool) {
        newContents(pasteboard, .currentHostOnly)
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if concealed { item.setData(Data(), forType: Self.concealed) }
        pasteboard.writeObjects([item])
    }

    /// Lets a slow app read the last text first, or it would get this one twice and lose the other.
    private func waitForLastText() async {
        var served = ServedTime()
        while let offered, offered.readAt == nil, pasteboard.changeCount == ownCount, !served.isUp(longestWaitForLast) {
            await served.step(.milliseconds(5))
        }
    }

    /// Puts the text on the clipboard in a way that tells us when it is read.
    private func offer(_ text: String, concealed: Bool) {
        let offered = OfferedText(text)
        write {
            $0.setDataProvider(offered, forTypes: [.string])
            // From the start: a clipboard history must not take it before the app in front does.
            if concealed { $0.setData(Data(), forType: Self.concealed) }
        }
        self.offered?.isOver = true
        self.offered = offered
    }

    private func write(_ fill: (NSPasteboardItem) -> Void) {
        newContents(pasteboard, .currentHostOnly)
        let item = NSPasteboardItem()
        item.setData(Data(), forType: Self.transient)
        fill(item)
        pasteboard.writeObjects([item])
        ownCount = pasteboard.changeCount
    }

    private func finishLater() {
        restoring?.cancel()
        let sentAt = ContinuousClock.now
        restoring = Task {
            var served = ServedTime()
            while !isFinished(sentAt: sentAt, served: &served) {
                await served.step(.milliseconds(10))
                if Task.isCancelled { return }
            }
            giveBack()
            forget()
        }
    }

    private func isFinished(sentAt: ContinuousClock.Instant, served: inout ServedTime) -> Bool {
        if pasteboard.changeCount != ownCount { return true }
        guard let readAt = offered?.readAt else { return served.isUp(longestOffer) }
        let now = ContinuousClock.now
        return now >= sentAt + Self.shortestOffer && now >= readAt + Self.pauseAfterReading
    }

    private func giveBack() {
        // If something else was copied in the meantime, that stays.
        guard pasteboard.changeCount == ownCount else { return }
        if let offered, offered.readAt == nil || offered.staysAnyway {
            // Nobody took it, or not into a text field: it stays, in place of what was there before. Without the
            // space that was for the field, as it will be pasted somewhere else.
            leave(offered.spoken ?? offered.text, concealed: offered.isSecret)
            offered.isLeft = true
        } else if let original {
            // It may have been copied as this-Mac-only, which can't be read back, so keep it that way.
            newContents(pasteboard, .currentHostOnly)
            original.write(to: pasteboard)
        }
    }

    private func forget() {
        restoring?.cancel()
        restoring = nil
        original = nil
        originalCount = nil
        ownCount = nil
        offered?.isOver = true
        offered = nil
    }
}

/// The time in which a text could have been handed over. macOS asks for it on the main thread, so while that is held
/// up nobody can have it: however long that lasts, it counts for one short step.
@MainActor private struct ServedTime {
    private static let mostPerStep = Duration.milliseconds(100)
    private static let lastTurn = Duration.milliseconds(50)
    private var total = Duration.zero
    private var isLast = false

    /// True once `limit` has been served and what then waited for the thread has had one more turn.
    mutating func isUp(_ limit: Duration) -> Bool {
        if total < limit { return false }
        if isLast { return true }
        isLast = true
        return false
    }

    /// Waits a moment, also in a cancelled task, which would otherwise spin here.
    mutating func step(_ length: Duration) async {
        let began = ContinuousClock.now, wait = isLast ? Self.lastTurn : length
        await Task { try? await Task.sleep(for: wait) }.value
        total += min(began.duration(to: .now), Self.mostPerStep)
    }
}

/// Text that is handed over when an app asks for it. macOS always asks on the main thread,
/// so keep slow work off it around a paste: the other app waits for the answer.
@MainActor private final class OfferedText: NSObject, NSPasteboardItemDataProvider {
    let text: String
    private(set) var readAt: ContinuousClock.Instant?
    /// It is no longer on offer, so nobody can read it now.
    var isOver = false
    /// It was left on the clipboard for a paste by hand.
    var isLeft = false
    /// The field was certainly none to type into, so it is left there even when read.
    var staysAnyway = false
    /// It was pasted where secure input was on.
    var isSecret = false
    /// The text as spoken, without what was added for the field.
    var spoken: String?

    init(_ text: String) { self.text = text }

    nonisolated func pasteboard(
        _ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType
    ) {
        let text = MainActor.assumeIsolated {
            readAt = readAt ?? .now
            return self.text
        }
        item.setString(text, forType: type)
    }
}
