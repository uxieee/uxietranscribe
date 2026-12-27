import AppKit
import Contracts
import Storage
import SwiftUI

/// What macOS says about recording the screen.
public enum ScreenAccess: Sendable { case unknown, allowed, refused, needsRestart }

/// The parts of the settings, listed beside them.
enum SettingsSection: CaseIterable {
    case dictation, pill, meetings, speakers, app

    var title: String {
        switch self {
        case .dictation: "Dictation"
        case .pill: "Recording pill"
        case .meetings: "Meetings"
        case .speakers: "Speakers"
        case .app: "App"
        }
    }

    var detail: String {
        switch self {
        case .dictation: "Shortcut, microphone"
        case .pill: "When and where it shows"
        case .meetings: "Screen recording"
        case .speakers: "Names and voices"
        case .app: "Login and updates"
        }
    }
}

struct SettingsPage: View {
    @Bindable var settings: SettingsStore
    let microphones: [(uid: String, name: String)]
    let recorder: ShortcutRecorder
    var clipboardBlocked = NSPasteboard.general.accessBehavior == .alwaysDeny
    /// Stays hidden until screen video can be recorded.
    var showsScreenSwitch = false
    /// Asked each time the page is drawn, so a new answer from macOS shows.
    var screenAccess: () -> ScreenAccess = { .unknown }
    var openScreenSettings: () -> Void = {}
    /// Nil until the app can tell speakers apart.
    var speakers: SpeakersModel?
    /// Says whether there is a newer version, and opens its page.
    var app: AppModel?
    @State var section = SettingsSection.dictation
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Every setting on the page, section by section.
    static let titles = [
        "Shortcut", "Recording mode", "Microphone", "Remove filler words", "Restore clipboard after pasting", "Show",
        "Position", "Open at login", "Check for updates",
    ]

    private var sections: [SettingsSection] {
        SettingsSection.allCases.filter {
            ($0 != .meetings || showsScreenSwitch) && ($0 != .speakers || speakers?.isShown == true)
        }
    }

    var body: some View {
        SplitPage {
            VStack(spacing: 1) {
                ForEach(sections, id: \.self) { item in
                    ListRow(
                        title: item.title, detail: item.detail, isChosen: section == item, marker: marker, detailLines: 1
                    ) {
                        section = item
                    }
                }
                Spacer(minLength: 0)
            }
        } reader: {
            ScrollView {
                Group {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(section.title).pageTitle().padding(.bottom, 10).accessibilityAddTraits(.isHeader)
                        rows
                    }
                    .padding(.horizontal, 30)
                    .padding(.vertical, 22)
                    .id(section)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
                }
                .thinScrollBars()
            }
        }
        .animation(Motion.when(reduceMotion, Motion.row), value: section)
    }

    @ViewBuilder private var rows: some View {
        switch section {
        case .dictation:
            SettingRow(title: Self.titles[0], note: shortcutNote, first: true) {
                ShortcutField(shortcut: $settings.value.shortcut, recorder: recorder)
            }
            SettingRow(title: Self.titles[1], note: "Hold the key while you talk, or press it to start and stop") {
                Pick(title: Self.titles[1], value: $settings.value.mode, options: [(.hold, "Hold to talk"), (.toggle, "Toggle")])
            }
            SettingRow(title: Self.titles[2], note: "When it is unplugged, the Mac's own one is used until it is back") {
                MicrophoneChoice(
                    title: Self.titles[2], value: $settings.value.microphoneUID,
                    choices: Self.microphoneChoices(
                        microphones, chosen: settings.value.microphoneUID, name: settings.value.microphoneName))
            }
            toggle(Self.titles[3], $settings.value.cleanText, note: "Drops um, uh and repeated words")
            toggle(
                Self.titles[4], $settings.value.restoreClipboard,
                note: Self.clipboardNote(blocked: clipboardBlocked) ?? "What you had copied comes back")
        case .pill:
            PillPreview(placement: settings.value.pillPlacement).padding(.bottom, 14)
            SettingRow(title: Self.titles[5], first: true) {
                Pick(title: Self.titles[5], value: $settings.value.pillAlwaysVisible, options: [(false, "While recording"), (true, "Always")])
            }
            SettingRow(title: Self.titles[6]) {
                Pick(title: Self.titles[6], value: $settings.value.pillPlacement, options: [(.top, "Top"), (.bottom, "Bottom")])
            }
        case .meetings:
            SettingRow(title: "Record the screen in meetings", note: Self.screenNote, first: true) {
                Toggle("Record the screen in meetings", isOn: $settings.value.recordScreen)
                    .toggleStyle(SwitchStyle()).labelsHidden()
            }
            // Someone who never wants video isn't asked for anything.
            if settings.value.recordScreen { screenNotice.padding(.top, 10) }
        case .speakers:
            if let speakers { SpeakersSettings(model: speakers, settings: settings) }
        case .app:
            toggle(Self.titles[7], $settings.value.openAtLogin, note: "Ready as soon as the Mac is", first: true)
            toggle(
                Self.titles[8], $settings.value.checkForUpdates, note: "Asks GitHub once a day. Nothing about you is sent.")
            if let app, let version = app.newVersion {
                UpdateLine(version: version, download: app.openNewVersion)
                    .padding(.vertical, 7)
                    .overlay(alignment: .top) { Color.line.frame(height: 1) }
            }
        }
    }

    private var shortcutNote: String { recorder.isCapturing ? "Esc gives up" : "The key you press to talk" }

    private func toggle(_ title: String, _ isOn: Binding<Bool>, note: String, first: Bool = false) -> some View {
        SettingRow(title: title, note: note, first: first) {
            Toggle(title, isOn: isOn).toggleStyle(SwitchStyle()).labelsHidden()
        }
    }

    /// Why the screen can't be recorded, when it can't.
    @ViewBuilder private var screenNotice: some View {
        switch screenAccess() {
        case .refused:
            MessageLine(
                text: Self.screenRefused, icon: "macwindow",
                action: ("Turn it on", { openScreenSettings() }))
        case .needsRestart:
            MessageLine(text: "Quit and open uxietranscribe again to record the screen.", icon: "arrow.clockwise")
        case .unknown, .allowed:
            EmptyView()
        }
    }

    /// What is filmed and the room it takes. The README says the rest.
    static let screenNote =
        "Films the screen your pointer is on, or what you chose last. Ask the others first. "
        + "Up to 1\u{a0}GB an hour. One window narrows the picture, not the sound."
    static let screenRefused = "macOS isn't allowing it yet"

    /// The chosen microphone stays in the list when it is unplugged, so the choice isn't lost. One with its
    /// name stands in for it: another USB port gives it another identifier, and the app records from it.
    static func microphoneChoices(
        _ connected: [(uid: String, name: String)], chosen: String?, name: String? = nil
    ) -> [(uid: String?, name: String)] {
        var all: [(uid: String?, name: String)] = [(nil, "Mac's default")] + connected.map { ($0.uid, $0.name) }
        if let chosen, !connected.contains(where: { $0.uid == chosen }) {
            // Listed once, under the identifier that was chosen, so it is the one shown as picked.
            if let same = all.firstIndex(where: { $0.uid != nil && $0.name == name }) {
                all[same].uid = chosen
            } else {
                all.append((chosen, "Not connected"))
            }
        }
        return all
    }

    static func clipboardNote(blocked: Bool) -> String? {
        blocked ? "macOS won't let the app read your clipboard, so it can't be restored." : nil
    }
}

