import AppKit
import Contracts
import Testing

@testable import Platform

/// Uses private clipboards and fake key presses only. The real clipboard is never touched. One test at a time: some
/// hold the main thread on purpose.
@MainActor @Suite(.serialized) struct PasterTests {
    @MainActor private final class World {
        let pasteboard = NSPasteboard(name: .init("uxietranscribe-test-\(UUID())"))
        var field = FocusedField(isSecure: false, characterBefore: nil)
        var canPost = true
        var canRead = true
        /// The screen, or another user's turn.
        var isLocked = false
        var isShortcutDown = false
        /// How often the paste asked whether the key is still down.
        private(set) var keyAsked = 0
        var options: [NSPasteboard.ContentsOptions] = []
        /// How long the app in front takes to read the clipboard after ⌘V. Nil means it never does.
        var readsAfter: Duration? = Duration.zero
        /// How long the next text waits for the last one to be read.
        var waitsForLast = Duration.seconds(1)
        /// How long a text nobody reads stays on offer.
        var offers = Duration.seconds(3)
        /// What the app in front has read, in order.
        var pasted: [String?] = []
        /// How many times ⌘V was sent.
        var sent = 0
        var pastedTypes: [[NSPasteboard.PasteboardType]] = []

        lazy var paster = Paster(
            pasteboard: pasteboard,
            sendPaste: { [unowned self] in
                pasteArrives()
            },
            field: { [unowned self] in field },
            canPost: { [unowned self] in canPost },
            isShortcutDown: { [unowned self] in
                keyAsked += 1
                return isShortcutDown
            },
            needsLeadingSpace: { $0?.isLetter == true || $0 == "." },
            canRead: { [unowned self] in canRead },
            isLocked: { [unowned self] in isLocked },
            newContents: { [unowned self] board, options in
                self.options.append(options)
                board.prepareForNewContents(with: options)
            }, longestWaitForLast: waitsForLast, longestOffer: offers)

        /// What the app in front does with a ⌘V.
        private func pasteArrives() {
            sent += 1
            pastedTypes.append(pasteboard.types ?? [])
            guard let readsAfter else { return }
            if readsAfter == .zero {
                pasted.append(text)
                return
            }
            Task {
                try? await Task.sleep(for: readsAfter)
                pasted.append(text)
            }
        }

        func copy(_ text: String) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        /// Every item, every type, every byte.
        var contents: [[String: Data]] {
            (pasteboard.pasteboardItems ?? []).map { item in
                Dictionary(uniqueKeysWithValues: item.types.map { ($0.rawValue, item.data(forType: $0) ?? Data()) })
            }
        }
        var text: String? { pasteboard.string(forType: .string) }
        isolated deinit { pasteboard.releaseGlobally() }
    }

    /// Waits until the clipboard changes hands, and says how long that took. Never reads it, because that would count
    /// as the app having read it. The limit is generous, because a busy Mac can be slow.
    @discardableResult private func untilRestored(_ w: World) async throws -> Duration {
        let ours = w.pasteboard.changeCount
        let began = ContinuousClock.now
        while w.pasteboard.changeCount == ours, began.duration(to: .now) < .seconds(20) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(w.pasteboard.changeCount != ours, "the clipboard never came back")
        return began.duration(to: .now)
    }

    /// Long enough for a clipboard that should be left alone to be changed by mistake.
    private func pastTheLongestOffer() async throws { try await Task.sleep(for: .milliseconds(3500)) }

    // MARK: Giving the clipboard back

