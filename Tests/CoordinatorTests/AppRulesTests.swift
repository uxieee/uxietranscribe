import Contracts
import Foundation
import Platform
import Testing

@testable import Coordinator

@MainActor @Suite struct SettingsFollowerTests {
    @MainActor private final class Log { var lines: [String] = [] }

    private func make() -> (SettingsFollower, Log) {
        let log = Log()
        let follower = SettingsFollower(
            shortcut: { log.lines.append("shortcut \($0) \($1)") },
            microphone: { log.lines.append("microphone \($0 ?? "default")") },
            placement: { log.lines.append("placement \($0)") },
            pill: { log.lines.append("pill") },
            openAtLogin: { log.lines.append("login \($0)") },
            model: { log.lines.append("model \($0)") }, screen: { log.lines.append("screen \($0)") })
        return (follower, log)
    }

    @Test func everythingIsAppliedAtLaunch() {
        let (follower, log) = make()
        var s = AppSettings()
        s.microphoneUID = "usb"
        s.pillPlacement = .top
        follower.apply(s)
        #expect(log.lines == [
            "shortcut \(Shortcut.modifier(keyCode: 63)) toggle", "microphone usb", "placement top", "pill", "login true",
            "model ultra",
        ])
    }

    @Test func onlyWhatChangedIsAppliedLater() {
        let changes: [((inout AppSettings) -> Void, [String])] = [
            ({ $0.shortcut = .key(keyCode: 96) }, ["shortcut \(Shortcut.key(keyCode: 96)) toggle"]),
            ({ $0.mode = .hold }, ["shortcut \(Shortcut.modifier(keyCode: 63)) hold"]),
            ({ $0.microphoneUID = "usb" }, ["microphone usb"]),
            ({ $0.pillPlacement = .top }, ["placement top"]),
            ({ $0.pillAlwaysVisible = true }, ["pill"]),
            ({ $0.openAtLogin = false }, ["login false"]),
            ({ $0.model = .v3 }, ["model v3"]),
            // Read by the controller for each dictation.
            ({ $0.cleanText = false }, []),
            ({ $0.restoreClipboard = false }, []),
            ({ _ in }, []),
        ]
        for (change, expected) in changes {
            let (follower, log) = make()
            follower.apply(AppSettings())
            log.lines = []
            var s = AppSettings()
            change(&s)
            follower.apply(s)
            #expect(log.lines == expected)
        }
    }
}

@Suite struct ProblemRulesTests {
    private func find(
        canPost: Bool = true, microphone: Bool = true, model: ModelStatus = .ready, secure: Bool = false,
        shortcut: Shortcut = .modifier(keyCode: 63), recording: Bool = false, now: AppModel.Problem? = nil
    ) -> AppModel.Problem? {
        ProblemRules.problem(
            canPost: canPost, microphoneAllowed: microphone, model: model, secureInput: secure, shortcut: shortcut,
            isRecording: recording, now: now)
    }