/// The list of microphones, shown as the one in use.
struct MicrophoneChoice: View {
    let title: String
    @Binding var value: String?
    let choices: [(uid: String?, name: String)]
    /// Soft on a card, white on the sky.
    var fill = Color.softFill

    var body: some View {
        PopChoice(title: title, value: $value, options: choices.map { ($0.uid, $0.name) }) {
            HStack(spacing: 7) {
                Text(Self.short(chosen))
                Image(systemName: "chevron.down").font(.system(size: 11, weight: .medium))
            }
            .font(.system(size: 14, weight: .medium))
            .padding(.leading, 15)
            .padding(.trailing, 10)
            .frame(height: 34)
            // On a card it rests on the soft fill, where the value's own colour would hardly show.
            .hoverFill(fill == .softFill ? .softActive : .valueHover, resting: fill)
            .contentShape(.capsule)
        }
        .help(chosen)
    }

    private var chosen: String { choices.first { $0.uid == value }?.name ?? "" }

    /// A device names itself, at any length; the button keeps the page's width. The list says it in full.
    private static func short(_ name: String) -> String {
        name.count > 30 ? name.prefix(29).trimmingCharacters(in: .whitespaces) + "…" : name
    }
}

/// A small screen with the pill where it will be.
private struct PillPreview: View {
    let placement: PillPlacement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: placement == .top ? .top : .bottom) {
            LinearGradient(colors: [.sky, .skyEnd], startPoint: .top, endPoint: .bottom)
            VStack(spacing: 0) {
                Color.white.opacity(0.6).frame(height: 17)
                Spacer()
            }
            // With Reduce Motion there is a pill at each edge, and one fades into the other.
            if reduceMotion {
                ZStack {
                    pill(at: .top).frame(maxHeight: .infinity, alignment: .top).opacity(placement == .top ? 1 : 0)
                    pill(at: .bottom).frame(maxHeight: .infinity, alignment: .bottom).opacity(placement == .top ? 0 : 1)
                }
            } else {
                pill(at: placement)
            }
        }
        .frame(height: 220)
        .clipShape(.rect(cornerRadius: 18))
        .animation(Motion.when(reduceMotion, Motion.pill), value: placement)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(placement == .top ? "The pill shows at the top of the screen" : "The pill shows at the bottom of the screen")
    }

    private func pill(at edge: PillPlacement) -> some View {
        HStack(spacing: 11) {
            Circle().fill(Color.recording).frame(width: 9, height: 9)
            Text("0:07").font(.number(14, .medium))
            HStack(spacing: 2) {
                ForEach(0..<22, id: \.self) { i in
                    Capsule().frame(width: 2.5, height: 3 + 15 * abs(sin(Double(i) * 0.62) * sin(Double(i) * 0.3 + 1)))
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 17)
        .frame(height: 40)
        .background(Color.ink, in: .capsule)
        .scaleEffect(0.86)
        .padding(.top, edge == .top ? 24 : 0)
        .padding(.bottom, edge == .bottom ? 10 : 0)
    }
}
