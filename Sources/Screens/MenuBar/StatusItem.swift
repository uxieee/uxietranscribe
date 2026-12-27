import AppKit
import Contracts
import Observation
import Storage
import SwiftUI

/// The menu bar icon and the panel that opens under it.
@MainActor public final class StatusItem {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let panel: NSPanel = MenuPanel()
    private let model: AppModel
    private let library: Library
    /// Told when the panel opens and closes, so Esc can go to it and not stop a recording.
    public var panelChanged: (Bool) -> Void = { _ in }
    private let target = ClickTarget()
    private var size = CGSize(
        width: PanelView.width + MenuPanel.margins.left + MenuPanel.margins.right, height: 400)
    private var outsideClicks: Any?
    private var closedAt = -Double.infinity
    let place: PanelPlace
    let recorder: ShortcutRecorder

    /// - Parameters:
    ///   - settings: The same store as the window's. Without it the panel offers no Settings.
    ///   - choosingShortcut: True while the panel waits for a new shortcut. Pause the real one meanwhile.
    public init(
        model: AppModel, open: @escaping (Page?) -> Void, fix: @escaping (AppModel.Problem) -> Void,
        stop: @escaping () -> Void, pages: Set<Page> = Page.built, library: Library = Library(),
        meetings: MeetingActions = MeetingActions(), settings: SettingsStore? = nil,
        microphones: @escaping () -> [(uid: String, name: String)] = { [] },
        choosingShortcut: @escaping (Bool) -> Void = { _ in },
        screenAccess: @escaping () -> ScreenAccess = { .unknown }, showsVideo: Bool = false,
        film: FilmActions = FilmActions()
    ) {
        place = PanelPlace(film: film)
        recorder = ShortcutRecorder(onCapturing: choosingShortcut)
        self.model = model
        self.library = library
        showIcon()
        target.onClick = { [weak self] in self?.clicked() }
        item.button?.target = target
        item.button?.action = #selector(ClickTarget.click)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])

        let view = PanelView(
            model: model, pages: pages,
            open: { [weak self] in self?.closePanel(); open($0) },
            fix: { [weak self] in self?.closePanel(); fix($0) },
            stop: { [weak self] in self?.closePanel(); stop() },
            library: library, meetings: meetings,
            settings: settings.map {
                PanelSettingsParts(
                    settings: $0, microphones: microphones, recorder: recorder, showsScreenSwitch: showsVideo,
                    screenAccess: screenAccess, openScreenSettings: meetings.openScreenSettings)
            },
            place: place)
        let ring = (panel as? MenuPanel)?.ring ?? KeyRing()
        let dropping = Dropping(place: place) {
            view.clipShape(.rect(cornerRadius: 24))
                // The card's edge, and its shadow.
                .background { RoundedRectangle(cornerRadius: 24).fill(Color.page).shadow(color: .black.opacity(0.25), radius: 14, y: 12) }
                .overlay { RoundedRectangle(cornerRadius: 24).inset(by: -1).strokeBorder(.black.opacity(0.06)) }
                .padding(
                    EdgeInsets(
                        top: MenuPanel.margins.top, leading: MenuPanel.margins.left,
                        bottom: MenuPanel.margins.bottom, trailing: MenuPanel.margins.right))
        }
        let content = dropping.onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] in self?.resize(to: $0) }
        let hosting = NSHostingView(rootView: Ringed(ring: ring, content: content))
        // Lets `fittingSize` work, so the panel opens at the right size at once.
        hosting.sizingOptions = .intrinsicContentSize
        panel.contentView = hosting
        (panel as? MenuPanel)?.onClose = { [weak self] in self?.closePanel() }
        // Red for a meeting too. It leaves the panel alone: a meeting can be stopped there.
        Task { [weak self, library] in
            for await _ in Observations({ library.live?.isRecording == true }) {
                guard let self else { return }
                self.showIcon()
            }
        }

        Task { [weak self, model] in
            for await recording in Observations({ model.isRecording }) {
                guard let self else { return }
                self.showIcon()
                // An open panel has the keyboard, so it would catch the paste.
                if recording { self.closePanel() }
            }
        }
    }

    private func clicked() {
        if panel.isVisible {
            closePanel()
        } else if ProcessInfo.processInfo.systemUptime - closedAt > 0.2 {
            // This same click may have just closed the panel.
            show()
        }
    }

    func show() {
        if let fitting = panel.contentView?.fittingSize, fitting.height > 0 { size = fitting }
        reposition()
        (panel as? MenuPanel)?.ring.reset()
        panel.makeKeyAndOrderFront(nil)
        place.isShown = true
        outsideClicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.closePanel() }
        }
        panelChanged(true)
    }

    /// Safe to call when it is already closed. Call it before pasting: an open panel has the keyboard.
    public func closePanel() {
        guard panel.isVisible else { return }
        closedAt = ProcessInfo.processInfo.systemUptime
        if let outsideClicks { NSEvent.removeMonitor(outsideClicks) }
        outsideClicks = nil
        panel.orderOut(nil)
        // The real shortcut works again, however the panel was closed.
        recorder.stop()
        place.startOver()
        place.isShown = false
        panelChanged(false)
    }

    private func showIcon() {
        let recording = model.isRecording || library.live?.isRecording == true
        let words = model.isRecording ? "Recording" : recording ? "Recording a meeting" : "uxietranscribe"
        // A meeting says its levels ten times a second; the icon is drawn again only when it says something else.
        guard item.button?.image?.accessibilityDescription != words else { return }
        let image = MenuBarIcon.image(isRecording: recording)
        image.accessibilityDescription = words
        item.button?.image = image
    }

    private func resize(to newSize: CGSize) {
        guard newSize.height > 0, newSize != size else { return }
        size = newSize
        reposition()
    }

    private func reposition() {
        guard let icon = item.button?.window?.frame else { return }
        let screen = item.button?.window?.screen ?? NSScreen.main
        panel.setFrame(Self.frame(size: size, under: icon, in: screen?.frame ?? icon), display: true)
    }

    static func frame(size: CGSize, under icon: CGRect, in screen: CGRect) -> CGRect {
        let edges = MenuPanel.margins
        // The card stays 8 from the screen's edges; the window goes on beyond it, for the shadow.
        let x = min(
            max(icon.midX - size.width / 2, screen.minX + 8 - edges.left),
            screen.maxX - 8 + edges.right - size.width)
        return CGRect(
            x: x.rounded(), y: icon.minY - 5 + edges.top - size.height, width: size.width, height: size.height)
    }
}