    /// Its warning has the Stop button, the only way left to end the recording.
    @Test(arguments: [ModelStatus.ready, .absent, .downloading(0.5), .failed("x")])
    func whileRecordingAPasswordFieldComesBeforeEverythingElse(model: ModelStatus) {
        #expect(
            find(canPost: false, microphone: false, model: model, secure: true, shortcut: .key(keyCode: 96), recording: true)
                == .secureInput)
    }

    @Test func aPasswordFieldDoesNotHideOtherProblemsFromALoneModifier() {
        #expect(find(model: .absent, secure: true, recording: true) == .modelMissing)
    }

    @Test func nothingWrongShowsNothing() { #expect(find() == nil) }

    @Test func eachProblemIsFound() {
        #expect(find(canPost: false) == .keyAccess)
        #expect(find(microphone: false) == .microphone)
        for status in [ModelStatus.absent, .downloading(0.5), .failed("x")] { #expect(find(model: status) == .modelMissing) }
        #expect(find(model: .preparing) == nil)
    }

    @Test func theMostImportantComesFirst() {
        #expect(find(canPost: false, microphone: false, model: .absent, secure: true, shortcut: .key(keyCode: 96)) == .keyAccess)
        #expect(find(microphone: false, model: .absent) == .microphone)
    }

    @Test(arguments: [Shortcut.key(keyCode: 96), .combo(keyCode: 49, modifiers: 0x40000)])
    func aPasswordFieldBlocksShortcutsWithAnOrdinaryKey(shortcut: Shortcut) {
        #expect(find(secure: true, shortcut: shortcut) == .secureInput)
        #expect(find(secure: false, shortcut: shortcut, now: .secureInput) == nil)
    }

    @Test(arguments: [UInt16(63), 61]) func aPasswordFieldDoesNotBlockALoneModifier(key: UInt16) {
        #expect(find(secure: true, shortcut: .modifier(keyCode: key)) == nil)
    }

    @Test func aMicrophoneThatWouldNotOpenStaysAProblemUntilItWorks() {
        // Permission is fine, so only the next working recording can clear it.
        #expect(find(now: .microphone) == .microphone)
        #expect(find(now: .keyAccess) == nil)
        #expect(find(now: .modelMissing) == nil)
    }
}

@MainActor @Suite struct ModelLoaderTests {
    private struct Broken: Error {}
    @MainActor private final class World {
        var loads: [ModelID] = []
        var fails = false
        var isStuck = false
        private(set) var loader: ModelLoader!
        init() { loader = ModelLoader { [weak self] id in try await self?.load(id) } }
        private func load(_ id: ModelID) async throws {
            loads.append(id)
            while isStuck { try? await Task.sleep(for: .milliseconds(1)) }
            if fails { throw Broken() }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(30)) }
    }

    @Test func theChosenModelLoadsOnceItIsThere() async {
        let w = World()
        w.loader.choose(.ultra)
        w.loader.changed(.ultra, .absent)
        w.loader.changed(.v3, .ready)
        await w.settle()
        #expect(w.loads.isEmpty)
        w.loader.changed(.ultra, .downloading(0.5))
        w.loader.changed(.ultra, .ready)
        await w.settle()
        #expect(w.loads == [.ultra])
    }

    @Test func aModelThatIsLoadingIsNotLoadedTwice() async {
        let w = World()
        w.isStuck = true
        w.loader.changed(.ultra, .ready)
        w.loader.choose(.ultra)
        await w.settle()
        w.loader.changed(.ultra, .ready)
        w.loader.choose(.ultra)
        await w.settle()
        #expect(w.loads == [.ultra])
        w.isStuck = false
        await w.settle()
    }

    @Test func choosingAnotherModelLoadsIt() async {
        let w = World()
        w.loader.changed(.ultra, .ready)
        w.loader.changed(.v3, .ready)
        w.loader.choose(.ultra)
        await w.settle()
        w.loader.choose(.v3)
        await w.settle()
        #expect(w.loads == [.ultra, .v3])
        #expect(w.loader.status == .ready)
    }

    @Test func aBrokenModelLoadsAgainAfterAnotherDownload() async {
        let w = World()
        w.fails = true
        w.loader.choose(.ultra)
        w.loader.changed(.ultra, .ready)
        await w.settle()
        w.loader.changed(.ultra, .failed("damaged"))
        #expect(w.loader.status == .failed("damaged"))
        await w.settle()
        #expect(w.loads == [.ultra])
        w.fails = false
        w.loader.changed(.ultra, .downloading(0))
        w.loader.changed(.ultra, .ready)
        await w.settle()
        #expect(w.loads == [.ultra, .ultra])
    }
}

@MainActor @Suite struct HookedPasterTests {
    @MainActor private final class Inner: Pasting {
        var log: [String] = []
        var result = PasteResult.pasted
        func prepare() { log.append("prepare") }
        func paste(_ text: String, restore: Bool) async -> PasteResult {
            log.append("paste \(restore)")
            return result
        }
        var isRead = true
        func outcome() async -> PasteOutcome { isRead ? .read : .leftOnClipboard }
    }

    @Test func thePanelClosesBeforeThePasteLooksAtTheField() async {
        let inner = Inner()
        let paster = HookedPaster(inner, before: { inner.log.append("close panel") }, read: { inner.log.append("read") })
        paster.prepare()
        #expect(await paster.paste("Hello", restore: true) == .pasted)
        // Sent isn't read: nothing counts yet.
        #expect(inner.log == ["prepare", "close panel", "paste true"])
        #expect(await paster.outcome() == .read)
        #expect(inner.log == ["prepare", "close panel", "paste true", "read"])
    }

    @Test func aTextNobodyReadDoesNotCount() async {
        let inner = Inner()
        inner.isRead = false
        var count = 0
        let paster = HookedPaster(inner, before: {}, read: { count += 1 })
        #expect(await paster.paste("Hello", restore: true) == .pasted)
        #expect(await paster.outcome() == .leftOnClipboard)
        #expect(count == 0)
    }

    @Test(arguments: [PasteResult.locked, .noPermission]) func onlyARealPasteCounts(result: PasteResult) async {
        let inner = Inner()
        inner.result = result
        var count = 0
        let paster = HookedPaster(inner, before: {}, read: { count += 1 })
        #expect(await paster.paste("Hello", restore: false) == result)
        #expect(count == 0)
    }
}

@Suite struct ArrivingAccessTests {
    @Test func itIsToldOnceWhenItComesWhileTheAppRuns() {
        var access = ArrivingAccess()
        #expect([false, false, true, true].map { access.arrived($0) } == [false, false, true, false])
        // Taken away and given again.
        #expect([false, true].map { access.arrived($0) } == [false, true])
    }

    /// Given before the app started, the microphone is made ready at launch as ever.
    @Test func accessThereFromTheStartIsNoNews() {
        var access = ArrivingAccess()
        #expect([true, true].map { access.arrived($0) } == [false, false])
    }
}

@MainActor @Suite struct ShortcutGateTests {
    private func press(
        _ action: HotkeyAction = .start, model: ModelStatus = .ready, loaded: Bool = false, microphone: Bool = true,
        setupOpen: Bool = false
    ) -> ShortcutGate.Answer {
        ShortcutGate.answer(action, model: model, hasLoadedModel: loaded, microphoneAllowed: microphone, isSetupOpen: setupOpen)
    }

