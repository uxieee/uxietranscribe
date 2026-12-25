import AppKit
import Contracts
import Storage
import SwiftUI

/// What the buttons in setup do. The app fills these in.
public struct SetupActions {
    public var askForMicrophone: @MainActor () -> Void
    public var openMicrophoneSettings: @MainActor () -> Void
    public var openKeyAccessSettings: @MainActor () -> Void
    public var relaunch: @MainActor () -> Void
    public var downloadModel: @MainActor () -> Void

    public init(
        askForMicrophone: @escaping @MainActor () -> Void = {},
        openMicrophoneSettings: @escaping @MainActor () -> Void = {},
        openKeyAccessSettings: @escaping @MainActor () -> Void = {}, relaunch: @escaping @MainActor () -> Void = {},
        downloadModel: @escaping @MainActor () -> Void = {}
    ) {
        self.askForMicrophone = askForMicrophone
        self.openMicrophoneSettings = openMicrophoneSettings
        self.openKeyAccessSettings = openKeyAccessSettings
        self.relaunch = relaunch
        self.downloadModel = downloadModel
    }
}

/// Its three buttons stand as in the main window; macOS puts them back up at these two moments. It can't be resized.
private final class SetupPanel: RingWindow {
    override var title: String {
        didSet { placeButtons() }
    }

    override func becomeKey() {
        super.becomeKey()
        placeButtons()
    }
}

/// The first run window. Closing it keeps what is done; `show` goes on from there.
@MainActor public final class SetupWindow {
    let window: NSWindow
    private let makeView: () -> SetupView
    private var closing: (any NSObjectProtocol)?

    public init(
        flow: SetupFlow, actions: SetupActions, settings: SettingsStore,
        microphones: @escaping () -> [(uid: String, name: String)]
    ) {
        window = SetupPanel(
            contentRect: CGRect(x: 0, y: 0, width: SetupView.width, height: SetupView.height),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.title = "Set up uxietranscribe"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // The Open look is light only, whatever macOS is set to.
        window.appearance = NSAppearance(named: .aqua)
        window.isReleasedWhenClosed = false
        window.collectionBehavior = .moveToActiveSpace
        window.center()
        window.placeButtons()
        makeView = { [weak window] in
            flow.microphonesNow(microphones())
            return SetupView(
                flow: flow, actions: actions, settings: settings, microphones: microphones,
                close: { window?.close() })
        }
        // Without its view, setup stops checking.
        closing = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: nil
        ) { [weak window] _ in
            MainActor.assumeIsolated { window?.contentView = nil }
        }
    }

    /// False while minimised too; `show` brings it back.
    public var isOpen: Bool { window.isVisible }

    public func show() {
        (window as? RingWindow)?.ring.reset()
        if let ring = (window as? RingWindow)?.ring, !(window.contentView is NSHostingView<Ringed<SetupView>>) {
            let hosting = NSHostingView(rootView: Ringed(ring: ring, content: makeView()))
            hosting.sizingOptions = []
            window.contentView = hosting
        }
        NSApp?.activate()
        window.makeKeyAndOrderFront(nil)
        // A new view in it put macOS's buttons back up, and a window that doesn't become key would keep them there.
        window.placeButtons()
    }
}

struct SetupView: View {
    private static let otherDot = Color(.sRGB, red: 0xB5 / 255, green: 0xCD / 255, blue: 0xEF / 255)
    static let width: CGFloat = 520
    static let height: CGFloat = 580

    /// The sentence, the list in macOS's settings, and what to choose there.
    static let keyAccessText = [
        "The app needs this to hear your shortcut and paste. macOS shows a strong warning first.",
        "System & App Protection Override",
        "Choose full access.",
    ]

    let flow: SetupFlow
    let actions: SetupActions
    let settings: SettingsStore
    /// Asked again while setup is open, so the list follows what is connected.
    let microphones: () -> [(uid: String, name: String)]
    var close: () -> Void = {}
    var clipboardBlocked = NSPasteboard.general.accessBehavior == .alwaysDeny
    @State private var sentence = ""
    /// Once shown, the box stays until the sentence has been read and "Continue" pressed. The step can count as
    /// done slightly before the text lands, so an empty box stays too.
    @State private var keepsBox = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The step on show. Nil: all of them are done.
    private var shown: SetupFlow.Step? { keepsBox ? .tryIt : flow.current }

