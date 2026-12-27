import AppKit
import Contracts
import Storage
import SwiftUI

/// The arrow back to the panel's main view, and where one is.
struct PanelHeader: View {
    let title: String
    let back: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: back) {
                Image(systemName: "chevron.left").font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28)
                    .hoverFill(.softActive, resting: .softFill, in: Circle())
                    .contentShape(.circle)
            }
            .buttonStyle(.bare)
            .accessibilityLabel("Back")
            Text(title).font(.system(size: 15, weight: .medium)).accessibilityAddTraits(.isHeader)
        }
    }
}

/// Settings inside the menu bar window: the Settings page's own choices, each on one low row.
struct PanelSettings: View {
    let parts: PanelSettingsParts
    let back: () -> Void
    var clipboardBlocked = NSPasteboard.general.accessBehavior == .alwaysDeny

    var body: some View {
        @Bindable var settings = parts.settings
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader(title: "Settings") {
                parts.recorder.stop()
                back()
            }
            .padding(.bottom, 2)
            group {
                shortcut($settings.value.shortcut)
                line
                choice(SettingsPage.titles[1], $settings.value.mode, [(.hold, "Hold to talk"), (.toggle, "Toggle")])
                line
                choice(
                    SettingsPage.titles[2], $settings.value.microphoneUID,
                    SettingsPage.microphoneChoices(
                        parts.microphones(), chosen: settings.value.microphoneUID, name: settings.value.microphoneName
                    ).map { ($0.uid, $0.name) })
            }
            group {
                toggle(SettingsPage.titles[3], $settings.value.cleanText)
                line
                toggle(SettingsPage.titles[4], $settings.value.restoreClipboard)
                if let note = SettingsPage.clipboardNote(blocked: clipboardBlocked) {
                    Text(note).font(.system(size: 12.5)).foregroundStyle(Color.sub)
                        .fixedSize(horizontal: false, vertical: true).padding(.bottom, 8)
                }
            }
            group {
                choice("Show the pill", $settings.value.pillAlwaysVisible, [(false, "While recording"), (true, "Always")])
                line
                choice("Pill position", $settings.value.pillPlacement, [(.top, "Top"), (.bottom, "Bottom")])
            }
            if parts.showsScreenSwitch {
                group {
                    toggle("Record the screen in meetings", $settings.value.recordScreen)
                    // Someone who never wants video isn't asked for anything.
                    if settings.value.recordScreen { screenNotice }
                }
            }
            group {
                toggle(SettingsPage.titles[7], $settings.value.openAtLogin)
                line
                toggle(SettingsPage.titles[8], $settings.value.checkForUpdates)
            }
        }
    }

    private var line: some View { Color.line.frame(height: 1) }

    private func group(@ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0, content: rows)
            .padding(.horizontal, 12)
            .background(Color.side, in: .rect(cornerRadius: 13))
    }

    private func row(_ title: String, @ViewBuilder _ control: () -> some View) -> some View {
        HStack(spacing: 14) {
            Text(title).lineLimit(1)
            Spacer(minLength: 0)
            control()
        }
        .frame(height: 38)
    }

    private func toggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        row(title) { Toggle(title, isOn: isOn).toggleStyle(SwitchStyle(small: true)).labelsHidden() }
    }

    /// The choice in use, in grey; a click opens the list.
    private func choice<Value: Hashable>(_ title: String, _ value: Binding<Value>, _ options: [(Value, String)]) -> some View {
        let chosen = options.first { $0.0 == value.wrappedValue }?.1 ?? ""
        return row(title) {
            PopChoice(title: title, value: value, options: options) {
                PanelValueLabel(words: chosen.count > 20 ? chosen.prefix(19).trimmingCharacters(in: .whitespaces) + "…" : chosen)
            }
        }
    }

    /// A click starts waiting for a key; another, or Esc, gives up.
    @ViewBuilder private func shortcut(_ value: Binding<Shortcut>) -> some View {
        let recorder = parts.recorder
        row(SettingsPage.titles[0]) {
            Button {
                if recorder.isCapturing { recorder.stop() } else { recorder.start { value.wrappedValue = $0 } }
            } label: {
                PanelValueLabel(words: recorder.isCapturing ? "Press a key" : ShortcutName.text(value.wrappedValue))
            }
            .buttonStyle(.bare)
            .accessibilityLabel("Change the shortcut")
            .accessibilityValue(ShortcutName.text(value.wrappedValue))
        }
        // Under the value, which is as far beside it as this narrow window goes.
        if let refusal = recorder.message {
            ShortcutAnswer(refusal: refusal).frame(maxWidth: .infinity, alignment: .trailing).padding(.bottom, 9)
        }
    }

    @ViewBuilder private var screenNotice: some View {
        switch parts.screenAccess() {
        case .refused:
            // A row like the switch's own, so the room below is the room above, with words and button on one line.
            HStack(spacing: 10) {
                Text(SettingsPage.screenRefused).font(.system(size: 13)).foregroundStyle(Color.sub).lineLimit(1)
                Spacer(minLength: 0)
                Button("Turn it on") { parts.openScreenSettings() }.buttonStyle(.appAction).fixedSize()
                    .padding(.trailing, -10)
            }
            .frame(height: 38)
        case .needsRestart:
            MessageLine(text: "Quit and open uxietranscribe again to record the screen.", icon: "arrow.clockwise")
        case .unknown, .allowed:
            EmptyView()
        }
    }
}

/// A setting's value in the menu bar window, words and a chevron.
struct PanelValueLabel: View {
    let words: String

    var body: some View {
        HStack(spacing: 4) {
            Text(words).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 10, weight: .medium)).accessibilityHidden(true)
        }
        .contentShape(.rect)
        .hoverFill(
            .valueHover, in: RoundedRectangle(cornerRadius: 7), spill: CGSize(width: 6, height: 3),
            words: (.sub, .ink))
    }
}