    private func comesBack(_ w: World) async throws {
        let before = w.contents
        #expect(!before.isEmpty)
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: true) == .pasted)
        #expect(w.pasted == ["Spoken."])
        #expect(w.text == "Spoken.")
        try await untilRestored(w)
        #expect(w.contents == before)
    }

    @Test func textComesBack() async throws {
        let w = World()
        w.copy("Copied earlier")
        try await comesBack(w)
    }

    @Test func richTextWithSeveralTypesComesBack() async throws {
        let w = World()
        w.pasteboard.clearContents()
        w.pasteboard.writeObjects([NSAttributedString(string: "Bold", attributes: [.font: NSFont.boldSystemFont(ofSize: 12)])])
        try await comesBack(w)
    }

    @Test func anImageComesBack() async throws {
        let w = World()
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { NSColor.systemRed.setFill(); $0.fill(); return true }
        w.pasteboard.clearContents()
        w.pasteboard.writeObjects([image])
        try await comesBack(w)
    }

    @Test func copiedFilesComeBack() async throws {
        let w = World()
        w.pasteboard.clearContents()
        w.pasteboard.writeObjects([URL(filePath: "/bin/ls") as NSURL, URL(filePath: "/bin/cat") as NSURL])
        try await comesBack(w)
        let urls = w.pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]
        #expect(urls?.map(\.path) == ["/bin/ls", "/bin/cat"])
    }

    @Test func anEmptyClipboardComesBackEmpty() async throws {
        let w = World()
        w.pasteboard.clearContents()
        w.paster.prepare()
        _ = await w.paster.paste("Spoken.", restore: true)
        try await untilRestored(w)
        #expect(w.contents.isEmpty)
    }

    @Test func somethingCopiedInBetweenIsKept() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.paster.prepare()
        _ = await w.paster.paste("Spoken.", restore: true)
        try await Task.sleep(for: .milliseconds(200))
        w.copy("Copied just now")
        try await pastTheLongestOffer()
        #expect(w.text == "Copied just now")
    }

    @Test func twoPastesCloseTogetherRestoreTheOriginal() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.paster.prepare()
        _ = await w.paster.paste("First.", restore: true)
        try await Task.sleep(for: .milliseconds(100))
        w.paster.prepare()
        _ = await w.paster.paste("Second.", restore: true)
        #expect(w.pasted == ["First.", "Second."])
        try await untilRestored(w)
        #expect(w.text == "Copied earlier")
    }

    @Test func somethingCopiedAfterPrepareIsWhatComesBack() async throws {
        let w = World()
        w.copy("Old")
        w.paster.prepare()
        w.copy("New")
        _ = await w.paster.paste("Spoken.", restore: true)
        try await untilRestored(w)
        #expect(w.text == "New")
    }

    @Test func restoreOffLeavesTheText() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: false) == .pasted)
        try await pastTheLongestOffer()
        #expect(w.text == "Spoken.")
    }

    @Test func anUnreadableClipboardStillPastesAndIsNotRestored() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.canRead = false
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: true) == .pasted)
        #expect(w.pasted == ["Spoken."])
        try await pastTheLongestOffer()
        #expect(w.text == "Spoken.")
    }

    @Test func aCopiedPasswordKeepsItsConcealedMarker() async throws {
        let w = World()
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let item = NSPasteboardItem()
        item.setString("made-up", forType: .string)
        item.setData(Data(), forType: concealed)
        w.pasteboard.clearContents()
        w.pasteboard.writeObjects([item])
        try await comesBack(w)
        #expect(w.pasteboard.types?.contains(concealed) == true)
    }

    // MARK: Waiting for the text to be read

    /// How long the clipboard stays ours after one paste.
    private func offer(readsAfter: Duration?) async throws -> (World, Duration) {
        let w = World()
        w.readsAfter = readsAfter
        w.copy("Copied earlier")
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: true) == .pasted)
        let took = try await untilRestored(w)
        #expect(w.pasted == (readsAfter == nil ? [] : ["Spoken."]))
        #expect(w.text == (readsAfter == nil ? "Spoken." : "Copied earlier"))
        return (w, took)
    }

    @Test func aFastReaderStillGetsHalfASecond() async throws {
        let (_, took) = try await offer(readsAfter: .zero)
        #expect(took > .milliseconds(480) && took < .milliseconds(2900))
    }

    @Test func aSlowReaderGetsTheTextBeforeTheClipboardComesBack() async throws {
        let (_, took) = try await offer(readsAfter: .milliseconds(700))
        #expect(took > .milliseconds(700) && took < .milliseconds(2900))
    }

    @Test func ifNobodyReadsItTheTextIsLeftAfterThreeSeconds() async throws {
        let (_, took) = try await offer(readsAfter: nil)
        #expect(took > .milliseconds(2900))
    }

    /// The app reads when the test has it read, and the second text waits as long as that takes: a busy Mac can't
    /// change what happens. How long it waits at most is the next test's.
    @Test func aSlowAppGetsTwoQuickTextsInOrder() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        w.waitsForLast = .seconds(60)
        _ = await w.paster.paste("First.", restore: true)
        let second = Task { await w.paster.paste("Second.", restore: true) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(w.sent == 1, "the second didn't wait")
        w.pasted.append(w.text)
        #expect(await second.value == .pasted)
        w.pasted.append(w.text)
        try await untilRestored(w)
        #expect(w.pasted == ["First.", "Second."])
        #expect(w.text == "Copied earlier")
    }

    // MARK: A hold-up of our own
    // macOS asks for the text on the main thread: while that is held up, nobody can have it, and that time counts for
    // nothing.

    /// The app in front takes 0.6 s, and this thread is held for longer than the limits.
    @Test(arguments: [1.0, 3.0], [true, false]) func aHoldUpOfOurOwnLosesNoText(seconds: Double, whileItWaits: Bool)
        async throws
    {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = .milliseconds(600)
        _ = await w.paster.paste("First.", restore: true)
        try await Task.sleep(for: .milliseconds(100))
        if !whileItWaits { usleep(useconds_t(seconds * 1_000_000)) }
        let second = Task { await w.paster.paste("Second.", restore: true) }
        if whileItWaits {
            try await Task.sleep(for: .milliseconds(100))
            usleep(useconds_t(seconds * 1_000_000))
        }
        #expect(await second.value == .pasted)
        try await untilRestored(w)
        #expect(w.pasted == ["First.", "Second."])
        #expect(w.text == "Copied earlier")
    }

    /// The limit runs out just as the thread is free again: what was asked for meanwhile is served first. Here the
    /// app's read comes 20 ms after the hold-up, by which time the limit has passed.
    @Test func whatWaitedForTheThreadIsServedBeforeTheNextText() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        w.waitsForLast = .milliseconds(50)
        _ = await w.paster.paste("First.", restore: true)
        let second = Task { await w.paster.paste("Second.", restore: true) }
        await Task.yield()
        usleep(500_000)
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            w.pasted.append(w.text)
        }
        #expect(await second.value == .pasted)
        w.pasted.append(w.text)
        #expect(w.pasted == ["First.", "Second."])
    }

    @Test func whatWaitedForTheThreadIsServedBeforeTheTextIsGivenUp() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        w.offers = .milliseconds(50)
        _ = await w.paster.paste("First.", restore: true)
        await Task.yield()
        usleep(500_000)
        Task {
            try? await Task.sleep(for: .milliseconds(20))
            w.pasted.append(w.text)
        }
        try await untilRestored(w)
        #expect(w.pasted == ["First."])
        #expect(w.text == "Copied earlier")
    }

    /// The hold-up counts for nothing: an app that reads a while after it is still in time, for the next text to wait
    /// and for the clipboard to stay ours.
    @Test func afterAHoldUpTheNextTextStillWaits() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = .milliseconds(1400)
        _ = await w.paster.paste("First.", restore: true)
        let second = Task { await w.paster.paste("Second.", restore: true) }
        try await Task.sleep(for: .milliseconds(100))
        usleep(1_000_000)
        #expect(await second.value == .pasted)
        try await untilRestored(w)
        #expect(w.pasted == ["First.", "Second."])
    }

    @Test func afterAHoldUpTheTextIsStillOnOffer() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = .milliseconds(3900)
        _ = await w.paster.paste("First.", restore: true)
        try await Task.sleep(for: .milliseconds(100))
        usleep(3_500_000)
        try await untilRestored(w)
        #expect(w.pasted == ["First."])
        #expect(w.text == "Copied earlier")
    }

    @Test func theSecondTextWaitsOneSecondAtMost() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        _ = await w.paster.paste("First.", restore: true)
        let began = ContinuousClock.now
        _ = await w.paster.paste("Second.", restore: true)
        let waited = began.duration(to: .now)
        #expect(waited > .milliseconds(900) && waited < .milliseconds(2500))
        #expect(w.sent == 2)
        #expect(await w.paster.outcome() == .leftOnClipboard)
        #expect(w.text == "Second.")
    }

    // MARK: Was it read?

    @Test(arguments: [Duration.zero, .milliseconds(300), .milliseconds(1500)]) func aTextThatIsReadCounts(after: Duration) async {
        let w = World()
        w.readsAfter = after
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(await w.paster.outcome() == .read)
        #expect(w.pasted == ["Spoken."])
    }

    @Test(arguments: [true, false]) func aTextNobodyReadsDoesNotCount(restore: Bool) async {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        let began = ContinuousClock.now
        _ = await w.paster.paste("Spoken.", restore: restore)
        #expect(await w.paster.outcome() != .read)
        #expect(began.duration(to: .now) > .milliseconds(2900))
        // It stays there, for a paste by hand.
        #expect(w.text == "Spoken.")
    }

    @Test func anAppThatReadsJustAfterThreeSecondsIsTooLate() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(await w.paster.outcome() != .read)
        // It stays, for a paste by hand.
        #expect(w.text == "Spoken.")
    }

    /// Known limit: a clipboard manager that ignores the transient marker looks the same as the app in front.
    @Test func aClipboardManagerThatReadsFirstCountsAsReading() async {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(w.text == "Spoken.")
        #expect(await w.paster.outcome() == .read)
    }

    @Test func eachTextHasItsOwnAnswer() async {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("First.", restore: true)
        async let first = w.paster.outcome() == .read
        await Task.yield()
        w.readsAfter = .zero
        _ = await w.paster.paste("Second.", restore: true)
        #expect(await w.paster.outcome() == .read)
        #expect(await !first)
    }

    @Test func somethingCopiedBeforeItWasReadMeansNotRead() async throws {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: true)
        async let answer = w.paster.outcome() == .read
        try await Task.sleep(for: .milliseconds(50))
        w.copy("Copied just now")
        #expect(await !answer)
        #expect(w.text == "Copied just now")
    }

    @Test func textLeftOnTheClipboardIsThereEvenIfNobodyReadItYet() async throws {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: false)
        try await untilRestored(w)
        #expect(w.text == "Spoken.")
        #expect(w.sent == 1)
    }

    // MARK: When not to paste

    /// Nowhere to paste: the next thing done with the text is pasting it somewhere, so it stays, for real.
    @Test(arguments: [true, false]) func anUnreadTextStaysOnTheClipboard(restore: Bool) async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        w.paster.prepare()
        _ = await w.paster.paste("Spoken.", restore: restore)
        #expect(await w.paster.outcome() == .leftOnClipboard)
        #expect(w.text == "Spoken.")
        // Ordinary text, which a clipboard manager keeps, and on this Mac only.
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.TransientType")) == false)
        #expect(w.options.allSatisfy { $0 == .currentHostOnly })
    }

    @Test(arguments: ["text", "picture", "file"]) func aPastedTextGivesTheClipboardBack(kind: String) async throws {
        let w = World()
        w.pasteboard.clearContents()
        switch kind {
        case "text": w.pasteboard.setString("Copied earlier", forType: .string)
        case "picture": w.pasteboard.setData(Data([1, 2, 3, 4]), forType: .png)
        default: w.pasteboard.writeObjects([URL(filePath: "/made-up/talk.mp4") as NSURL])
        }
        let before = w.contents
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(await w.paster.outcome() == .read)
        try await untilRestored(w)
        #expect(w.contents == before)
    }

    @Test func somethingCopiedMeanwhileStays() async throws {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: true)
        async let answer = w.paster.outcome()
        try await Task.sleep(for: .milliseconds(50))
        w.copy("Copied just now")
        #expect(await answer == .replaced)
        #expect(w.text == "Copied just now")
    }

    /// Some apps take a ⌘V without any text field. When it certainly wasn't one, the text also stays.
    @Test(arguments: [true, false]) func aReadTextOutsideATextFieldStaysToo(restore: Bool) async throws {
        let w = World()
        w.copy("Copied earlier")
        w.field = FocusedField(isSecure: false, characterBefore: nil, isCertainlyNoTextField: true)
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: restore) == .pasted)
        #expect(await w.paster.outcome() == .readAndLeft)
        #expect(w.sent == 1 && w.text == "Spoken.")
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.TransientType")) == false)
    }

    @Test func missingPermissionCopiesAsOrdinaryText() async {
        let w = World()
        w.copy("Copied earlier")
        w.canPost = false
        #expect(await w.paster.paste("Spoken.", restore: true) == .noPermission)
        #expect(w.sent == 0 && w.text == "Spoken.")
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.TransientType")) == false)
        #expect(w.options == [.currentHostOnly])
    }

    /// The give-back of an earlier paste is dropped, or it would overwrite what was copied for a paste by hand.
    @Test(arguments: [true, false]) func aCopyAfterAnUnfinishedPasteStays(isScreenLocked: Bool) async throws {
        let w = World()
        w.copy("Copied earlier")
        _ = await w.paster.paste("First.", restore: true)
        if isScreenLocked {
            w.isLocked = true
        } else {
            w.canPost = false
        }
        _ = await w.paster.paste("Second.", restore: true)
        try await Task.sleep(for: .seconds(3.2))
        #expect(w.text == "Second.")
    }

    @Test func aReplacedTextSaysSo() async throws {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("First.", restore: true)
        async let first = w.paster.outcome()
        _ = await w.paster.paste("Second.", restore: true)
        #expect(await first == .replaced)
    }

    @Test func aTextThatStaysHasNoTransientMark() async {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: false)
        #expect(await w.paster.outcome() == .leftOnClipboard)
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.TransientType")) == false)
    }

    /// The space was for the field it was pasted into; a paste by hand goes somewhere else.
    @Test(arguments: [true, false]) func aTextThatStaysStartsWithItsFirstWord(isRead: Bool) async {
        let w = World()
        w.field = FocusedField(isSecure: false, characterBefore: "d", isCertainlyNoTextField: isRead)
        w.readsAfter = isRead ? Duration.zero : nil
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(await w.paster.outcome() == (isRead ? .readAndLeft : .leftOnClipboard))
        #expect(w.text == "Spoken.")
        // What was pasted had the space.
        if isRead { #expect(w.pasted == [" Spoken."]) }
    }

    @Test func theNextDictationKeepsTheCopiedText() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.readsAfter = nil
        _ = await w.paster.paste("First.", restore: true)
        #expect(await w.paster.outcome() == .leftOnClipboard)
        w.readsAfter = Duration.zero
        w.paster.prepare()
        _ = await w.paster.paste("Second.", restore: true)
        #expect(await w.paster.outcome() == .read)
        try await untilRestored(w)
        #expect(w.text == "First.")
    }

    /// Every other text that stays is ordinary: a clipboard manager keeps it.
    @Test func anOrdinaryTextThatStaysIsNotConcealed() async {
        let w = World()
        w.readsAfter = nil
        _ = await w.paster.paste("Ordinary.", restore: true)
        #expect(await w.paster.outcome() == .leftOnClipboard)
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")) == false)
    }

    @Test func aTextGoesIntoAPasswordFieldAsIntoAnyOther() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.field = FocusedField(isSecure: true, characterBefore: nil)
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: true) == .pasted)
        #expect(w.pasted == ["Spoken."])
        try await untilRestored(w)
        #expect(w.text == "Copied earlier")
    }

    /// Marked from the moment it is there: a clipboard history must not take it in the half second before it is read.
    @Test(arguments: [true, false]) func aTextForASecretPlaceIsConcealedFromTheStart(restore: Bool) async throws {
        let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
        let w = World()
        w.copy("Copied earlier")
        w.field = FocusedField(isSecure: true, characterBefore: nil)
        _ = await w.paster.paste("Spoken.", restore: restore)
        #expect(w.pastedTypes.last?.contains(concealed) == true)
        if !restore {
            // Left there, as the setting asks, and still marked.
            #expect(await w.paster.outcome() == .read)
            #expect(w.pasteboard.types?.contains(concealed) == true)
        }
        w.field = FocusedField(isSecure: false, characterBefore: nil)
        _ = await w.paster.paste("Ordinary.", restore: restore)
        #expect(w.pastedTypes.last?.contains(concealed) == false)
    }

    /// Also when macOS gives the dot that hides a password as the character before the cursor.
    @Test func nothingIsPutInFrontInAPasswordFieldOrUnderSecureInput() async {
        let w = World()
        w.field = FocusedField(isSecure: true, characterBefore: ".")
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(w.pasted == ["Spoken."])
    }

    @Test func aTextNobodyTookUnderSecureInputStaysConcealed() async {
        let w = World()
        w.field = FocusedField(isSecure: true, characterBefore: nil)
        w.readsAfter = nil
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(await w.paster.outcome() == .leftOnClipboard)
        #expect(w.text == "Spoken.")
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
    }

    @Test(arguments: [false, true]) func nothingIsPastedWhileTheScreenIsLocked(underSecureInput: Bool) async {
        let w = World()
        w.copy("Copied earlier")
        w.field = FocusedField(isSecure: underSecureInput, characterBefore: nil)
        w.isLocked = true
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: true) == .locked)
        #expect(w.sent == 0 && w.pasted.isEmpty)
        #expect(w.text == "Spoken.")
        #expect(w.pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")) == underSecureInput)
        #expect(w.options == [.currentHostOnly])
    }

    @Test func aScreenLockedWhileWaitingForTheKeyGetsNothing() async {
        let w = World()
        w.isShortcutDown = true
        async let result = w.paster.paste("Spoken.", restore: true)
        // Locked only once the paste waits for the key, so that only the second look can see it.
        while w.keyAsked == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        w.isLocked = true
        w.isShortcutDown = false
        #expect(await result == .locked)
        #expect(w.pasted.isEmpty)
    }

    @Test func withoutPermissionTheTextStaysOnTheClipboard() async throws {
        let w = World()
        w.copy("Copied earlier")
        w.canPost = false
        w.paster.prepare()
        #expect(await w.paster.paste("Spoken.", restore: true) == .noPermission)
        #expect(w.pasted.isEmpty)
        try await pastTheLongestOffer()
        #expect(w.text == "Spoken.")
    }

    // MARK: How the text goes out

    @Test func theTextIsMarkedTransientAndStaysOnThisMac() async {
        let w = World()
        _ = await w.paster.paste("Spoken.", restore: true)
        #expect(w.pastedTypes.first?.contains(.init("org.nspasteboard.TransientType")) == true)
        #expect(w.options == [.currentHostOnly])
    }

    @Test func whatComesBackAlsoStaysOnThisMac() async throws {
        // A password may have been copied as this-Mac-only. That can't be read back, so it is always assumed.
        let w = World()
        w.copy("Copied earlier")
        _ = await w.paster.paste("Spoken.", restore: true)
        try await untilRestored(w)
        #expect(w.text == "Copied earlier")
        #expect(w.options == [.currentHostOnly, .currentHostOnly])
    }

    @Test func itWaitsOnlyWhileTheShortcutIsDown() async {
        let w = World()
        w.isShortcutDown = true
        async let result = w.paster.paste("Spoken.", restore: true)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(w.pasted.isEmpty)
        w.isShortcutDown = false
        #expect(await result == .pasted)
        #expect(w.pasted == ["Spoken."])
    }

    @Test func aSpaceIsAddedOnlyWhenNeeded() async {
        let w = World()
        w.field = FocusedField(isSecure: false, characterBefore: "d")
        _ = await w.paster.paste("Next.", restore: true)
        w.field = FocusedField(isSecure: false, characterBefore: nil)
        _ = await w.paster.paste("Next.", restore: true)
        #expect(w.pasted == [" Next.", "Next."])
    }
}