    var body: some View {
        ZStack {
            Sky()
            step(shown)
                .id(shown.map { SetupFlow.Step.allCases.firstIndex(of: $0) ?? 0 } ?? -1)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(x: 38)))
        }
        .animation(Motion.when(reduceMotion, Motion.setup), value: shown)
        .frame(width: Self.width, height: Self.height)
        .overlay(alignment: .topLeading) { ButtonsBar().padding(.top, NSWindow.buttonsBar.minY) }
        .font(.system(size: 14))
        .foregroundStyle(Color.ink)
        .tint(Color.voice)
        .environment(\.colorScheme, .light)
        .ignoresSafeArea()
        .task {
            while !Task.isCancelled {
                flow.microphonesNow(microphones())
                await flow.refresh()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func openKeyAccess() {
        flow.openedKeyAccessSettings()
        actions.openKeyAccessSettings()
    }

    private var key: String { ShortcutName.text(settings.value.shortcut) }

    /// An icon, a title, one sentence, what the step needs, its buttons, and how far along it is.
    private func step(_ step: SetupFlow.Step?) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                Group {
                    VStack(spacing: 0) {
                        Icon(step: step)
                        Text(title(step))
                            .font(.system(size: 27, weight: .semibold)).tracking(-0.5)
                            .multilineTextAlignment(.center)
                            .accessibilityAddTraits(.isHeader)
                        Text(sentenceFor(step))
                            .font(.system(size: 15))
                            .foregroundStyle(Color.onSky)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                        VStack(spacing: 0) { content(step) }.padding(.top, 48)
                    }
                    .padding(.horizontal, 60)
                    .padding(.top, 92)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity)
                }
                .thinScrollBars()
            }
            VStack(spacing: 6) { buttons(step) }.padding(.bottom, 30)
            dots(step).frame(height: 7).padding(.bottom, 30)
        }
    }

    private func title(_ step: SetupFlow.Step?) -> String {
        switch step {
        case .microphone: "Allow the microphone"
        case .keyAccess: "Let it paste for you"
        case .model: "Get the speech model"
        case .tryIt: "Try it"
        case nil: "All set"
        }
    }

    private func sentenceFor(_ step: SetupFlow.Step?) -> String {
        switch step {
        case .microphone: "It only listens while you dictate or record a meeting.\nDictation audio is never saved."
        case .keyAccess:
            flow.keyAccess.canPost
                ? "Access is on. Now press \(key), to check that it arrives." : Self.keyAccessText[0]
        case .model: "About 630 MB, once. It runs on this Mac only."
        case .tryIt:
            settings.value.mode == .hold
                ? "Click the box, hold \(key) and talk. Let go to stop."
                : "Click the box, press \(key) and talk. Press \(key) again to stop."
        case nil: "Press \(key) and talk, in any app."
        }
    }

    @ViewBuilder private func content(_ step: SetupFlow.Step?) -> some View {
        switch step {
        case .microphone:
            MicrophoneChoice(
                title: "Microphone",
                value: Binding { settings.value.microphoneUID } set: { flow.pickMicrophone($0, in: settings) },
                choices: SettingsPage.microphoneChoices(
                    flow.connected, chosen: settings.value.microphoneUID, name: settings.value.microphoneName),
                fill: .page)
            if flow.microphone == .denied {
                notice("The microphone is turned off for this app. Turn it on in Settings.", icon: "mic.slash")
                    .padding(.top, 10)
            }
        case .keyAccess:
            if flow.keyAccess.canPost {
                note("Nothing happens? Relaunch the app.")
            } else {
                // What to look for in macOS's own list.
                KeyAccessPicture(action: openKeyAccess)
                note(Self.keyAccessText[2]).padding(.top, 10)
            }
        case .model: model
        case .tryIt: tryBox
        case nil: EmptyView()
        }
    }

    @ViewBuilder private var model: some View {
        switch flow.model {
        case .downloading(let part):
            VStack(spacing: 8) {
                ProgressBar(part: part)
                Text("Downloading, \(Int((part * 100).rounded()))%").font(.number(13, .regular)).foregroundStyle(Color.onSky)
            }
        case .preparing:
            HStack(spacing: 10) {
                Spinner()
                Text("Preparing. This can take a few minutes.")
            }
        case .failed(let message):
            notice(message, icon: "exclamationmark.circle")
        case .absent, .ready:
            EmptyView()
        }
    }

    @ViewBuilder private var tryBox: some View {
        TextEditor(text: $sentence)
            .font(.system(size: 14))
            .scrollContentBackground(.hidden)
            // No track in the empty box, also where macOS is set to always show one.
            .scrollIndicators(.never)
            .padding(10)
            .frame(height: 84)
            .background(Color.page, in: .rect(cornerRadius: 15))
            .accessibilityLabel("Your sentence")
            .onAppear { keepsBox = true }
        if let blocked = SettingsPage.clipboardNote(blocked: clipboardBlocked) { note(blocked).padding(.top, 10) }
    }

    @ViewBuilder private func buttons(_ step: SetupFlow.Step?) -> some View {
        switch step {
        case .microphone:
            if flow.microphone == .denied {
                main("Open Settings", actions.openMicrophoneSettings)
            } else {
                main("Allow", actions.askForMicrophone)
            }
        case .keyAccess:
            if flow.keyAccess.canPost {
                main("Relaunch", actions.relaunch)
            } else {
                main("Open Settings", openKeyAccess)
                if flow.offersRelaunch { quiet("It's on, relaunch", actions.relaunch) }
            }
        case .model:
            switch flow.model {
            case .absent: main("Download", actions.downloadModel)
            case .failed: main("Try again", actions.downloadModel)
            case .downloading, .preparing, .ready: EmptyView()
            }
        case .tryIt:
            if flow.done.contains(.tryIt) {
                main("Continue") { keepsBox = false }
            } else {
                quiet("Skip") {
                    flow.skipTrying()
                    keepsBox = false
                }
            }
        case nil:
            main("Start", close)
        }
    }

    /// Four dots for the four steps; the one on show is ink.
    @ViewBuilder private func dots(_ step: SetupFlow.Step?) -> some View {
        if let step, let index = SetupFlow.Step.allCases.firstIndex(of: step) {
            HStack(spacing: 8) {
                ForEach(0..<SetupFlow.Step.allCases.count, id: \.self) { i in
                    Circle().fill(i == index ? Color.ink : Self.otherDot).frame(width: 7, height: 7)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(index + 1) of \(SetupFlow.Step.allCases.count)")
        }
    }

    /// What went wrong, in the middle like all of setup.
    private func notice(_ text: String, icon: String) -> some View {
        HStack(spacing: 11) {
            Image(systemName: icon).font(.system(size: 15)).foregroundStyle(Color.sub).accessibilityHidden(true)
            Text(text).fontWeight(.medium).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Color.onSky).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func main(_ title: String, _ action: @escaping @MainActor () -> Void) -> some View {
        Button { action() } label: { Text(title).frame(minWidth: 150, minHeight: 40) }.buttonStyle(.appMain)
    }

    private func quiet(_ title: String, _ action: @escaping @MainActor () -> Void) -> some View {
        Button(title) { action() }.buttonStyle(.appQuiet)
    }
}

extension SetupView {
    /// The symbol on the step's tile.
    static func symbol(_ step: SetupFlow.Step?) -> String? {
        switch step {
        case .microphone: "mic"
        // Drawn: see `SimpleKey`.
        case .keyAccess: nil
        case .model: "square.and.arrow.down"
        case .tryIt: "waveform"
        case nil: nil
        }
    }
}

/// The step's picture: a symbol on a white tile, and the logo at the end. It springs in.
private struct Icon: View {
    let step: SetupFlow.Step?
    @State private var isIn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if step != nil {
                Group {
                    if let symbol {
                        Image(systemName: symbol).font(.system(size: 28))
                    } else {
                        SimpleKey()
                    }
                }
                .frame(width: 68, height: 68)
                .background {
                    RoundedRectangle(cornerRadius: 19).fill(Color.page).shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                }
            } else {
                Logo(size: 78)
            }
        }
        .scaleEffect(isIn || reduceMotion ? 1 : 0.6)
        .animation(Motion.when(reduceMotion, Motion.setupIcon), value: isIn)
        .onAppear { isIn = true }
        .padding(.bottom, 24)
        .accessibilityHidden(true)
    }

    private var symbol: String? { SetupView.symbol(step) }
}