    @Test(arguments: [ModelStatus.absent, .downloading(0.5), .failed("x")])
    func withoutAModelAPressOpensSetupOrIsIgnoredThere(model: ModelStatus) {
        #expect(press(model: model) == .openSetup)
        // Setup itself asks for a key press before the model is there.
        #expect(press(model: model, setupOpen: true) == .ignore)
        // Another model is loaded and still works.
        #expect(press(model: model, loaded: true) == .act)
    }

    @Test func aModelThatIsOnlyPreparingRecords() {
        #expect(press(model: .preparing) == .act)
        #expect(press(model: .preparing, setupOpen: true) == .ignore)
        #expect(press(model: .ready) == .act)
        #expect(press(model: .ready, setupOpen: true) == .act)
    }

    @Test func withoutTheMicrophoneAPressOpensSetupInsteadOfRecordingSilence() {
        #expect(press(microphone: false) == .openSetup)
        #expect(press(loaded: true, microphone: false) == .openSetup)
        #expect(press(microphone: false, setupOpen: true) == .ignore)
    }

    @Test(arguments: [HotkeyAction.stop, .cancel]) func whateverIsRunningCanAlwaysBeStopped(action: HotkeyAction) {
        for model in [ModelStatus.absent, .preparing, .ready] {
            for isOpen in [true, false] {
                #expect(press(action, model: model, microphone: false, setupOpen: isOpen) == .act)
            }
        }
    }

    /// The loader follows the model on its own, so closing setup during the download changes nothing.
    @Test func theShortcutComesToLifeWhenTheDownloadEndsWithSetupClosed() async {
        let loader = ModelLoader { _ in }
        func press() -> ShortcutGate.Answer {
            self.press(model: loader.status, loaded: loader.hasLoaded)
        }
        loader.choose(.ultra)
        loader.changed(.ultra, .absent)
        #expect(press() == .openSetup)
        loader.changed(.ultra, .downloading(0.5))
        #expect(press() == .openSetup)
        loader.changed(.ultra, .preparing)
        #expect(press() == .act)
        loader.changed(.ultra, .ready)
        #expect(press() == .act)
        for _ in 0..<500 where !loader.hasLoaded { try? await Task.sleep(for: .milliseconds(2)) }
        #expect(loader.hasLoaded)
        // Another one is chosen that isn't there yet: the first keeps working.
        loader.choose(.v3)
        loader.changed(.v3, .downloading(0))
        #expect(press() == .act)
    }

    @Test func aModelThatDoesNotLoadIsNotLoaded() async {
        struct Broken: Error {}
        let loader = ModelLoader { _ in throw Broken() }
        loader.choose(.ultra)
        loader.changed(.ultra, .ready)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!loader.hasLoaded)
    }
}

/// Check 2 and 15 of the screen: only the switch ever asks macOS.
@MainActor @Suite struct ScreenAccessTests {
    private final class Mac {
        var allowed = false
        var asks = 0
    }

    private func make(_ mac: Mac, _ defaults: UserDefaults) -> ScreenAsking {
        ScreenAsking(canSee: { mac.allowed }, ask: { mac.asks += 1 }, defaults: defaults)
    }

    private func emptyDefaults() -> (UserDefaults, String) {
        let name = "uxie-test-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func turningTheSwitchOnAsksOnceAndNotAgainAfterARefusal() {
        let mac = Mac()
        let (defaults, name) = emptyDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let asking = make(mac, defaults)
        #expect(asking.access == .unknown)
        #expect(mac.asks == 0)
        asking.switchedOn()
        asking.switchedOn()
        #expect(mac.asks == 1)
        #expect(asking.access == .refused)
        // Said also after a restart, without asking.
        #expect(make(mac, defaults).access == .refused)
        #expect(mac.asks == 1)
    }

    @Test func whereItIsAllowedNothingIsAsked() {
        let mac = Mac()
        mac.allowed = true
        let (defaults, name) = emptyDefaults()
        defer { defaults.removePersistentDomain(forName: name) }
        let asking = make(mac, defaults)
        asking.switchedOn()
        #expect(mac.asks == 0)
        #expect(asking.access == .allowed)
    }

    @Test(arguments: [true, false])
    func theScreenIsToldOnlyWhenTheSwitchIsFlippedNeverAtLaunch(onAtLaunch: Bool) {
        var told: [Bool] = []
        let follower = SettingsFollower(
            shortcut: { _, _ in }, microphone: { _ in }, placement: { _ in }, pill: {}, openAtLogin: { _ in },
            model: { _ in }, screen: { told.append($0) })
        var settings = AppSettings()
        settings.recordScreen = onAtLaunch
        follower.apply(settings)
        #expect(told.isEmpty)
        settings.cleanText.toggle()
        follower.apply(settings)
        #expect(told.isEmpty)
        settings.recordScreen.toggle()
        follower.apply(settings)
        #expect(told == [!onAtLaunch])
    }
}
