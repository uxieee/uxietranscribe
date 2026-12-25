import AppKit
import Contracts
import Foundation
import Storage
import Testing

@testable import Screens

@MainActor @Suite(.timeLimit(.minutes(5))) struct SetupTests {
    /// The Mac, as the setup sees it.
    @MainActor final class Mac {
        var microphone = MicrophoneAccess.notAsked
        var canPost = false
        var keyArrived = false
        var model = ModelStatus.absent
        var spoke = false

        var checks: SetupChecks {
            SetupChecks(
                microphone: { self.microphone },
                keyAccess: { KeyAccess(canPost: self.canPost, keyArrived: self.keyArrived) },
                model: { self.model },
                tryIt: { self.spoke })
        }
    }

    func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "uxie-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let name = folder.appending(path: "setup").path(percentEncoded: false)
        let defaults = try #require(UserDefaults(suiteName: name))
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        try await body(defaults)
    }

    @Test func stepsAreDoneOneByOneUntilTheEnd() async throws {
        try await withDefaults { defaults in
            let mac = Mac()
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            await flow.refresh()
            #expect(flow.done.isEmpty)
            #expect(flow.current == .microphone)
            mac.microphone = .allowed
            await flow.refresh()
            #expect(flow.current == .keyAccess)
            (mac.canPost, mac.keyArrived) = (true, true)
            await flow.refresh()
            #expect(flow.current == .model)
            mac.model = .downloading(0.5)
            await flow.refresh()
            #expect(flow.current == .model)
            #expect(flow.model == .downloading(0.5))
            mac.model = .ready
            await flow.refresh()
            #expect(flow.current == .tryIt)
            #expect(!flow.isFinished)
            mac.spoke = true
            await flow.refresh()
            #expect(flow.current == nil)
            #expect(flow.done == Set(SetupFlow.Step.allCases))
            #expect(flow.isFinished)
        }
    }

    @Test func quittingHalfwayResumesAtTheFirstUnfinishedStep() async throws {
        try await withDefaults { defaults in
            let mac = Mac()
            mac.microphone = .allowed
            (mac.canPost, mac.keyArrived) = (true, true)
            await SetupFlow(checks: mac.checks, defaults: defaults).refresh()

            mac.keyArrived = false  // A new launch has seen no key yet.
            let again = SetupFlow(checks: mac.checks, defaults: defaults)
            await again.refresh()
            #expect(again.done == [.microphone, .keyAccess])
            #expect(again.current == .model)
            #expect(!again.isFinished)
        }
    }

    @Test func keyAccessNeedsThePermissionAndARealKey() async throws {
        for (canPost, keyArrived) in [(false, false), (true, false), (false, true)] {
            try await withDefaults { defaults in
                let mac = Mac()
                (mac.canPost, mac.keyArrived) = (canPost, keyArrived)
                let flow = SetupFlow(checks: mac.checks, defaults: defaults)
                await flow.refresh()
                #expect(!flow.done.contains(.keyAccess), "\(canPost) \(keyArrived)")
                (mac.canPost, mac.keyArrived) = (true, true)
                await flow.refresh()
                #expect(flow.done.contains(.keyAccess))
                // A key seen earlier doesn't make up for a permission taken away.
                mac.canPost = false
                await flow.refresh()
                #expect(!flow.done.contains(.keyAccess))
            }
        }
    }

    @Test func relaunchIsOfferedOnceSettingsWereOpenedAndSetupGoesOnAfterIt() async throws {
        try await withDefaults { defaults in
            let mac = Mac()
            mac.microphone = .allowed
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            await flow.refresh()
            #expect(flow.current == .keyAccess)
            #expect(!flow.offersRelaunch)
            flow.openedKeyAccessSettings()
            await flow.refresh()
            // Until a relaunch, macOS keeps telling the app it has no access.
            #expect(flow.offersRelaunch)

            mac.canPost = true
            let relaunched = SetupFlow(checks: mac.checks, defaults: defaults)
            await relaunched.refresh()
            #expect(relaunched.current == .keyAccess)
            #expect(relaunched.keyAccess.canPost)
            mac.keyArrived = true
            await relaunched.refresh()
            #expect(relaunched.current == .model)
            #expect(!relaunched.offersRelaunch)
        }
    }

    @Test func setupHasFourSteps() {
        #expect(SetupFlow.Step.allCases == [.microphone, .keyAccess, .model, .tryIt])
    }

    /// An older version was left at a step there is no more: allowed, downloaded, nothing tried.
    @Test func anUnfinishedSetupGoesOn() async throws {
        try await withDefaults { defaults in
            defaults.set(true, forKey: "setup.keyArrived")
            let mac = Mac()
            mac.microphone = .allowed
            (mac.canPost, mac.model) = (true, .ready)
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            await flow.refresh()
            #expect(flow.current == .tryIt)
            #expect(!flow.isFinished)
        }
    }

    /// Every state on the before list says what it must.
    @Test func everyStateOfTheSetupIsSaid() async throws {
        typealias Setting = (Mac) -> Void
        let ready: Setting = { ($0.microphone, $0.canPost, $0.keyArrived, $0.model) = (.allowed, true, true, .ready) }
        let states: [(String, Setting, [String])] = [
            ("microphone", { _ in }, ["Allow the microphone", "record a meeting", "never saved", "Allow"]),
            ("refused", { $0.microphone = .denied }, ["turned off", "Open Settings"]),
            ("keys", { $0.microphone = .allowed }, ["Let it paste for you", "strong warning", "Protection Override", "uxietranscribe", "full access", "Open Settings"]),
            ("pressed", { ($0.microphone, $0.canPost) = (.allowed, true) }, ["Access is on", "Relaunch"]),
            ("model", { ready($0); $0.model = .absent }, ["Get the speech model", "630 MB", "Download"]),
            ("downloading", { ready($0); $0.model = .downloading(0.38) }, ["Downloading, 38%"]),
            ("preparing", { ready($0); $0.model = .preparing }, ["Preparing"]),
            ("failed", { ready($0); $0.model = .failed("Made-up failure.") }, ["Made-up failure", "Try again"]),
            ("try", ready, ["Try it", "again to stop", "Skip"]),
            ("done", { ready($0); $0.spoke = true }, ["All set", "in any app", "Start"]),
        ]
        for (name, set, words) in states {
            try await withDefaults { defaults in
                let mac = Mac()
                set(mac)
                let flow = SetupFlow(checks: mac.checks, defaults: defaults)
                await flow.refresh()
                let view = SetupView(
                    flow: flow, actions: SetupActions(), settings: SettingsStore(defaults: defaults),
                    microphones: { [] }, clipboardBlocked: false)
                let drawn = Drawn(view, width: SetupView.width, height: SetupView.height)
                defer { drawn.close() }
                try await drawn.read(until: words[0])
                try await drawn.settle()
                for word in words { #expect(drawn.shows(word), "\(name), \(word): \(drawn.lines.map(\.text))") }
            }
        }
    }

    @Test(.keyWindow) func theMicrophoneListFollowsWhatIsConnectedWhileSetupIsOpen() async throws {
        try await withDefaults { defaults in
            let built = (uid: "built-in", name: "MacBook microphone")
            let other = (uid: "usb", name: "USB Microphone")
            var connected = [built]
            let flow = SetupFlow(checks: Mac().checks, defaults: defaults)
            let settings = SettingsStore(defaults: defaults)
            let setup = SetupWindow(
                flow: flow, actions: SetupActions(), settings: settings, microphones: { connected })
            setup.show()
            defer { setup.window.close() }
            await eventually { flow.connected.count == 1 }
            #expect(flow.connected.map(\.uid) == ["built-in"])

            connected = [built, other]
            await eventually { flow.connected.count == 2 }
            #expect(flow.connected.map(\.uid) == ["built-in", "usb"])

            connected = [built]
            await eventually { flow.connected.count == 1 }
            #expect(flow.connected.map(\.uid) == ["built-in"])
        }
    }

    /// No microphone is picked for anyone by its name, whichever is connected.
    @Test func setupStartsWithTheMacsDefaultMicrophone() async throws {
        try await withDefaults { defaults in
            let settings = SettingsStore(defaults: defaults)
            let flow = SetupFlow(checks: Mac().checks, defaults: defaults)
            flow.microphonesNow(
                [(uid: "built-in", name: "MacBook microphone"), (uid: "usb", name: "USB Microphone")])
            #expect(settings.value.microphoneUID == nil)
        }
    }

    @Test func aPickedMicrophoneStays() async throws {
        for pick in ["built-in", nil] as [String?] {
            try await withDefaults { defaults in
                let settings = SettingsStore(defaults: defaults)
                let flow = SetupFlow(checks: Mac().checks, defaults: defaults)
                flow.pickMicrophone(pick, in: settings)
                flow.microphonesNow([(uid: "usb", name: "USB Microphone")])
                #expect(settings.value.microphoneUID == pick)
            }
        }
    }

    /// A Mac with nothing set up: each step is done by pressing its button, from the first to the last.
    /// With `UXIE_PICTURES=<folder>` every step is kept as a picture.
    @Test func aNewUserGetsThroughSetup() async throws {
        try await withDefaults { defaults in
            let mac = Mac()
            let settings = SettingsStore(defaults: defaults)
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            var closed = false
            let actions = SetupActions(
                askForMicrophone: { mac.microphone = .allowed },
                openKeyAccessSettings: { (mac.canPost, mac.keyArrived) = (true, true) },
                downloadModel: { mac.model = .ready })
            let view = SetupView(
                flow: flow, actions: actions, settings: settings,
                microphones: { [(uid: "built-in", name: "MacBook microphone")] }, close: { closed = true },
                clipboardBlocked: false)
            let drawn = Drawn(view, width: SetupView.width, height: SetupView.height)
            defer { drawn.close() }
            @MainActor func step(_ title: String, _ picture: String, then button: String) async throws {
                try await drawn.read(until: title)
                try await drawn.settle()
                #expect(drawn.shows(title), "\(picture): \(drawn.lines.map(\.text))")
                try drawn.keep("setup-\(picture)")
                // The button stands under everything else, so it is the last line that says it.
                let line = try #require(
                    drawn.lines.filter { $0.text == button }.min { $0.at.y < $1.at.y },
                    "\(button): \(drawn.lines.map(\.text))")
                try drawn.click(at: line.at)
            }
            try await step("Allow the microphone", "1-microphone", then: "Allow")
            try await step("Let it paste for you", "2-key-access", then: "Open Settings")
            try await step("Get the speech model", "3-model", then: "Download")
            try await step("Try it", "4-try-it", then: "Skip")
            try await step("All set", "5-all-set", then: "Start")
            #expect(closed && flow.isFinished)
            #expect(settings.value.microphoneUID == nil)
        }
    }

    @Test func galleryAndPictureSettingsStayInMemory() throws {
        let folder = URL.libraryDirectory.appending(path: "Preferences")
        func files() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: folder.path())) }
        let before = try files()
        let standard = UserDefaults.standard.data(forKey: "settings")
        let defaults = MemoryDefaults()
        let settings = SettingsStore(defaults: defaults)
        settings.value.mode = .hold
        #expect(SettingsStore(defaults: defaults).value.mode == .hold)
        #expect(SettingsStore(defaults: MemoryDefaults()).value == AppSettings())
        let flow = SetupFlow(checks: Mac().checks, defaults: defaults)
        flow.skipTrying()
        #expect(defaults.bool(forKey: "setup.tried"))
        #expect(!UserDefaults.standard.bool(forKey: "setup.tried"))
        #expect(UserDefaults.standard.data(forKey: "settings") == standard)
        #expect(try files().subtracting(before).filter { $0.contains("uxietranscribe") }.isEmpty)
    }

    /// `textFirst`: the sentence can land before or slightly after the step counts as done.
    @Test(.keyWindow, arguments: [true, false])
    func theSentenceStaysUntilTheWindowCloses(textFirst: Bool) async throws {
        try await withDefaults { defaults in
            let mac = Mac()
            mac.microphone = .allowed
            (mac.canPost, mac.keyArrived, mac.model) = (true, true, .ready)
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            let setup = SetupWindow(
                flow: flow, actions: SetupActions(), settings: SettingsStore(defaults: defaults), microphones: { [] })
            setup.show()
            defer { setup.window.close() }
            await eventually { Self.box(in: setup.window) != nil }
            let box = try #require(Self.box(in: setup.window))

            let say: @MainActor (String) -> Void = { box.insertText($0, replacementRange: box.selectedRange()) }
            if textFirst { say("Made-up sentence.") }
            mac.spoke = true
            await eventually { flow.isFinished }
            #expect(flow.isFinished)
            // Long enough for the finished step to be drawn.
            try? await Task.sleep(for: .milliseconds(300))
            if !textFirst { say("Made-up sentence.") }
            try? await Task.sleep(for: .milliseconds(700))
            #expect(Self.box(in: setup.window) === box)
            #expect(box.string == "Made-up sentence.")

            say(" And another.")
            try? await Task.sleep(for: .milliseconds(700))
            #expect(Self.box(in: setup.window)?.string == "Made-up sentence. And another.")

            // Opened again later, there is nothing left to try.
            setup.window.close()
            setup.show()
            try? await Task.sleep(for: .milliseconds(300))
            #expect(Self.box(in: setup.window) == nil)
        }
    }

    static func box(in window: NSWindow) -> NSTextView? {
        func find(_ view: NSView?) -> NSTextView? {
            guard let view else { return nil }
            if let text = view as? NSTextView { return text }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window.contentView)
    }

    /// The drawn switch looks real, so clicking it does what "Open Settings" does.
    @Test func aClickOnTheDrawnSwitchOpensSettings() async throws {
        try await withDefaults { defaults in
            var opened = 0
            let mac = Mac()
            mac.microphone = .allowed
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            await flow.refresh()
            let view = SetupView(
                flow: flow, actions: SetupActions(openKeyAccessSettings: { opened += 1 }),
                settings: SettingsStore(defaults: defaults), microphones: { [] })
            let drawn = Drawn(view, width: SetupView.width, height: SetupView.height)
            defer { drawn.close() }
            try await drawn.read(until: "Protection Override")
            try await drawn.settle()
            let line = try #require(drawn.lines.first { $0.text.contains("Protection Override") })
            // The switch is at the card's right end.
            try drawn.click(at: CGPoint(x: SetupView.width - 60 - 30, y: line.at.y - 8))
            await eventually { opened == 1 }
            #expect(opened == 1)
            #expect(flow.offersRelaunch)
        }
    }

    @Test func theKeyAccessWordsWarnFirst() throws {
        let text = SetupView.keyAccessText
        #expect(text.first?.contains("strong warning") == true)
        #expect(text.contains("System & App Protection Override"))
        #expect(text.joined(separator: " ").contains("full access"))
    }

    @Test(.keyWindow) func theSetupWindowOpensOnceAndStopsCheckingWhenClosed() async throws {
        try await withDefaults { defaults in
            var asked = 0
            var checks = Mac().checks
            checks.microphone = {
                asked += 1
                return .notAsked
            }
            let setup = SetupWindow(
                flow: SetupFlow(checks: checks, defaults: defaults), actions: SetupActions(),
                settings: SettingsStore(defaults: defaults), microphones: { [] })
            setup.show()
            #expect(setup.window.isVisible)
            await eventually { asked > 1 }
            #expect(asked > 1)
            setup.window.close()
            try? await Task.sleep(for: .milliseconds(100))
            let after = asked
            try? await Task.sleep(for: .milliseconds(1_200))
            #expect(asked == after)
        }
    }

    @Test(.keyWindow) func setupKnowsWhetherItIsOpenAndGoesOnWhereItStopped() async throws {
        try await withDefaults { defaults in
            let mac = Mac()
            let flow = SetupFlow(checks: mac.checks, defaults: defaults)
            let setup = SetupWindow(
                flow: flow, actions: SetupActions(), settings: SettingsStore(defaults: defaults), microphones: { [] })
            defer { setup.window.close() }
            #expect(!setup.isOpen)
            setup.show()
            #expect(setup.isOpen)
            mac.microphone = .allowed
            await eventually { flow.current == .keyAccess }
            #expect(flow.current == .keyAccess)
            setup.window.close()
            #expect(!setup.isOpen)

            // Allowed while setup is closed: only a new check can notice it.
            (mac.canPost, mac.keyArrived) = (true, true)
            setup.show()
            #expect(setup.isOpen)
            await eventually { flow.current == .model }
            #expect(flow.current == .model)
            mac.model = .downloading(0.5)
            await eventually { flow.model == .downloading(0.5) }
            #expect(flow.model == .downloading(0.5))  // It keeps checking.

            setup.window.miniaturize(nil)
            await eventually { !setup.isOpen }
            #expect(!setup.isOpen)
            setup.show()
            await eventually { setup.isOpen }
            #expect(setup.isOpen)
            #expect(!setup.window.isMiniaturized)
        }
    }
}