/// The panel drops in from the menu bar.
private struct Dropping<Content: View>: View {
    let place: PanelPlace
    @ViewBuilder let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .opacity(place.isShown ? 1 : 0)
            .scaleEffect(place.isShown || reduceMotion ? 1 : 0.95, anchor: .top)
            .offset(y: place.isShown || reduceMotion ? 0 : -8)
            .animation(place.isShown ? Motion.when(reduceMotion, Motion.panel) : nil, value: place.isShown)
    }
}

private final class ClickTarget: NSObject {
    var onClick: () -> Void = {}
    @objc func click() { onClick() }
}

/// Takes the keyboard for its buttons and Esc, without making this app the active one.
final class MenuPanel: NSPanel {
    var onClose: () -> Void = {}
    let ring = KeyRing()
    /// The room round the card for its shadow. The top is the gap under the menu bar and no more.
    static let margins = NSEdgeInsets(top: 5, left: 24, bottom: 36, right: 24)

    /// The card, in the window's own points.
    var card: CGRect {
        let edges = Self.margins
        return CGRect(
            x: edges.left, y: edges.bottom, width: frame.width - edges.left - edges.right,
            height: frame.height - edges.top - edges.bottom)
    }

    override func sendEvent(_ event: NSEvent) {
        ring.pass(event, in: self) { [weak self] in self?.deliver($0) }
    }

    private func deliver(_ event: NSEvent) {
        // A click beside the card is a click outside the menu.
        if [.leftMouseDown, .rightMouseDown].contains(event.type), !card.contains(event.locationInWindow) {
            return onClose()
        }
        super.sendEvent(event)
    }

    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: PanelView.width, height: 400),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .popUpMenu
        // The Open look is light only, whatever macOS is set to: its edge and its lists too.
        appearance = NSAppearance(named: .aqua)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onClose() }
    override func resignKey() {
        super.resignKey()
        onClose()
    }
}