/// The mockup's key: a box with three keys and the long one.
private struct SimpleKey: View {
    var body: some View {
        Canvas { context, size in
            // The mockup draws on 24 by 24.
            context.scaleBy(x: size.width / 24, y: size.height / 24)
            var path = Path(roundedRect: CGRect(x: 3, y: 6, width: 18, height: 12), cornerRadius: 3)
            for x in [7.0, 11, 15] {
                path.move(to: CGPoint(x: x, y: 10))
                path.addLine(to: CGPoint(x: x + 0.01, y: 10))
            }
            path.move(to: CGPoint(x: 8, y: 14))
            path.addLine(to: CGPoint(x: 16, y: 14))
            context.stroke(path, with: .color(.ink), style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        }
        .frame(width: 32, height: 32)
    }
}

/// The switch to turn on, drawn as macOS's own list shows it. It looks real, so a click does what the button
/// under it does.
struct KeyAccessPicture: View {
    let action: () -> Void

    /// White, and the soft tint under the pointer, as the mockup's white buttons.
    private struct Card: ViewModifier {
        func body(content: Content) -> some View {
            Pointed { isPointed in
                content.background {
                    RoundedRectangle(cornerRadius: 15).fill(isPointed ? Color.voiceFill : .page)
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 3)
                }
            }
        }
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: "waveform").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(SetupView.keyAccessText[1]).font(.system(size: 12)).foregroundStyle(Color.sub)
                    Text("uxietranscribe")
                }
                Spacer(minLength: 0)
                Toggle("", isOn: .constant(true)).toggleStyle(SwitchStyle()).labelsHidden()
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .modifier(Card())
            .contentShape(.rect)
        }
        .buttonStyle(.bare)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Picture: turn on uxietranscribe under \(SetupView.keyAccessText[1])")
        .accessibilityAddTraits(.isImage)
        .accessibilityHint("Opens Settings")
    }
}
