import SwiftUI

/// One setting: its name, what it does, and its control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    var note: String?
    var first = false
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium)
                if let note {
                    Text(note).font(.system(size: 13)).foregroundStyle(Color.sub)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Never so narrow that its name breaks, beside a wide control.
            .frame(minWidth: 96, maxWidth: .infinity, alignment: .leading)
            control
        }
        .padding(.vertical, 9)
        .frame(minHeight: 62)
        .overlay(alignment: .top) { if !first { Color.line.frame(height: 1) } }
    }
}

/// The switch: ink when on. VoiceOver says it as a switch, by its name.
struct SwitchStyle: ToggleStyle {
    /// The menu bar window's rows are lower.
    var small = false

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, small: small) }

    private struct Face: View {
        let configuration: Configuration
        let small: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            Button { configuration.isOn.toggle() } label: {
                Color.clear
                    .frame(width: small ? 34 : 42, height: small ? 20 : 25)
                    .overlay {
                        // With Reduce Motion there is a knob at each end, and one fades into the other.
                        if reduceMotion {
                            ZStack {
                                knob.frame(maxWidth: .infinity, alignment: .leading).opacity(configuration.isOn ? 0 : 1)
                                knob.frame(maxWidth: .infinity, alignment: .trailing).opacity(configuration.isOn ? 1 : 0)
                            }
                        } else {
                            knob.frame(maxWidth: .infinity, alignment: configuration.isOn ? .trailing : .leading)
                        }
                    }
                    .animation(Motion.when(reduceMotion, Motion.row), value: configuration.isOn)
                    // The track, one step darker under the pointer, also when it is on the knob.
                    .contentShape(.capsule)
                    .hoverFill(
                        configuration.isOn ? .voiceActive : .switchOffHover,
                        resting: configuration.isOn ? .ink : .switchOff)
            }
            .buttonStyle(.bare)
            .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
        }

        private var knob: some View {
            Circle().fill(.white).frame(width: small ? 16 : 21, height: small ? 16 : 21).padding(2)
        }
    }
}

/// Two or three choices side by side, the chosen one on ink.
struct Pick<Value: Hashable>: View {
    let title: String
    @Binding var value: Value
    let options: [(Value, String)]
    @Namespace private var marker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.0) { option in
                let isOn = option.0 == value
                Button { value = option.0 } label: {
                    Text(option.1)
                        .fontWeight(.medium)
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(height: 30)
                        .background {
                            Chosen(isOn: isOn, id: "chosen", marker: marker, shape: Capsule(), colour: .ink)
                        }
                        .hoverFill(
                            .segmentHover, words: isOn ? (.onVoice, .onVoice) : (.sub, .ink), isOn: !isOn)
                        .contentShape(.capsule)
                }
                .buttonStyle(.bare)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Color.softFill, in: .capsule)
        .fixedSize()
        .animation(Motion.when(reduceMotion, Motion.row), value: value)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// A section or an item in a list that lies on the sky: the chosen one is white.
struct ListRow: View {
    let title: String
    let detail: String
    let isChosen: Bool
    let marker: Namespace.ID
    /// Work under way, 0...1: a thin bar under the detail.
    var progress: Double? = nil
    /// The detail says what went wrong.
    var isError = false
    var detailLines = 2
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).fontWeight(.medium).lineLimit(1)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(isError ? Self.bad : .onSky).lineLimit(detailLines)
                    .multilineTextAlignment(.leading)
                if let progress {
                    bar(min(max(progress, 0), 1)).padding(.top, 5)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            // The mockup's row, the same in all three lists.
            .frame(minHeight: Self.height)
            .background {
                Chosen(isOn: isChosen, id: "row", marker: marker, shape: RoundedRectangle(cornerRadius: 11), colour: .page)
            }
            .hoverFill(.skyRowHover, in: RoundedRectangle(cornerRadius: 11), isOn: !isChosen)
            .contentShape(.rect)
        }
        .buttonStyle(.bare)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityValue(progress.map { "\(Int(($0 * 100).rounded()))% done" } ?? "")
    }

    static let height: CGFloat = 59
    private static let bad = Color(red: 0x9D / 255, green: 0x24 / 255, blue: 0x10 / 255)

    private func bar(_ part: Double) -> some View {
        Capsule().fill(Color.line).frame(height: 5)
            .overlay(alignment: .leading) {
                GeometryReader { space in Capsule().fill(Color.ink).frame(width: space.size.width * part) }
            }
    }
}
